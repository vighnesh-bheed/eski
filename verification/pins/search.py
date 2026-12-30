import dataclasses


INVARIANTS = ['no_partition_changes_or_is_freed_while_a_search_reads_it',
              'a_worker_reads_the_partitions_as_they_were_when_its_search_was_admitted',
              'no_worker_reads_a_freed_partition',
              'a_reply_shows_the_partitions_as_they_are_at_its_publication',
              'a_reply_shows_only_what_its_reader_may_see_at_its_publication',
              'a_killed_or_evicted_client_is_sent_nothing',
              'a_client_that_stays_connected_is_answered',
              'a_write_stops_only_the_searches_that_read_its_partition',
              'a_writer_waits_only_for_searches_it_has_told_to_stop',
              'a_fork_snapshot_has_no_reading_search',
              'every_pin_is_released_when_the_work_is_done']

UNSUBMITTED, QUEUED, RUNNING, DONE, REFUSED, RETIRED = range(6)

CONNECTED, EVICTED, GONE = range(3)

ABSENT = (0, 0)


@dataclasses.dataclass(frozen=True)
class State:
    jobs: tuple
    queue: tuple
    plans: tuple
    walks: tuple
    pins: tuple
    stopped: tuple
    clients: tuple
    answered: tuple
    views: tuple
    partitions: tuple
    shown: tuple
    serial: int
    writers: tuple
    coordinator: tuple = ('idle',)
    events: tuple = ()
    violations: frozenset = frozenset()


@dataclasses.dataclass(frozen=True)
class Scenario:
    workers: int
    views: tuple
    owners: tuple
    present: tuple
    writers: tuple
    events: tuple


def change(items, index, value):
    return items[:index] + (value,) + items[index + 1:]


def initial(scenario):
    j = len(scenario.views)
    partitions = tuple((slot + 1, 0) if held else ABSENT for slot, held in enumerate(scenario.present))
    return State(jobs=(UNSUBMITTED,) * j, queue=(), plans=((),) * j, walks=(None,) * j, pins=(False,) * j,
                 stopped=(False,) * j, clients=(CONNECTED,) * j, answered=(False,) * j, views=scenario.views,
                 partitions=partitions, shown=(0,) * len(partitions), serial=len(partitions),
                 writers=(0,) * len(scenario.writers))


def seen(s, slots):
    return tuple((slot, *s.partitions[slot]) for slot in slots if s.partitions[slot] != ABSENT)


def reads(plan, slot):
    return any(part[0] == slot for part in plan)


def busy(s):
    return any(stage in (QUEUED, RUNNING) for stage in s.jobs)


def begin(s, j):
    violations = set(s.violations)
    for slot, serial, version in s.plans[j]:
        if s.partitions[slot][0] != serial:
            violations.add('no_worker_reads_a_freed_partition')
        elif s.partitions[slot][1] != version:
            violations.add('a_worker_reads_the_partitions_as_they_were_when_its_search_was_admitted')
    read = seen(s, [part[0] for part in s.plans[j]])
    judged = tuple(s.shown[part[0]] for part in read)
    return dataclasses.replace(s, queue=s.queue[1:], jobs=change(s.jobs, j, RUNNING),
                               walks=change(s.walks, j, (read, judged)), violations=frozenset(violations))


def retire(s, j, answered, violations, leaked=False):
    return dataclasses.replace(s, jobs=change(s.jobs, j, RETIRED), plans=change(s.plans, j, ()),
                               walks=change(s.walks, j, None), pins=change(s.pins, j, leaked and s.pins[j]),
                               stopped=change(s.stopped, j, False), answered=change(s.answered, j, answered),
                               violations=frozenset(violations))


def admit(s, j, mutant):
    plan = seen(s, s.views[j])
    if not plan:
        return [('empty_view_is_searched_at_once', retire(s, j, True, s.violations))]
    return [('search_pins_its_partitions_and_queues', dataclasses.replace(
                s, jobs=change(s.jobs, j, QUEUED), queue=s.queue + (j,), plans=change(s.plans, j, plan),
                pins=change(s.pins, j, mutant != 'pin_released_at_submission'))),
            ('full_pool_leaves_the_search_to_its_publication', dataclasses.replace(
                s, jobs=change(s.jobs, j, REFUSED)))]


