import argparse
import fnmatch
import os
from pathlib import Path
import signal
import socket
import sys
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import search_support as ss
import vsim
import vsim_support as vs
from support import ROOT, Client, ServerError, encode, info, planted_race, wait_for

BINARY = ROOT / 'bin/eski'
THREADS = 2
SEED = 0
HOLD = 0.5
ROOM = 600000
PATIENCE = 600000
COUNTED = ('compute_jobs_submitted', 'compute_jobs_completed', 'compute_jobs_cancelled', 'compute_jobs_redone',
           'compute_sync_fallbacks', 'compute_jobs_pending', 'compute_memory_reserved')
NO_JOB = ('timeout-bad', 'hidden-index', 'missing-index', 'aggregate-timeout-bad', 'hybrid-wrong-field')
RESP3_ONLY = ('json-expand',)
SWEEP_OFF = ('DEBUG', 'SET-ACTIVE-EXPIRE', 0)
SWEEP_ON = ('DEBUG', 'SET-ACTIVE-EXPIRE', 1)
LINGER = ('DEBUG', 'SLEEP', 0.05)
LOGGED = ('--slowlog-log-slower-than', '0', '--slowlog-max-len', '100000')
SCOPED = ss.MODES[1:]
ANYONE = ('reset', 'on', 'nopass', '~*', '&*', '+@all')
LOGIN = ('AUTH', 'reader', 'x')
LOGINS = (('plain', ()), ('labels', ('clearance:C',)), ('owners', ('owner:u1',)))
NESTED = ('FT.SEARCH', 'cap', '@title:memory @flat:[VECTOR_RANGE 9 $q]', 'NOCONTENT', 'PARAMS', 2, 'q', ss.PROBE, 'DIALECT', 2)
OPENS = (('FT.AGGREGATE', 'cap', '*', 'LOAD', 2, '@__key', '@title', 'SORTBY', 2, '@__key', 'ASC', 'MAX', 1000, 'WITHCURSOR', 'COUNT', 30),
         ('FT.HYBRID', 'cap', 'SEARCH', 'index', 'VSIM', '@flat', '$q', 'WITHCURSOR', 'COUNT', 3, 'PARAMS', 2, 'q', ss.PROBE))


def refused(name, resp):
    return name in NO_JOB or resp == 2 and name in RESP3_ONLY


def eligible(mode, *resps):
    return [name for resp in resps or ss.RESPS for name, unused, unused_args in ss.battery()
            if not refused(name, resp) and (mode == 'plain' or name not in ss.GRAPH)]


def logged(client, prefix=()):
    entries = [entry[3] for entry in client.call(*prefix, 'SLOWLOG', 'GET', -1)]
    return [[*argv[:3], b'id', *argv[4:]] if argv[0] == b'FT.CURSOR' else argv for argv in entries]


class Base(unittest.TestCase):
    binary = None

    def server(self, mode='plain', workers=None, arguments=(), memory=512 << 20):
        s = vs.Server(self.binary or BINARY, THREADS if workers is None else workers, mode, arguments, memory)
        self.addCleanup(s.close)
        s.start()
        self.addCleanup(self.quiet, s)
        return s

    def loaded(self, mode='plain', workers=None, **options):
        s = self.server(mode, workers, **options)
        c = s.client(timeout=120)
        readers = ss.load(c, mode, SEED)
        c.call(*vs.top(mode), 'FT.CONFIG', 'SET', 'TIMEOUT', PATIENCE)
        return s, c, readers

    def callers(self, s, count, *login):
        clients = [s.client(timeout=120) for unused in range(count)]
        for client in clients:
            client.call(*(login or ('PING',)))
        return clients

    def report(self, c, section, mode='plain'):
        return vsim.fields(c.call(*vs.top(mode), 'INFO', section))

    def digest(self, c, mode='plain'):
        return c.call(*vs.top(mode), 'DEBUG', 'DIGEST' if mode == 'plain' else 'DIGEST-SCOPES')

    def alive(self, s):
        return s.process is not None and s.process.poll() is None

    def settled(self, c, mode='plain'):
        seen = {}

        def idle():
            seen.update(vs.compute(c, mode))
            return seen['compute_jobs_pending'] == 0 and seen['compute_memory_reserved'] == 0
        wait_for(idle, 60, 'no pending compute job and no reserved memory')
        return seen

    def quiet(self, s):
        if self.alive(s):
            c = s.client()
            seen = self.settled(c, s.mode)
            self.assertEqual(seen['compute_jobs_submitted'], seen['compute_jobs_completed'] + seen['compute_jobs_cancelled'])
            self.assertEqual(c.call('PING'), 'PONG')

    def moved(self, c, before, mode='plain'):
        after = self.settled(c, mode)
        return [after[name] - before[name] for name in COUNTED]

    def jobs(self, n):
        return [n, n, 0, 0, 0, 0, 0] if THREADS else [0] * len(COUNTED)

    def answer(self, asker):
        try:
            return ss.steady(vs.Raw(asker).frame())
        except (EOFError, ConnectionError):
            return None

    def answers(self, askers):
        got = [self.answer(asker) for asker in askers]
        for asker in askers:
            asker.close()
        return got

    def during(self, s, requests, events, touches=True, login=()):
        askers, [other] = self.callers(s, len(requests), *login), self.callers(s, 1)
        with vs.Hold(s, s.mode, HOLD):
            for asker, request in zip(askers, requests):
                asker.send(*request)
            other.send_many(events)
        return self.answers(askers), [other.reply() for unused in events]

    def halt(self, s, c, stop):
        if stop:
            c.send(*stop)
        else:
            os.kill(s.process.pid, signal.SIGTERM)
        self.assertEqual(s.process.wait(60), 0)

    def watched(self, s, c):
        [monitor], top = self.callers(s, 1), vs.top(s.mode)
        monitor.call(*top, 'MONITOR')
        c.call(*top, 'CONFIG', 'RESETSTAT')
        c.call(*top, 'SLOWLOG', 'RESET')
        return monitor

    def searches(self, c, monitor):
        return [argv for unused, argv in vs.monitor_collect(monitor, c) if argv[0].startswith((b'FT.', b'VADD'))]

    def untold(self, c, monitor, mode='plain'):
        self.assertEqual(self.searches(c, monitor), [], 'the monitor shows a request nobody was answered')
        self.assertEqual([name for name in self.report(c, 'commandstats', mode) if 'ft.' in name.lower() or 'vadd' in name.lower()], [])
        self.assertEqual([argv for argv in logged(c, vs.top(mode)) if argv[0].startswith((b'FT.', b'VADD'))], [])

    def run(self, result=None):
        mark = None if result is None else len(result.failures) + len(result.errors)
        outcome = super().run(result)
        if result is not None and len(result.failures) + len(result.errors) > mark:
            sys.stderr.write('%d compute threads: rerun the same command with --seed %d --case %s\n' % (THREADS, SEED, self._testMethodName))
        return outcome


class Jobs(Base):
    def setUp(self):
        if not THREADS:
            self.skipTest('the case needs compute threads: with none, every search is answered at once')


class Placement(Base):
    def check(self, mode):
        s, c, readers = self.loaded(mode)
        before = vs.compute(c, mode)
        self.assertEqual(before['compute_threads_configured'], THREADS)
        found = {}
        for resp in ss.RESPS:
            for reader, commands in ss.answered(ss.battery_replies(s, readers, resp)).items():
                found.setdefault(reader, set()).update(commands)
        self.assertEqual(self.moved(c, before, mode), self.jobs(len(eligible(mode)) * len(readers)))
        for reader, unused in readers:
            self.assertEqual(found.get(reader, set()), set(ss.COMMANDS), '%s mode: reader %s got no successful reply to one of the search commands' % (mode, reader))
        before = vs.compute(c, mode)
        for unused, prefix in readers:
            self.assertEqual(ss.exchange(c, [NESTED], prefix=prefix)[0][:1], b'*')
        self.assertEqual(self.moved(c, before, mode), self.jobs(len(readers) if mode == 'plain' else 0))

    def test_every_valid_search_form_is_one_job_with_labels_off(self):
        self.check('plain')

    def test_every_form_that_acceptance_only_filters_is_one_job_of_every_reader_with_a_label_scheme(self):
        self.check('labels')

    def test_every_form_that_acceptance_only_filters_is_one_job_of_every_reader_in_owner_mode(self):
        self.check('owners')