def usable(plan, now, mutant):
    if mutant == 'versions_not_compared':
        return [part[:2] for part in plan] == [part[:2] for part in now]
    if mutant == 'only_own_partition_compared':
        return any(part in now for part in plan)
    if mutant == 'added_partition_not_compared':
        return all(part in now for part in plan)
    return plan == now


def publish(s, scenario, j, mutant):
    violations = set(s.violations)
    lost = {'killed_client_is_answered': (EVICTED,), 'evicted_client_is_answered': (GONE,)}.get(mutant, (EVICTED, GONE))
    if s.clients[j] in lost or (mutant == 'stopped_search_is_dropped' and s.stopped[j]):
        return 'publication_drops_the_search_of_a_lost_client', retire(
            s, j, False, violations, mutant == 'dropped_search_keeps_its_pin')
    if s.clients[j] != CONNECTED:
        violations.add('a_killed_or_evicted_client_is_sent_nothing')
    name = 'publication_walks_the_partitions_itself'
    if s.walks[j] is not None:
        now = seen(s, s.views[j])
        read, judged = s.walks[j]
        if usable(s.plans[j], seen(s, scenario.views[j]) if mutant == 'admitted_view_is_answered' else now, mutant):
            name = 'publication_uses_the_recorded_walks'
            if tuple(part for part in read if part[0] in s.views[j]) != now:
                violations.add('a_reply_shows_the_partitions_as_they_are_at_its_publication')
            stale = mutant == 'copies_judged_on_the_worker' and judged != tuple(s.shown[part[0]] for part in read)
            if stale or any(part[0] not in s.views[j] for part in read):
                violations.add('a_reply_shows_only_what_its_reader_may_see_at_its_publication')
        else:
            name = 'publication_discards_walks_that_no_longer_match'
    return name, retire(s, j, True, violations)


def act(s, scenario, w):
    kind, slot = scenario.writers[w][s.writers[w]]
    violations = set(s.violations)
    partitions, shown, serial = s.partitions, s.shown, s.serial
    held = partitions[slot] != ABSENT
    if kind == 'shade':
        shown = change(shown, slot, shown[slot] + 1)
    elif held and any(stage in (QUEUED, RUNNING) and reads(s.plans[j], slot) for j, stage in enumerate(s.jobs)):
        violations.add('no_partition_changes_or_is_freed_while_a_search_reads_it')
    if kind == 'write' and held:
        partitions = change(partitions, slot, (partitions[slot][0], partitions[slot][1] + 1))
    elif kind == 'write' or (kind == 'rebuild' and held):
        serial += 1
        partitions = change(partitions, slot, (serial, 0))
    elif kind == 'free':
        partitions = change(partitions, slot, ABSENT)
    return done(dataclasses.replace(s, partitions=partitions, shown=shown, serial=serial,
                                    violations=frozenset(violations)), scenario, w)


def done(s, scenario, w):
    finished = s.writers[w] + 1
    return dataclasses.replace(s, writers=change(s.writers, w, finished),
                               coordinator=('idle',) if finished == len(scenario.writers[w]) else ('command', w))


def close(s, jobs):
    stages, clients, stopped = s.jobs, s.clients, s.stopped
    for j in jobs:
        clients = change(clients, j, GONE)
        if stages[j] == UNSUBMITTED:
            stages = change(stages, j, RETIRED)
        elif stages[j] != RETIRED:
            stopped = change(stopped, j, True)
    return dataclasses.replace(s, jobs=stages, clients=clients, stopped=stopped)


def stop_readers(s, w, slot, mutant):
    violations = set(s.violations)
    jobs, queue, stopped = s.jobs, s.queue, s.stopped
    told = False
    for j, stage in enumerate(s.jobs):
        if not s.pins[j] or stage not in (QUEUED, RUNNING):
            continue
        if not reads(s.plans[j], slot):
            if mutant != 'fence_stops_every_search':
                continue
            violations.add('a_write_stops_only_the_searches_that_read_its_partition')
        told = True
        if stage == QUEUED:
            jobs = change(jobs, j, DONE)
            queue = tuple(k for k in queue if k != j)
        if stage == QUEUED or mutant != 'fence_only_waits':
            stopped = change(stopped, j, True)
    return 'writer_stops_the_readers_of_its_partition' if told else 'writer_finds_no_reader', dataclasses.replace(
        s, jobs=jobs, queue=queue, stopped=stopped, coordinator=('fence', w), violations=frozenset(violations))


def advance(s, scenario, w, mutant):
    kind, target = scenario.writers[w][s.writers[w]]
    if kind == 'sign_off':
        clients = [j for j, owner in enumerate(scenario.owners) if owner == target]
        return 'forget_closes_the_clients_of_its_owner', done(close(s, clients), scenario, w)
    if kind == 'shade':
        return 'writer_covers_copies_of_a_partition', act(s, scenario, w)
    if s.partitions[target] == ABSENT:
        return 'writer_adds_a_partition' if kind == 'write' else 'writer_finds_no_partition', act(s, scenario, w)
    if mutant == 'writer_skips_the_fence':
        return 'mutant_writer_changes_without_the_fence', act(s, scenario, w)
    return stop_readers(s, w, target, mutant)


def happen(s, event, mutant):
    past = dataclasses.replace(s, events=tuple(sorted(s.events + (event,))))
    if event == 'kill':
        return 'client_is_killed', close(past, [0])
    if event == 'evict':
        if s.clients[0] == GONE:
            return 'login_is_deleted', past
        silent = close(past, [0]) if s.jobs[0] == UNSUBMITTED else past
        return 'login_is_deleted', dataclasses.replace(silent, clients=change(s.clients, 0, EVICTED))
    if event == 'narrow':
        return 'reader_loses_sight_of_a_partition', dataclasses.replace(past, views=change(s.views, 0, s.views[0][:1]))
    if mutant == 'fork_without_join':
        return 'mutant_fork_takes_its_snapshot_at_once', snapshot(past)
    return 'fork_stops_the_pool', dataclasses.replace(past, coordinator=('fork',))


def snapshot(s):
    violations = s.violations | {'a_fork_snapshot_has_no_reading_search'} if busy(s) else s.violations
    return dataclasses.replace(s, coordinator=('idle',), violations=violations)


def steps(s, scenario, mutant=''):
    result = []
    if s.queue and sum(stage == RUNNING for stage in s.jobs) < scenario.workers:
        j = s.queue[0]
        if s.stopped[j]:
            result.append(('worker_skips_a_stopped_search', dataclasses.replace(
                s, queue=s.queue[1:], jobs=change(s.jobs, j, DONE))))
        else:
            result.append(('worker_begins_its_walks', begin(s, j)))
    for j, stage in enumerate(s.jobs):
        if stage == RUNNING:
            finished = dataclasses.replace(s, jobs=change(s.jobs, j, DONE))
            result.append(('worker_records_its_walks', finished))
            result.append(('worker_leaves_at_its_next_sample' if s.stopped[j] else 'worker_outgrows_its_reservation',
                           dataclasses.replace(finished, walks=change(s.walks, j, None))))
    mode = s.coordinator[0]
    if mode == 'idle':
        for j, stage in enumerate(s.jobs):
            if stage == UNSUBMITTED:
                result.extend(admit(s, j, mutant))
            elif stage in (DONE, REFUSED):
                result.append(publish(s, scenario, j, mutant))
        for w, finished in enumerate(s.writers):
            if finished == 0:
                result.append(advance(s, scenario, w, mutant))
        for event in scenario.events:
            if event not in s.events:
                result.append(happen(s, event, mutant))
        if EVICTED in s.clients:
            evicted = [j for j, client in enumerate(s.clients) if client == EVICTED]
            result.append(('loop_closes_the_evicted_client', close(s, evicted)))
    elif mode == 'command':
        result.append(advance(s, scenario, s.coordinator[1], mutant))
    elif mode == 'fence':
        w = s.coordinator[1]
        slot = scenario.writers[w][s.writers[w]][1]
        held = [j for j, plan in enumerate(s.plans) if s.pins[j] and reads(plan, slot)]
        if not any(s.jobs[j] in (QUEUED, RUNNING) for j in held):
            pins = tuple(pin and j not in held for j, pin in enumerate(s.pins))
            result.append(('writer_unpins_and_changes_the_partition', act(dataclasses.replace(s, pins=pins), scenario, w)))
    elif not busy(s):
        result.append(('fork_takes_its_snapshot_after_the_join', snapshot(s)))
    return result


def terminal(s, scenario):
    return (all(stage == RETIRED for stage in s.jobs) and s.coordinator == ('idle',) and EVICTED not in s.clients
            and len(s.events) == len(scenario.events)
            and all(finished == len(command) for finished, command in zip(s.writers, scenario.writers)))