class Order(Base):
    def test_commands_behind_a_search_wait_for_it_and_monitor_shows_each_once(self):
        s, c, unused = self.loaded('plain')
        totals = ss.counts(c.pipeline(ss.COUNTS))
        before = vs.compute(c)
        monitor = s.client()
        self.assertEqual(monitor.call('MONITOR'), 'OK')
        commands = list(ss.COUNTS)
        for n in range(8):
            commands += [('HSET', 'cap:new%d' % n, 'title', 'memory'), *ss.COUNTS]
        replies = c.pipeline(commands)
        self.assertEqual(replies[3::4], [1] * 8)
        self.assertEqual([ss.counts(replies[at:at + 3]) for at in range(0, len(replies), 4)], [[total + n for total in totals] for n in range(9)])
        shown = [argv for unused_peer, argv in vs.monitor_collect(monitor, c)]
        self.assertEqual(shown, [[value if isinstance(value, bytes) else str(value).encode() for value in command] for command in commands])
        self.assertEqual(self.moved(c, before), self.jobs(27))


class Twins(Base):
    def check(self, resp):
        for mode in ss.MODES:
            (s, c, readers), inline = self.loaded(mode), self.loaded(mode, workers=0)
            before = vs.compute(c, mode)
            left = ss.battery_replies(s, readers, resp)
            self.assertEqual(self.moved(c, before, mode), self.jobs(len(eligible(mode, resp)) * len(readers)))
            right = ss.battery_replies(inline[0], inline[2], resp)
            self.assertEqual(ss.differences(left, right), [], '%s mode, RESP%d: a server with %d compute threads answers differently from one without' % (mode, resp, THREADS))

    def test_threaded_and_unthreaded_servers_answer_alike_resp2(self):
        self.check(2)

    def test_threaded_and_unthreaded_servers_answer_alike_resp3(self):
        self.check(3)


class Pairs(Base):
    def check(self, mode, **options):
        s, c, readers = self.loaded(mode, **options)
        before = vs.compute(c, mode)
        with ss.Unindexed(s, mode, SEED) as noise:
            for resp in ss.RESPS:
                plain = ss.battery_replies(s, readers, resp)
                wrapped = ss.battery_replies(s, readers, resp, wrapped=True)
                self.assertEqual(ss.differences(plain, wrapped), [], '%s mode, RESP%d: a request inside MULTI and EXEC answers differently' % (mode, resp))
        self.assertGreater(noise.count, 0)
        self.assertEqual(self.moved(c, before, mode)[:4], self.jobs(len(eligible(mode)) * len(readers))[:4])
        return c

    def test_a_transaction_answers_like_a_plain_request_beside_writes_to_other_keys(self):
        for mode in ss.MODES:
            self.check(mode)

    def test_a_transaction_answers_like_a_plain_request_beside_keyspace_workers(self):
        c = self.check('plain', arguments=('--keyspace-threads', '2'))
        self.assertGreater(int(info(c)['keyspace_jobs_submitted']), 0)

    def test_sorted_pages_of_every_reader_join_to_the_whole_list(self):
        for mode in ss.MODES:
            (unused, c, readers), b = self.loaded(mode), self.loaded(mode, workers=0)[1]
            before, sent = vs.compute(c, mode), 0
            for reader, prefix in readers:
                for sort in ss.SORTS:
                    what = '%s mode, %s, %r' % (mode, reader, sort)
                    total, *rows = b.call(*prefix, *sort, 'LIMIT', 0, 300)
                    pages = [c.call(*prefix, *sort, 'LIMIT', offset, 10) for offset in range(0, total, 10)]
                    self.assertEqual([page[0] for page in pages], [total] * len(pages), what)
                    self.assertEqual([item for page in pages for item in page[1:]], rows, what)
                    self.assertEqual(c.call(*prefix, *sort, 'LIMIT', 0, 300), [total, *rows], what)
                    sent += len(pages) + 1
            self.assertEqual(self.moved(c, before, mode), self.jobs(sent))


def change(name, *events, requests=None, setup=(), touches=True):
    return name, events, requests or ss.asked(), setup, touches


def changes(dump):
    return [
        change('HSET', ('HSET', 'cap:mark', 'title', 'store')),
        change('HDEL', ('HDEL', 'cap:mark', 'title', 'flat')),
        change('DEL', ('DEL', 'cap:mark')),
        change('UNLINK', ('UNLINK', 'cap:mark')),
        change('SET', ('SET', 'cap:mark', 'text')),
        change('RENAME out of the prefix', ('RENAME', 'cap:mark', 'away')),
        change('RENAME into the prefix', ('RENAME', 'away', 'cap:new'), setup=[('RENAME', 'cap:mark', 'away')]),
        change('MOVE', ('MOVE', 'cap:mark', 1)),
        change('COPY', ('COPY', 'cap:mark', 'cap:copy')),
        change('RESTORE', ('RESTORE', 'cap:restored', 0, dump)),
        change('PEXPIREAT', ('PEXPIREAT', 'cap:mark', 1)),
        change('HPEXPIREAT', ('HPEXPIREAT', 'cap:mark', 1, 'FIELDS', 1, 'title')),
        change('a deadline that passes', ('PEXPIRE', 'cap:mark', 1), LINGER, setup=[SWEEP_OFF], touches=False),
        change('a deadline met by an access', ('PEXPIRE', 'cap:mark', 1), LINGER, ('EXISTS', 'cap:mark'), setup=[SWEEP_OFF]),
        change('a field deadline that passes', ('HPEXPIRE', 'cap:mark', 1, 'FIELDS', 1, 'title'), LINGER, setup=[SWEEP_OFF], touches=False),
        change('EVAL', ('EVAL', "return redis.call('DEL', KEYS[1])", 1, 'cap:mark')),
        change('EXEC', ('MULTI',), ('HSET', 'cap:mark', 'title', 'store'), ('RENAME', 'cap:1', 'away'), ('EXEC',)),
        change('JSON.SET', ('JSON.SET', 'jcap:mark', '$.title', '"store"'), requests=ss.asked('jcap', field='@vec')),
        change('FT.ALTER', ('FT.ALTER', 'cap', 'SCHEMA', 'ADD', 'extra', 'TEXT'), requests=ss.asked(words='zeppelin'),
               setup=[('HSET', 'cap:mark', 'extra', 'zeppelin')]),
        change('FT.DROPINDEX', ('FT.DROPINDEX', 'cap')),
        change('FT.DROPINDEX with DD', ('FT.DROPINDEX', 'cap', 'DD')),
        change('FT.ALIASUPDATE', ('FT.ALIASUPDATE', 'al', 'other'), requests=ss.asked('al'), touches=False,
               setup=[('FT.CREATE', 'other', 'PREFIX', 1, 'cap:h', 'SCHEMA', *ss.HASH_SCHEMA), ('FT.ALIASADD', 'al', 'cap')]),
        change('FLUSHALL', ('FLUSHALL',)),
        change('FLUSHDB', ('FLUSHDB', 'ASYNC')),
        change('SWAPDB', ('SWAPDB', 0, 1), setup=[('COPY', 'cap:mark', 'cap:mark', 'DB', 1)]),
    ]


class Changes(Jobs):
    workers = None

    def test_a_change_during_jobs_shows_in_their_replies(self):
        s, c, unused = self.loaded(workers=self.workers)
        b = self.loaded(workers=0)[1]
        c.call('HSET', 'cap:mark', *ss.MARK)
        for name, events, requests, setup, touches in changes(c.call('DUMP', 'cap:mark')):
            with self.subTest(change=name):
                for client in (c, b):
                    client.call('FLUSHALL')
                    ss.load(client, 'plain', SEED)
                    for command in (('HSET', 'cap:mark', *ss.MARK), ('JSON.SET', 'jcap:mark', '$', ss.JSON_MARK), *setup):
                        client.call(*command)
                old = ss.exchange(b, requests)
                before = vs.compute(c)
                got, done = self.during(s, requests, events, touches)
                self.assertEqual(done, b.pipeline(events))
                new = ss.exchange(b, requests)
                self.assertEqual(got, new)
                self.assertFalse([frame for was, frame in zip(old, new) if was == frame], 'the change is not visible in a reply')
                self.assertEqual(self.moved(c, before)[:3], [3, 3, 0])
                for client in (c, b):
                    client.call(*SWEEP_ON)
                wait_for(lambda: c.call('DEBUG', 'DIGEST') == b.call('DEBUG', 'DIGEST'), 30, 'both servers to hold the same data')


def shift(name, *events, setup=(), changed, renewed=None, stopped=None, closed=()):
    renewed = changed if renewed is None else renewed
    return name, events, setup, changed, renewed, renewed if stopped is None else stopped, closed


def shifts(mode):
    base, middle, high, readers = ss.layout(mode)
    every, top = [name for name, unused in readers], vs.top(mode)
    nearer, farther = (every[1:], every[2:]) if mode == 'labels' else (every[1:2], every[2:3])
    mark, other = ('HSET', 'cap:mark', *ss.MARK), ('HSET', 'cap:mark', 'title', 'store', 'kind', 'beta')
    text, gone = ('SET', 'cap:mark', 'text'), ('DEL', 'cap:mark')
    still, lapse = (*top, *SWEEP_OFF), [(*middle, 'PEXPIRE', 'cap:mark', 1), (*top, *LINGER)]
    rows = [
        shift('a document is written at the lowest scope', (*base, *mark), changed=every),
        shift('a document is written at a higher scope', (*high, *mark), changed=farther),
        shift('a string that hides a document is deleted', (*middle, *gone), setup=[(*middle, *text), (*base, *mark)], changed=nearer, renewed=()),
        shift('a hash that hides a document is deleted', (*middle, *gone), setup=[(*middle, *other), (*base, *mark)], changed=nearer),
        shift('a string that hides a document expires', *lapse, setup=[still, (*middle, *text), (*base, *mark)], changed=nearer, renewed=()),
        shift('a document expires', *lapse, setup=[still, (*middle, *mark)], changed=nearer, stopped=()),
        shift('MOVE', (*middle, 'MOVE', 'cap:mark', 1), setup=[(*middle, *mark)], changed=nearer),
        shift('SWAPDB', (*top, 'SWAPDB', 0, 1), setup=[(*base, *mark), (*base, 'COPY', 'cap:mark', 'cap:mark', 'DB', 1)], changed=every)]
    if mode == 'labels':
        beside, hidden = vs.at(mode, 'S//B'), vs.at(mode, 'C//A')
        return rows + [
            shift('LABEL DECLASSIFY', (*middle, 'LABEL', 'DECLASSIFY', 'cap:mark', 'U'), setup=[(*middle, *mark)], changed=every[:1], renewed=every),
            shift('a string is written over a document its writer cannot see', (*beside, *text), setup=[(*hidden, *mark)], changed=every[3:], renewed=()),
            shift('a hash is written over a document its writer cannot see', (*beside, *other),
                  setup=[(*hidden, *mark), (*beside, 'HSET', 'cap:other', 'title', 'store')], changed=every[3:]),
            shift('the first document of a label', (*beside, *mark), changed=every[3:], stopped=())]
    return rows + [
        shift('a string is written over an own copy', (*middle, *text), setup=[(*middle, *mark), (*base, *mark)], changed=nearer),
        shift('a hash is written over an own copy', (*middle, *other), setup=[(*middle, *mark), (*base, *mark)], changed=nearer),
        shift('the first document of an owner', (*readers[3][1], *mark), changed=every[3:], stopped=()),
        shift('OWNERS FORGET', (*top, 'OWNERS', 'FORGET', 'u1'), changed=nearer, renewed=(), stopped=nearer, closed=nearer)]


RIGHTS = {'labels': (('clearance:C', 'clearance:S//A', (), b'*', 3), ('clearance:C', 'clearance:S//A', vs.at('labels', 'C'), b'*', 0),
                     ('clearance:C', 'clearance:U', (), b'*', None), ('clearance:C', 'clearance:U', vs.at('labels', 'C'), b'-ERR invalid label', 0)),
          'owners': (('owner:u1', 'owner:u2', (), b'*', 3), ('owner:u1', 'owner:u2', vs.at('owners', owner='u1'), b'-ERR invalid owner', 0))}


class Scoped(Jobs):
    workers = None
    turns = 1

    def check(self, mode):
        s, c, readers = self.loaded(mode, self.workers)
        twin, b, unused = self.loaded(mode, workers=0)
        twins = {resp: self.callers(twin, 1, 'HELLO', resp)[0] for resp in ss.RESPS}
        for n, (name, events, setup, changed, renewed, stopped, closed) in enumerate(shifts(mode)):
            spared = [reader for reader, unused in readers if reader not in stopped]
            for turn, first in enumerate(list(dict.fromkeys([changed[0], *spared[:1]]))[:self.turns]):
                with self.subTest(change=name, first=first):
                    resp = ss.RESPS[(n + turn) % 2]
                    order = sorted(readers, key=lambda reader: reader[0] != first)
                    asking = [reader for reader, unused in order for unused in ss.COMMANDS]
                    requests = [request for unused, prefix in order for request in ss.asked(prefix=prefix)]
                    for client in (c, b):
                        ss.reload(client, mode, SEED)
                        self.assertEqual([reply for reply in client.pipeline(setup) if isinstance(reply, ServerError)], [])
                    old = ss.exchange(twins[resp], requests)
                    before = vs.compute(c, mode)
                    got, done = self.during(s, requests, events, first in stopped, ('HELLO', resp))
                    self.assertEqual(done, b.pipeline(events))
                    new = ss.exchange(twins[resp], requests)
                    self.assertEqual([was != frame for was, frame in zip(old, new)], [reader in changed for reader in asking], 'the change shows to other readers than it should')
                    self.assertEqual(got, [None if reader in closed else frame for reader, frame in zip(asking, new)])
                    lost = len(ss.COMMANDS) * len(closed)
                    self.assertEqual(self.moved(c, before, mode)[:4], [len(requests), len(requests) - lost, lost, len(ss.COMMANDS) * len(renewed)])
                    for client in (c, b):
                        client.call(*vs.top(mode), *SWEEP_ON)
                    wait_for(lambda: self.digest(c, mode) == self.digest(b, mode), 30, 'both servers to hold the same data')

    def test_a_change_during_jobs_shows_to_the_labels_that_see_it(self):
        self.check('labels')

    def test_a_change_during_jobs_shows_to_the_owners_that_see_it(self):
        self.check('owners')

    def test_a_login_whose_scope_changes_during_jobs_is_answered_with_its_new_rights(self):
        for mode in SCOPED:
            s, c, unused = self.loaded(mode, self.workers)
            twin, b, unused = self.loaded(mode, workers=0)
            top = vs.top(mode)
            for old, new, prefix, start, renewed in RIGHTS[mode]:
                with self.subTest(rule=new, prefix=prefix):
                    for client, rule in ((c, old), (b, new)):
                        client.call(*top, 'ACL', 'SETUSER', 'reader', *ANYONE, rule)
                    before = vs.compute(c, mode)
                    events = [(*top, 'ACL', 'SETUSER', 'reader', new), (*top, *LINGER)]
                    got, done = self.during(s, ss.asked(prefix=prefix), events, None if renewed is None else False, LOGIN)
                    want = ss.exchange(*self.callers(twin, 1, *LOGIN), ss.asked(prefix=prefix))
                    self.assertEqual([frame[:len(start)] for frame in want], [start] * 3)
                    self.assertEqual((done, got), (['OK', 'OK'], [None] * 3 if renewed is None else want))
                    self.assertEqual(self.moved(c, before, mode)[:4], [3, 0, 3, 0] if renewed is None else [3, 3, 0, renewed])

    def test_a_label_renamed_during_jobs_is_unknown_to_the_requests_that_name_it(self):
        s, c, readers = self.loaded('labels', self.workers)
        b = self.loaded('labels', workers=0)[1]
        rename = (*vs.top('labels'), 'CONFIG', 'SET', 'label-levels', 'U,D,S')
        requests = [request for unused, prefix in readers for request in ss.asked(prefix=prefix)]
        before = vs.compute(c, 'labels')
        got, done = self.during(s, requests, [rename], False)
        self.assertEqual((done, b.call(*rename)), (['OK'], 'OK'))
        self.assertEqual(got, ss.exchange(b, requests))
        self.assertEqual([frame == b'-ERR invalid label\r\n' for frame in got], [reader == 'C' for reader, unused in readers for unused in ss.COMMANDS])
        self.assertEqual(self.moved(c, before, 'labels')[:4], [len(requests), len(requests), 0, 0])