def invariants(s, scenario):
    failures = set(s.violations)
    if s.coordinator[0] == 'fence':
        w = s.coordinator[1]
        slot = scenario.writers[w][s.writers[w]][1]
        if any(stage == RUNNING and s.pins[j] and reads(s.plans[j], slot) and not s.stopped[j]
               for j, stage in enumerate(s.jobs)):
            failures.add('a_writer_waits_only_for_searches_it_has_told_to_stop')
    if terminal(s, scenario):
        if any(s.pins):
            failures.add('every_pin_is_released_when_the_work_is_done')
        if any(client == CONNECTED and not answered for client, answered in zip(s.clients, s.answered)):
            failures.add('a_client_that_stays_connected_is_answered')
    return sorted(failures)


def scenarios():
    forget = (('free', 1), ('sign_off', 1))
    flush = (('free', 0), ('free', 1))
    layouts = [
        ((True, True), ((0, 1), (0,), (0, 1)), [
            ((('write', 0),),),
            ((('free', 1),),),
            ((('rebuild', 1),),),
            ((('shade', 0),),),
            (flush,),
            (forget,),
            ((('write', 1),), (('free', 0),)),
        ]),
        ((True, True, False), ((0, 1), (0, 2), (0, 1, 2)), [
            ((('write', 2),),),
            ((('write', 2),), flush + (('free', 2),)),
        ]),
    ]
    event_sets = [(), ('kill',), ('evict',), ('narrow',), ('fork',), ('fork', 'kill')]
    for jobs in (1, 2, 3):
        for workers in (1, 2):
            for present, views, programs in layouts:
                for writers in programs:
                    for events in event_sets:
                        yield Scenario(workers=workers, views=views[:jobs], owners=(1, 0, 1)[:jobs], present=present,
                                       writers=writers, events=events)


MUTANTS = {
    'writer_skips_the_fence': ('no_partition_changes_or_is_freed_while_a_search_reads_it',),
    'pin_released_at_submission': ('no_partition_changes_or_is_freed_while_a_search_reads_it',),
    'versions_not_compared': ('a_reply_shows_the_partitions_as_they_are_at_its_publication',),
    'only_own_partition_compared': ('a_reply_shows_the_partitions_as_they_are_at_its_publication',),
    'added_partition_not_compared': ('a_reply_shows_the_partitions_as_they_are_at_its_publication',),
    'copies_judged_on_the_worker': ('a_reply_shows_only_what_its_reader_may_see_at_its_publication',),
    'admitted_view_is_answered': ('a_reply_shows_only_what_its_reader_may_see_at_its_publication',),
    'killed_client_is_answered': ('a_killed_or_evicted_client_is_sent_nothing',),
    'evicted_client_is_answered': ('a_killed_or_evicted_client_is_sent_nothing',),
    'stopped_search_is_dropped': ('a_client_that_stays_connected_is_answered',),
    'fence_stops_every_search': ('a_write_stops_only_the_searches_that_read_its_partition',),
    'fence_only_waits': ('a_writer_waits_only_for_searches_it_has_told_to_stop',),
    'fork_without_join': ('a_fork_snapshot_has_no_reading_search',),
    'dropped_search_keeps_its_pin': ('every_pin_is_released_when_the_work_is_done',),
}

TRANSITIONS = ('worker_begins_its_walks', 'worker_skips_a_stopped_search', 'worker_records_its_walks',
               'worker_leaves_at_its_next_sample', 'worker_outgrows_its_reservation',
               'empty_view_is_searched_at_once', 'search_pins_its_partitions_and_queues',
               'full_pool_leaves_the_search_to_its_publication', 'publication_uses_the_recorded_walks',
               'publication_discards_walks_that_no_longer_match', 'publication_walks_the_partitions_itself',
               'publication_drops_the_search_of_a_lost_client', 'writer_stops_the_readers_of_its_partition',
               'writer_finds_no_reader', 'writer_unpins_and_changes_the_partition', 'writer_adds_a_partition',
               'writer_finds_no_partition', 'writer_covers_copies_of_a_partition',
               'forget_closes_the_clients_of_its_owner', 'client_is_killed', 'login_is_deleted',
               'loop_closes_the_evicted_client', 'reader_loses_sight_of_a_partition', 'fork_stops_the_pool',
               'fork_takes_its_snapshot_after_the_join')

BOUNDS = {'workers': [1, 2], 'jobs': [1, 2, 3], 'partitions': [2, 3], 'owners': 2, 'writer_programs': 9,
          'event_programs': 6}