class Rules(Jobs):
    def stays(self, c, send, want, fallbacks=0):
        before = vs.compute(c)
        self.assertEqual(send(), want)
        self.assertEqual(self.moved(c, before), [0, 0, 0, 0, fallbacks, 0, 0])

    def leaves(self, c, send, want, jobs=3):
        before = vs.compute(c)
        self.assertEqual(send(), want)
        self.assertEqual(self.moved(c, before), self.jobs(jobs))

    def test_a_server_without_compute_threads_counts_no_job(self):
        c = self.loaded(workers=0)[1]
        self.stays(c, lambda: ss.exchange(c, ss.asked()), ss.exchange(c, ss.asked(), wrapped=True))

    def test_an_index_below_the_size_limit_stays(self):
        c = self.server().client(timeout=120)
        rng = vs.seeded(SEED)
        c.call('FT.CREATE', 'few', 'PREFIX', 1, 'few:', 'SCHEMA', *ss.HASH_SCHEMA)
        c.pipeline([('HSET', 'few:%d' % n, *ss.fields(rng, n)) for n in range(ss.threshold() - 1)])
        for move, command in ((self.stays, None), (self.leaves, ('HSET', 'few:last', *ss.MARK)), (self.stays, ('DEL', 'few:0'))):
            if command:
                c.call(*command)
            move(c, lambda: ss.exchange(c, ss.asked('few')), ss.exchange(c, ss.asked('few'), wrapped=True))

    def test_neither_the_size_nor_a_lapse_of_hidden_data_moves_a_search(self):
        for mode in SCOPED:
            with self.subTest(mode=mode):
                c = self.server(mode).client(timeout=120)
                rng = vs.seeded(SEED)
                base, unused, high, unused_readers = ss.layout(mode)
                c.call(*base, 'FT.CREATE', 'few', 'PREFIX', 1, 'few:', 'SCHEMA', *ss.HASH_SCHEMA)
                c.pipeline([(*high, 'HSET', 'few:h%d' % n, *ss.fields(rng, n)) for n in range(100)])
                c.pipeline([(*base, 'HSET', 'few:%d' % n, *ss.fields(rng, n)) for n in range(ss.threshold() - 1)])
                lapse = [(*vs.top(mode), *SWEEP_OFF), (*high, 'PEXPIRE', 'few:h0', 1), (*vs.top(mode), *LINGER)]
                for commands, jobs in (((), (0, 3)), ([(*base, 'HSET', 'few:last', *ss.MARK)], (3, 3)), (lapse, (3, 0))):
                    c.pipeline(commands)
                    for prefix, n in zip((base, high), jobs):
                        before = vs.compute(c, mode)
                        ss.exchange(c, ss.asked('few', prefix=prefix))
                        self.assertEqual(self.moved(c, before, mode), self.jobs(n))

    def test_a_transaction_a_script_and_a_function_stay(self):
        c = self.loaded()[1]
        want = ss.exchange(c, ss.asked())
        c.call('FUNCTION', 'LOAD', "#!lua name=asking\nredis.register_function('ask', function(keys, args) return redis.call(unpack(args)) end)")
        self.stays(c, lambda: ss.exchange(c, ss.asked(), wrapped=True), want, 3)
        for caller in (('EVAL', 'return redis.call(unpack(ARGV))', 0), ('FCALL', 'ask', 0)):
            self.stays(c, lambda: ss.exchange(c, [(*caller, *request) for request in ss.asked()]), want, 3)

    def test_a_search_read_from_the_log_stays(self):
        s, c, unused = self.loaded(arguments=('--appendonly', 'yes'))
        digest = c.call('DEBUG', 'DIGEST')
        [log] = (s.directory / 'appendonlydir').glob('*.incr.aof')
        with log.open('ab') as handle:
            handle.write(b''.join(encode(request) for request in ss.asked()))
        self.stays(c, lambda: c.call('DEBUG', 'LOADAOF'), 'OK', 3)
        self.assertEqual(c.call('DEBUG', 'DIGEST'), digest)
        self.leaves(c, lambda: ss.exchange(c, ss.asked()), ss.exchange(c, ss.asked(), wrapped=True))

    def test_a_profile_stays(self):
        c = self.loaded()[1]
        search, aggregate, hybrid = ss.exchange(c, ss.asked())
        want = [b'*2\r\n' + search, b'*2\r\n' + aggregate, hybrid.replace(b'*8\r\n', b'*9\r\n', 1)]
        profiles = [('FT.PROFILE', name, command[3:], 'QUERY', *rest) for command, name, *rest in ss.asked()]
        self.stays(c, lambda: [frame[:len(part)] for frame, part in zip(ss.exchange(c, profiles), want)], want, 3)

    def test_a_tracked_connection_stays(self):
        s, c, unused = self.loaded()
        tracked, other = s.client(timeout=120), s.client(timeout=120)
        for client in (tracked, other):
            client.call('HELLO', 3)
        want = ss.exchange(other, ss.asked())
        tracked.call('CLIENT', 'TRACKING', 'ON')
        self.stays(c, lambda: ss.exchange(tracked, ss.asked()), want, 3)
        tracked.call('CLIENT', 'TRACKING', 'OFF')
        self.leaves(c, lambda: ss.exchange(tracked, ss.asked()), want)

    def test_a_scorer_that_reads_payloads_stays(self):
        c = self.loaded()[1]
        c.call('HSET', 'cap:mark', *ss.MARK)
        c.call('FT.CREATE', 'paid', 'PREFIX', 1, 'cap:', 'PAYLOAD_FIELD', 'name', 'SCHEMA', 'title', 'TEXT')
        plain = ('FT.SEARCH', 'paid', '@title:memory', 'WITHSCORES', 'NOCONTENT')
        scored = (*plain, 'SCORER', 'HAMMING', 'PAYLOAD', 'mark')
        first = c.call(*scored)
        self.assertEqual((first[1], float(first[2])), (b'cap:mark', 1))
        self.stays(c, lambda: ss.exchange(c, [scored]), ss.exchange(c, [scored], wrapped=True))
        self.leaves(c, lambda: ss.exchange(c, [plain]), ss.exchange(c, [plain], wrapped=True), 1)

    def lapses(self, command, counter):
        c = self.loaded()[1]
        c.call('HSET', 'cap:mark', *ss.MARK)
        marked, swept = ss.exchange(c, ss.asked()), int(info(c, 'stats')[counter])
        c.pipeline([SWEEP_OFF, command, LINGER])
        lapsed = ss.exchange(c, ss.asked(), wrapped=True)
        self.assertFalse([frame for was, frame in zip(marked, lapsed) if was == frame], 'what has expired still shows in a reply')
        self.stays(c, lambda: ss.exchange(c, ss.asked()), lapsed)
        c.call(*SWEEP_ON)
        wait_for(lambda: int(info(c, 'stats')[counter]) > swept, 30, 'the sweep of what has expired')
        self.leaves(c, lambda: ss.exchange(c, ss.asked()), lapsed)

    def test_an_index_that_still_holds_an_expired_document_stays(self):
        self.lapses(('PEXPIRE', 'cap:mark', 1), 'expired_keys')

    def test_an_index_that_still_holds_an_expired_field_stays(self):
        self.lapses(('HPEXPIRE', 'cap:mark', 1, 'FIELDS', 1, 'title'), 'expired_subkeys')


class Capacity(Jobs):
    def check(self, count, pooled, **options):
        s, c, unused = self.loaded(**options)
        requests = [('FT.SEARCH', 'cap', '@title:memory', 'SORTBY', 'price', 'LIMIT', 0, n + 1) for n in range(count)]
        monitor = self.watched(s, c)
        before = vs.compute(c)
        got, unused = self.during(s, requests, [('HSET', 'cap:mark', *ss.MARK)])
        submitted, completed, cancelled, unused, fallbacks = self.moved(c, before)[:5]
        self.assertEqual((submitted, completed, cancelled, fallbacks), (count, count, 0, count - pooled))
        shown = [int(argv[-1]) - 1 for argv in self.searches(c, monitor)]
        self.assertEqual(shown[:count - pooled], list(range(pooled, count)), 'searches without a worker were not answered in the order they came')
        self.assertEqual(sorted(shown), list(range(count)))
        self.assertEqual(got, ss.exchange(c, requests, wrapped=True))

    def test_searches_beyond_a_full_queue_are_answered_in_order_at_the_tick(self):
        self.check(70, 64)

    def test_searches_beyond_the_memory_budget_are_answered_in_order_at_the_tick(self):
        self.check(5, 0, memory=1024)

    def pressed(self, mode, policy):
        s = self.server(mode)
        c, reader, writer = self.callers(s, 3)
        top = vs.top(mode)
        c.call(*top, 'FT.CREATE', 'room', 'PREFIX', 1, 'room:', 'SCHEMA', 'kind', 'TAG')
        for start in range(0, 40000, 1000):
            c.pipeline([(*top, 'HSET', 'room:%d' % n, 'kind', 'rare' if n < 10 else 'common') for n in range(start, start + 1000)])
        c.call(*top, 'CONFIG', 'SET', 'maxmemory-policy', policy)
        c.call(*top, 'CONFIG', 'SET', 'maxmemory', int(self.report(c, 'memory', mode)['used_memory']) + ROOM)
        with vs.Hold(s, mode, seconds=HOLD):
            reader.send(*top, 'FT.AGGREGATE', 'room', '@kind:{rare}', 'GROUPBY', 1, '@kind', 'REDUCE', 'COUNT', 0, 'AS', 'n')
            c.send(*top, 'INFO', 'server')
            writer.send(*top, 'SET', 'beside', 'value')
            c.send(*top, 'INFO', 'stats')
        self.assertGreater(int(vsim.fields(c.reply())['compute_memory_reserved']), 2 * ROOM, 'the reservation is too small to press on the limit')
        self.assertEqual(writer.reply(), 'OK')
        self.assertEqual(int(vsim.fields(c.reply())['evicted_keys']), 0)
        self.assertEqual(reader.reply(), [1, [b'kind', b'rare', b'n', b'10']])
        self.settled(c, mode)
        self.assertEqual(int(self.report(c, 'stats', mode)['evicted_keys']), 0)
        self.assertEqual(c.call(*top, 'DBSIZE'), 40001)

    def test_a_pending_search_refuses_no_write_and_evicts_no_key(self):
        for mode in ss.MODES:
            for policy in ('noeviction', 'allkeys-random'):
                with self.subTest(mode=mode, policy=policy):
                    self.pressed(mode, policy)


class Clients(Jobs):
    def test_a_deleted_login_gets_no_reply_and_inserts_nothing(self):
        for mode, rules in LOGINS:
            with self.subTest(mode=mode):
                s, c, unused = self.loaded(mode, arguments=LOGGED)
                top, home, rng = vs.top(mode), ss.layout(mode)[1], vs.seeded(SEED)
                c.call(*top, 'ACL', 'SETUSER', 'reader', *ANYONE, *rules)
                vs.fill(c, home, 'set', rng, 4, vs.smallest_job(mode))
                leavers = self.callers(s, 4, *LOGIN)
                monitor = self.watched(s, c)
                before = vs.compute(c, mode)
                with vs.Hold(s, mode, HOLD):
                    for leaver, request in zip(leavers, [*ss.asked(), vs.vadd((), 'set', rng, 4, 'late', 'CAS')]):
                        leaver.send(*request)
                    c.send_many([(*top, 'ACL', 'DELUSER', 'reader'), (*top, *LINGER)])
                self.assertEqual([c.reply(), c.reply()], [1, 'OK'])
                self.assertEqual(self.answers(leavers), [None] * 4)
                self.assertEqual(self.moved(c, before, mode), [4, 0, 4, 0, 0, 0, 0])
                self.untold(c, monitor, mode)
                self.assertEqual(c.call(*home, 'VCARD', 'set'), vs.smallest_job(mode))

    def test_an_insertion_that_needs_no_worker_is_complete_before_its_login_is_deleted(self):
        for mode, rules in LOGINS:
            with self.subTest(mode=mode):
                s, c, unused = self.loaded(mode)
                top, home, rng = vs.top(mode), ss.layout(mode)[1], vs.seeded(SEED)
                c.call(*top, 'ACL', 'SETUSER', 'reader', *ANYONE, *rules)
                vs.fill(c, home, 'set', rng, 4, vs.smallest_job(mode) - 1)
                [leaver] = self.callers(s, 1, *LOGIN)
                before = vs.compute(c, mode)
                with vs.Hold(s, mode, HOLD):
                    leaver.send(*vs.vadd((), 'set', rng, 4, 'late', 'CAS'))
                    c.send(*top, 'ACL', 'DELUSER', 'reader')
                self.assertEqual(c.reply(), 1)
                self.assertEqual(self.answer(leaver), b':1\r\n')
                with self.assertRaises((EOFError, ConnectionError)):
                    leaver.read()
                self.assertEqual(self.moved(c, before, mode), [0] * len(COUNTED))
                self.assertEqual(c.call(*home, 'VCARD', 'set'), vs.smallest_job(mode))

    def test_a_killed_client_gets_no_reply_and_leaves_no_trace(self):
        s, c, unused = self.loaded(arguments=('--slowlog-log-slower-than', '0'))
        victims = [s.client(timeout=120) for unused in ss.asked()]
        kills = [('CLIENT', 'KILL', 'ID', victim.call('CLIENT', 'ID')) for victim in victims]
        monitor = self.watched(s, c)
        before = vs.compute(c)
        with vs.Hold(s, seconds=HOLD):
            for victim, request in zip(victims, ss.asked()):
                victim.send(*request)
            c.send_many(kills)
        self.assertEqual([c.reply() for unused in kills], [1, 1, 1])
        for victim in victims:
            with self.assertRaises((EOFError, ConnectionError)):
                victim.read()
        self.assertEqual(self.moved(c, before), [3, 0, 3, 0, 0, 0, 0])
        self.untold(c, monitor)

    def test_a_client_that_closes_its_connection_is_served_to_the_end(self):
        s, c, unused = self.loaded()
        want = ss.exchange(c, ss.asked(), wrapped=True)
        half, leavers = s.client(timeout=120), [s.client(timeout=120) for unused in want]
        vs.warm([half, *leavers])
        monitor = self.watched(s, c)
        before = vs.compute(c)
        with vs.Hold(s, seconds=HOLD):
            half.send_many(ss.asked())
            half.socket.shutdown(socket.SHUT_WR)
            for leaver, request in zip(leavers, ss.asked()):
                leaver.send(*request)
                leaver.close()
        raw = vs.Raw(half)
        self.assertEqual([ss.steady(raw.frame()) for unused in want], want)
        with self.assertRaises(EOFError):
            half.read()
        self.assertEqual(self.moved(c, before), self.jobs(6))
        self.assertEqual(sorted(argv[0] for argv in self.searches(c, monitor)), sorted(name.encode() for name in ss.COMMANDS * 2))

    def test_clients_that_vanish_during_jobs_leave_nothing_behind(self):
        s, c, unused = self.loaded()
        base = vs.connected(c)
        before = vs.compute(c)
        for n in range(24):
            leaver = Client(s.port, timeout=120)
            leaver.send_many(ss.asked() * 8)
            if n % 2:
                vs.reset(leaver)
            else:
                leaver.close()
        wait_for(lambda: vs.connected(c) == base, 60, 'the server to drop every client that went away')
        self.assertGreater(self.moved(c, before)[0], 0)

    def test_reply_off_and_skip_silence_only_their_own_search(self):
        s, c, unused = self.loaded()
        want = ss.exchange(c, ss.asked(), wrapped=True)
        asker = s.client(timeout=120)
        raw = vs.Raw(asker)
        before = vs.compute(c)
        asker.send_many([('CLIENT', 'REPLY', 'OFF'), *ss.asked(), ('CLIENT', 'REPLY', 'ON')])
        self.assertEqual(raw.frame(), b'+OK\r\n')
        for request, frame in zip(ss.asked(), want):
            asker.send_many([('CLIENT', 'REPLY', 'SKIP'), request, request])
            self.assertEqual(ss.steady(raw.frame()), frame)
        self.assertEqual(asker.call('PING'), 'PONG')
        self.assertEqual(self.moved(c, before), self.jobs(9))

    def test_a_pause_that_starts_during_jobs_does_not_hold_them(self):
        s, c, unused = self.loaded()
        want = ss.exchange(c, ss.asked(), wrapped=True)
        askers, pauser, late = [s.client(timeout=120) for unused in want], s.client(timeout=120), s.client(timeout=120)
        vs.warm([*askers, pauser, late])
        before = vs.compute(c)
        with vs.Hold(s, seconds=HOLD):
            for asker, request in zip(askers, ss.asked()):
                asker.send(*request)
            pauser.send('CLIENT', 'PAUSE', 3000, 'ALL')
            late.send('PING')
        self.assertEqual([ss.steady(vs.Raw(asker).frame()) for asker in askers], want)
        self.assertFalse(late.available(), 'the pause ended before the searches were answered')
        self.assertEqual([pauser.reply(), late.reply()], ['OK', 'PONG'])
        self.assertEqual(self.moved(c, before), self.jobs(3))

    def test_a_login_that_loses_its_rights_during_jobs_is_refused(self):
        s, c, unused = self.loaded()
        for rule in (('-ft.search', '-ft.aggregate', '-ft.hybrid'), ('resetkeys', '~other:*')):
            with self.subTest(rule=rule):
                c.call('ACL', 'SETUSER', 'reader', 'reset', 'on', 'nopass', '~*', '+@all')
                before = vs.compute(c)
                got, done = self.during(s, ss.asked(), [('ACL', 'SETUSER', 'reader', *rule)], login=('AUTH', 'reader', 'x'))
                self.assertEqual(self.moved(c, before)[:3], [3, 3, 0])
                late = s.client(timeout=120)
                late.call('AUTH', 'reader', 'x')
                self.assertEqual((done, got), (['OK'], ss.exchange(late, ss.asked())))
                self.assertEqual([frame[:8] for frame in got], [b'-NOPERM '] * 3)


CROWD = 60
CROWDED = ('FT.SEARCH', 'cap', '@title:memory', 'NOCONTENT')
WORK = (*(('HSET', 'cap:x%d' % n, *ss.MARK) for n in range(100)), ('FT.CREATE', 'extra', 'PREFIX', 1, 'cap:', 'SCHEMA', 'title', 'TEXT'),
        ('FT.ALIASADD', 'al', 'cap'), ('FT.AGGREGATE', 'cap', '*', 'WITHCURSOR', 'COUNT', 1), ('FT.SEARCH', 'cap', 'memory', 'DIALECT', 3))


class Hidden(Jobs):
    def opened(self, mode, lows, others=0, login=(), **options):
        s, c, unused = self.loaded(mode, arguments=LOGGED, **options)
        c.call(*vs.top(mode), 'ACL', 'SETUSER', 'reader', *ANYONE, {'labels': 'clearance:U', 'owners': 'owner:u3'}[mode])
        low, crowd = self.callers(s, lows, *LOGIN), self.callers(s, others, *login)
        c.call(*vs.top(mode), 'SLOWLOG', 'RESET')
        return s, c, low, crowd

    def figures(self, low):
        return {'statistics': [vsim.low_info(low.call('INFO', section)) for section in ('everything', 'commandstats')],
                'connections': vsim.own_clients(low.call('CLIENT', 'LIST')), 'slow log': sorted(logged(low))}

    def view(self, mode, actor=None):
        s, c, (idle, low, other), unused = self.opened(mode, 3)
        if actor:
            client, prefix = (idle, ()) if actor == 'low' else (c, ss.layout(mode)[2])
            self.assertEqual([reply for reply in client.pipeline([(*prefix, *command) for command in WORK]) if isinstance(reply, ServerError)], [])
        other.call('HELLO', 3)
        before = vs.compute(c, mode)
        seen = {'replies': ss.read_battery(low), 'replies in RESP3': ss.read_battery(other)}
        self.assertEqual(self.moved(c, before, mode), self.jobs(len(eligible(mode))))
        seen['definitions'], seen['index'] = low.call('FT._LIST'), [low.call('FT.INFO', name) for name in ('cap', 'jcap')]
        seen['alias'], seen['new index'] = ss.exchange(low, [('FT.SEARCH', name, 'memory') for name in ('al', 'extra')])
        return {**seen, **self.figures(low)}

    def test_hidden_documents_definitions_aliases_and_cursors_change_nothing_a_low_login_reads(self):
        for mode in SCOPED:
            alone, above, among = [self.view(mode, actor) for actor in (None, 'high', 'low')]
            for name, seen in alone.items():
                with self.subTest(mode=mode, figure=name):
                    self.assertEqual(above[name], seen, 'hidden work shows')
                    self.assertNotEqual(among[name], seen, 'visible work does not show')

    def reservation(self, mode):
        s, c, unused = self.loaded(mode)
        [member] = self.callers(s, 1)
        with vs.Hold(s, mode, HOLD):
            member.send(*ss.layout(mode)[2], *CROWDED)
            c.send(*vs.top(mode), 'INFO', 'server')
        taken = int(vsim.fields(c.reply())['compute_memory_reserved'])
        self.assertGreater(taken, 0)
        member.reply()
        return taken

    def crowded(self, mode, kind, memory=512 << 20, login=()):
        s, c, low, crowd = self.opened(mode, 5, 64, login, memory=memory)
        searching, saves = {'queue': 64, 'budget': CROWD}.get(kind, 0), int(self.report(c, 'persistence', mode)['rdb_saves'])
        before = vs.compute(c, mode)
        with vs.Hold(s, mode, HOLD):
            for n, member in enumerate(crowd):
                member.send(*(() if login else ss.layout(mode)[2]), *(CROWDED if n < searching else ('EXISTS', 'cap:1')))
            for client, request in zip(low, ss.asked()):
                client.send(*request)
            c.send(*vs.top(mode), 'BGSAVE' if kind == 'fork' else 'DBSIZE')
            low[3].send('HSET', 'cap:low', *ss.MARK)
            low[4].send_many([('CLIENT', 'LIST'), ('INFO', 'everything')])
        for client in (*crowd, c):
            self.assertNotIsInstance(client.reply(), ServerError)
        seen = {'replies': [self.answer(client) for client in low[:4]], 'connections during jobs': vsim.own_clients(low[4].reply()),
                'statistics during jobs': vsim.low_info(low[4].reply())}
        self.assertIn(b'cap:low', seen['replies'][0], 'a search was answered before the commands that came with it')
        moved = self.moved(c, before, mode)
        wait_for(lambda: self.report(c, 'persistence', mode)['rdb_bgsave_in_progress'] == '0', 60, 'the end of the snapshot')
        saved = int(self.report(c, 'persistence', mode)['rdb_saves']) - saves
        self.assertEqual((moved[0], moved[4], saved), (searching + 3, 3 if searching else 0, int(kind == 'fork')))
        return {**seen, **self.figures(low[4])}

    def crowds(self, mode):
        quiet = self.crowded(mode, 'quiet')
        for kind, options in (('queue', {}), ('fork', {}), ('budget', {'memory': CROWD * self.reservation(mode)})):
            busy = self.crowded(mode, kind, **options)
            for name, seen in quiet.items():
                with self.subTest(kind=kind, figure=name):
                    self.assertEqual(busy[name], seen, 'hidden work shows')
        among = self.crowded(mode, 'queue', login=LOGIN)
        for name in ('connections during jobs', 'connections', 'slow log'):
            with self.subTest(kind='a crowd of the same login', figure=name):
                self.assertNotEqual(among[name], quiet[name], 'visible work does not show')

    def test_a_hidden_crowd_or_a_fork_during_the_jobs_of_a_low_login_changes_nothing_it_reads_with_labels(self):
        self.crowds('labels')

    def test_a_hidden_crowd_or_a_fork_during_the_jobs_of_a_low_login_changes_nothing_it_reads_in_owner_mode(self):
        self.crowds('owners')


class Lifecycle(Jobs):
    LOG = ('--appendonly', 'yes')

    def test_a_fork_or_a_reload_during_jobs_loses_no_reply(self):
        s, c, unused = self.loaded(arguments=self.LOG)
        digest = c.call('DEBUG', 'DIGEST')
        for event, answer, busy in ((('BGSAVE',), 'Background saving started', 'rdb_bgsave_in_progress'),
                                    (('BGREWRITEAOF',), 'Background append only file rewriting started', 'aof_rewrite_in_progress'),
                                    (('DEBUG', 'RELOAD'), 'OK', 'loading'), (('DEBUG', 'LOADAOF'), 'OK', 'loading')):
            with self.subTest(event=' '.join(event)):
                before = vs.compute(c)
                got, done = self.during(s, ss.asked(), [event])
                self.assertEqual(self.moved(c, before)[:3], [3, 3, 0])
                self.assertEqual((done, got), ([answer], ss.exchange(c, ss.asked(), wrapped=True)))
                wait_for(lambda: info(c, 'persistence')[busy] == '0', 60, 'the end of ' + event[0])
                self.assertEqual(c.call('DEBUG', 'DIGEST'), digest)

    def test_a_server_stopped_during_jobs_comes_back_with_the_data_of_an_inline_server(self):
        b = self.loaded(workers=0)[1]
        want = b.call('DEBUG', 'DIGEST'), ss.counts(b.pipeline(ss.COUNTS))
        for stop, arguments in ((('SHUTDOWN', 'SAVE'), ()), (('SHUTDOWN', 'NOSAVE'), self.LOG), (None, self.LOG)):
            with self.subTest(stop=stop or 'SIGTERM'):
                s, c, unused = self.loaded(arguments=arguments)
                askers = [s.client(timeout=120) for unused in range(3)]
                vs.warm(askers)
                vs.Hold(s, seconds=HOLD).__enter__()
                for asker in askers:
                    asker.send_many(ss.asked() * 4)
                self.halt(s, c, stop)
                s.stop()
                s.start()
                c = s.client(timeout=120)
                self.assertEqual((c.call('DEBUG', 'DIGEST'), ss.counts(c.pipeline(ss.COUNTS))), want)


class Expiry(Jobs):
    def test_documents_that_expire_beside_readers_leave_every_count_once(self):
        s, c, unused = self.loaded()
        base = ss.counts(c.pipeline(ss.COUNTS))
        c.pipeline([('HSET', 'cap:late%d' % n, 'title', 'memory') for n in range(40)])
        readers = [s.client(timeout=120) for unused in range(3)]
        seen = [[ss.counts(reader.pipeline(ss.COUNTS))] for reader in readers]
        self.assertEqual(seen, [[[count + 40 for count in base]]] * 3)
        start = ss.now(c)
        c.pipeline([('PEXPIREAT', 'cap:late%d' % n, start + 200 + 10 * n) for n in range(40)])

        def gone():
            for reader in readers:
                reader.send_many(ss.COUNTS)
            for reader, rows in zip(readers, seen):
                rows.append(ss.counts([reader.reply() for unused in ss.COUNTS]))
            return all(rows[-1] == base for rows in seen)
        wait_for(gone, 120, 'every count to fall back to the lasting documents')
        for rows in seen:
            for column in zip(*rows):
                self.assertEqual(list(column), sorted(column, reverse=True), 'a count rose while documents expired')

    def test_documents_evicted_beside_readers_leave_the_index_with_the_keyspace(self):
        s, c, unused = self.loaded()
        readers = [s.client(timeout=120) for unused in range(3)]
        c.call('CONFIG', 'SET', 'maxmemory-policy', 'allkeys-random')
        c.call('CONFIG', 'SET', 'maxmemory', int(info(c, 'memory')['used_memory']) + (1 << 20))
        written = 0

        def evicting():
            nonlocal written
            for reader in readers:
                reader.send_many(ss.asked())
            pages = [('HSET', 'cap:page%d' % n, 'title', 'memory', 'page', 'x' * 4096) for n in range(written, written + 50)]
            self.assertEqual(c.pipeline(pages), [2] * len(pages))
            written += len(pages)
            for reader in readers:
                self.assertFalse([reply for reply in [reader.reply() for unused in ss.asked()] if isinstance(reply, ServerError)])
            return int(info(c, 'stats')['evicted_keys']) > 100
        wait_for(evicting, 120, 'more than a hundred evictions')
        keys, found = c.pipeline([('MULTI',), ('KEYS', 'cap:*'), ('FT.SEARCH', 'cap', '*', 'LIMIT', 0, 0), ('EXEC',)])[3]
        self.assertEqual(found, [len(keys)])
        c.call('CONFIG', 'SET', 'maxmemory', 0)
        self.assertEqual(ss.exchange(c, ss.asked()), ss.exchange(c, ss.asked(), wrapped=True))


class Statistics(Base):
    def observe(self, workers, mode):
        s, c, readers = self.loaded(mode, workers, arguments=LOGGED)
        top, before = vs.top(mode), vs.compute(c, mode)
        c.call(*top, 'CONFIG', 'RESETSTAT')
        c.call(*top, 'SLOWLOG', 'RESET')
        for resp in ss.RESPS:
            ss.battery_replies(s, readers, resp)
        stats, commands, errors = [self.report(c, section, mode) for section in ('stats', 'commandstats', 'errorstats')]
        slow = logged(c, top)
        return self.moved(c, before, mode)[0], {
            'commands': {name: [part for part in value.split(',') if not part.startswith('usec')] for name, value in commands.items()},
            'errors': errors,
            'totals': [stats[name] for name in ('total_commands_processed', 'keyspace_hits', 'keyspace_misses', 'total_error_replies', 'unexpected_error_replies')],
            'slow log': slow}

    def test_jobs_are_counted_and_logged_like_the_searches_of_an_inline_server(self):
        for mode in ss.MODES:
            (jobs, threaded), (none, inline) = self.observe(None, mode), self.observe(0, mode)
            for name in inline:
                self.assertEqual(threaded[name], inline[name], '%s mode: %s' % (mode, name))
            for name in ss.COMMANDS:
                self.assertIn('cmdstat_' + name.lower(), {command.lower() for command in inline['commands']})
            self.assertEqual((jobs > 0, none), (THREADS > 0, 0))

    def test_a_search_is_logged_and_counted_only_where_its_scope_is_seen(self):
        for mode, rules, tags in (('labels', ('clearance:*',), [[1], [2, 1], [3, 2, 1], [4, 3, 2, 1]]), ('owners', ('owners:*', 'owner-shared'), [[1], [2, 1], [3, 1], [4, 1]])):
            with self.subTest(mode=mode):
                s, c, readers = self.loaded(mode, arguments=LOGGED)
                c.call(*vs.top(mode), 'ACL', 'SETUSER', 'reader', *ANYONE, *rules)
                [asker] = self.callers(s, 1, *LOGIN)
                self.watched(s, c)
                before = vs.compute(c, mode)
                for n, (unused, prefix) in enumerate(readers):
                    asker.call(*prefix, 'FT.SEARCH', 'cap', 'memory', 'LIMIT', 0, n + 1)
                self.assertEqual(self.moved(c, before, mode), self.jobs(len(readers)))
                self.assertEqual([[int(argv[-1]) for argv in logged(asker, prefix) if argv[0] == b'FT.SEARCH'] for unused, prefix in readers], tags)
                self.assertEqual([vsim.fields(asker.call(*prefix, 'INFO', 'commandstats')) for unused, prefix in readers[:3]], [{}] * 3)
                counted = {name.lower(): value for name, value in self.report(c, 'commandstats', mode).items()}
                self.assertTrue(counted['cmdstat_ft.search'].startswith('calls=%d,' % len(readers)), counted['cmdstat_ft.search'])


class Cursors(Base):
    def test_a_cursor_reads_like_that_of_an_inline_server_beside_writes_and_a_drop(self):
        seen = []
        for workers in (None, 0):
            s, c, unused = self.loaded(workers=workers)
            reader = ss.Session(s.client(timeout=120), (), False)
            first, second = [reader.send(*request) for request in OPENS]
            idents = [ss.CURSOR_TAIL.search(first).group(2), *(found.group(2) for found in ss.HYBRID_CURSORS.finditer(second))]
            pages = [[reader.clean(first, True), reader.clean(second, True)]]
            for event in (('HSET', 'cap:mark', *ss.MARK), ('DEL', 'cap:1', 'cap:2', 'cap:h3'), ('FT.DROPINDEX', 'cap')):
                c.call(*event)
                pages.append([reader.clean(reader.send('FT.CURSOR', 'READ', 'cap', ident), True) for ident in idents])
            self.assertEqual([[frame[:1] == b'-' for frame in page] for page in pages], [[False] * 2, [False] * 3, [False] * 3, [True] * 3])
            seen.append(pages)
        self.assertEqual(*seen)

    def test_a_cursor_opened_beside_a_write_holds_what_the_write_left(self):
        s, c, unused = self.loaded()
        b = self.loaded(workers=0)[1]
        write = ('HSET', 'cap:mark', *ss.MARK)
        sessions = [ss.Session(client, (), False) for client in (c, b)]
        before = vs.compute(c)
        firsts = self.during(s, OPENS[:1], [write])[0]
        self.assertEqual(self.moved(c, before)[:3], self.jobs(1)[:3])
        if THREADS:
            b.call(*write)
        firsts.append(sessions[1].send(*OPENS[0]))
        rows = [[session.clean(first, True), *session.drain('cap', ss.CURSOR_TAIL.search(first).group(2))] for session, first in zip(sessions, firsts)]
        self.assertEqual(*rows)


FORMS = [(name, args) for name, kind, args in ss.battery() if kind == 'one' and '@graph' not in repr(args)]
FORMS += [('sorted-%d' % n, (*sort, 'LIMIT', 5, 10)) for n, sort in enumerate(ss.SORTS)]
TRIED = ('EVAL', 'return redis.pcall(unpack(ARGV))', 0)


def writes(rng, span=120):
    key, other, away = 'cap:%d' % rng.randrange(span), 'cap:%d' % rng.randrange(span), 'away:%d' % rng.randrange(20)
    document, free = 'jcap:%d' % rng.randrange(80), 'free:%d' % rng.randrange(20)
    return rng.choice((
        [('HSET', key, *ss.fields(rng, rng.randrange(100)))],
        [('HSET', key, 'title', ss.words(rng, 1, 3))],
        [('HDEL', key, 'title', 'price')],
        [('DEL', key)],
        [('UNLINK', key)],
        [('PEXPIREAT', key, 1)],
        [('HPEXPIREAT', key, 1, 'FIELDS', 1, 'title')],
        [('JSON.SET', document, '$', ss.document(rng, rng.randrange(80)))],
        [('JSON.SET', document, '$.title', '"memory"')],
        [('RENAME', key, away)],
        [('RENAME', away, key)],
        [('MOVE', key, 1)],
        [('COPY', key, other, 'REPLACE')],
        [('MULTI',), ('HSET', key, 'title', 'memory'), ('RENAME', key, away), ('HSET', other, 'kind', 'beta'), ('EXEC',)],
        [('SET', free, 1), ('INCR', free), ('GET', free)]))


class Writers(Base):
    def protocol(self, n):
        return 2 if n < 3 else 3

    def stream(self, rng, share, mode, resp):
        commands, jobs = [], 0
        while len(commands) < 60:
            if rng.random() < share:
                name, args = rng.choice(FORMS)
                commands.append(args)
                jobs += not refused(name, resp)
            elif mode == 'plain':
                commands += writes(rng)
            else:
                commands += [(*TRIED, *command) for command in writes(rng, 30) if command[0] not in ('MULTI', 'EXEC')]
        return commands, jobs

    def batch(self, c, monitor, roles, rng, mode):
        before = vs.compute(c, mode)
        streams = [self.stream(rng, 1 if n % 2 else 0.3, mode, self.protocol(n)) for n in range(len(roles))]
        for (client, unused, prefix), (commands, unused_jobs) in zip(roles, streams):
            client.send_many([(*prefix, *command) for command in commands])
        frames = {}
        for (client, echo, prefix), (commands, unused_jobs) in zip(roles, streams):
            raw = vs.Raw(client)
            frames[vs.peer(client)] = echo, prefix, iter([ss.steady(raw.frame()) for unused in commands])
        order = [(who, argv) for who, argv in vs.monitor_collect(monitor, c) if who in frames]
        for (client, unused, unused_prefix), (commands, unused_jobs) in zip(roles, streams):
            sent = [[value if isinstance(value, bytes) else str(value).encode() for value in command] for command in commands]
            self.assertEqual([argv for who, argv in order if who == vs.peer(client)], sent, 'the monitor does not show the commands of a connection as they were sent')
        for who, argv in order:
            echo, prefix, answers = frames[who]
            echo.send(*prefix, *argv)
            self.assertEqual(next(answers), ss.steady(vs.Raw(echo).frame()), 'replayed in the order of the monitor, %r at %r answers differently' % (argv[:6], prefix))
        self.assertEqual(self.moved(c, before, mode)[:3], self.jobs(sum(jobs for unused, jobs in streams))[:3])

    def expire(self, client, batch, mode):
        before, home = self.report(client, 'stats', mode), ss.layout(mode)[1]
        lapses = [('PEXPIRE', 'cap:h%d' % (10 * batch + n), 1) for n in range(5)] + [('HPEXPIRE', 'cap:h%d' % (10 * batch + 5), 1, 'FIELDS', 1, 'title')]
        client.pipeline([(*home, *lapse) for lapse in lapses])

        def swept():
            after = self.report(client, 'stats', mode)
            return [int(after[name]) - int(before[name]) for name in ('expired_keys', 'expired_subkeys')] == [5, 1]
        wait_for(swept, 60, 'the sweep of what has expired')

    def check(self, mode='plain', **options):
        s, c, readers = self.loaded(mode, **options)
        twin, b, unused = self.loaded(mode, workers=0)
        rng = vs.seeded(SEED + 7)
        reading = ([prefix for unused, prefix in readers] * 3)[-3:]
        scopes = [prefix for pair in zip(ss.layout(mode)[:3], reading) for prefix in pair]
        roles = [(s.client(timeout=120), twin.client(timeout=120), prefix) for prefix in scopes]
        for n, (client, echo, unused) in enumerate(roles):
            for one in (client, echo):
                one.call('HELLO', self.protocol(n))
        monitor = self.watched(s, c)
        for batch in range(3):
            self.batch(c, monitor, roles, rng, mode)
            for client in (c, b):
                self.expire(client, batch, mode)
        self.assertEqual(self.digest(c, mode), self.digest(b, mode))
        requests = [args for unused, args in FORMS]
        for unused, prefix in readers:
            self.assertEqual(ss.exchange(c, requests, prefix=prefix), ss.exchange(b, requests, prefix=prefix))
        return c

    def test_writers_and_readers_of_one_index_replay_in_the_order_of_the_monitor(self):
        self.check()

    def test_writers_and_readers_at_several_labels_replay_in_the_order_of_the_monitor(self):
        self.check('labels')

    def test_writers_and_readers_of_several_owners_replay_in_the_order_of_the_monitor(self):
        self.check('owners')

    def test_writers_and_readers_of_one_index_replay_in_the_order_of_the_monitor_with_keyspace_workers(self):
        c = self.check(arguments=('--keyspace-threads', '2'))
        self.assertGreater(int(info(c)['keyspace_jobs_submitted']), 0)


class Control(Base):
    def test_the_thread_sanitizer_still_detects_a_planted_race(self):
        planted_race(self, BINARY)


def chosen(cases, pattern):
    names = unittest.defaultTestLoader.getTestCaseNames
    return unittest.TestSuite(case(name) for case in cases for name in names(case) if fnmatch.fnmatchcase(name, pattern))


def run(suite, timeout):
    def expired(unused_signal, unused_frame):
        print('search threading checks exceeded their wall-clock limit', file=sys.stderr)
        raise SystemExit(124)
    old = signal.signal(signal.SIGALRM, expired)
    signal.alarm(timeout)
    try:
        return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, old)


def main(argv=None):
    global BINARY, THREADS, SEED
    parser = argparse.ArgumentParser(description='Search requests on servers with compute workers against their inline replies; no performance collection.')
    parser.add_argument('--server', type=Path, default=Path(os.environ.get('ESKI_THREADING_BIN', ROOT / 'bin/eski')))
    parser.add_argument('--compute-threads', type=int, default=2)
    parser.add_argument('--seed', type=int, default=0, help='seed of the corpus; printed again when a case fails')
    parser.add_argument('--ports', default=os.environ.get('ESKI_SEARCH_PORTS', ''), help='inclusive port range such as 7100-7199; default: ESKI_SEARCH_PORTS, otherwise any free port')
    parser.add_argument('--case', default='*', help='unittest method glob')
    parser.add_argument('--timeout', type=int, default=1800, help='whole-run wall-clock limit in seconds')
    args = parser.parse_args(argv)
    BINARY = args.server.resolve()
    THREADS = args.compute_threads
    SEED = args.seed
    if args.timeout <= 0 or not BINARY.is_file() or not 0 <= THREADS <= 64:
        parser.error('a positive timeout, a thread count from 0 through 64 and an existing --server binary are required')
    vs.use_ports(args.ports)
    suite = chosen((Placement, Order, Twins, Pairs, Changes, Scoped, Rules, Capacity, Clients, Hidden, Lifecycle, Expiry, Statistics, Cursors, Writers, Control), args.case)
    if suite.countTestCases() == 0:
        parser.error('--case selected no tests')
    return run(suite, args.timeout)


if __name__ == '__main__':
    raise SystemExit(main())
