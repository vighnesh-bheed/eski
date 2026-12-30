import collections
import dataclasses
import json
import time


STATE_CAP = 400000
SECONDS_CAP = 60


def as_json(state):
    return json.loads(json.dumps(dataclasses.asdict(state), default=sorted))


def frozen(value):
    return tuple(frozen(item) for item in value) if isinstance(value, list) else value


def rebuilt(family, witness):
    return family.Scenario(**{name: frozen(value) for name, value in json.loads(json.dumps(witness['scenario'])).items()})


def explore(family, scenario, mutant='', state_cap=STATE_CAP, seconds=SECONDS_CAP):
    started = time.monotonic()
    start = family.initial(scenario)
    predecessor = {start: None}
    queue = collections.deque([start])
    reverse = collections.defaultdict(set)
    forward = collections.defaultdict(set)
    coverage = collections.Counter()
    checked = collections.Counter()
    waiting = collections.Counter()
    terminals = set()
    edges = 0

    def witness(state, failures):
        trace = []
        while predecessor[state] is not None:
            previous, action = predecessor[state]
            trace.append({'action': action, 'state': as_json(state)})
            state = previous
        return {'violations': failures, 'initial': as_json(start), 'trace': list(reversed(trace)),
                'scenario': dataclasses.asdict(scenario), 'mutant': mutant}

    while queue:
        if len(predecessor) > state_cap or time.monotonic() - started > seconds:
            raise AssertionError('finite exploration cap reached; exhaustive success forbidden')
        state = queue.popleft()
        failures = family.invariants(state, scenario)
        if failures:
            return {'exhausted': False, 'states': len(predecessor), 'edges': edges, 'counterexample': witness(state, failures)}
        checked.update(family.INVARIANTS)
        successors = family.steps(state, scenario, mutant)
        if family.terminal(state, scenario):
            terminals.add(state)
        if not successors and not family.terminal(state, scenario):
            return {'exhausted': False, 'states': len(predecessor), 'edges': edges,
                    'counterexample': witness(state, ['deadlock: a writer or the pool can never proceed'])}
        if state.coordinator[0] != 'idle' and all(name.startswith('worker') for name, _ in successors):
            waiting['coordinator_waits_on_the_pool'] += 1
        for action, successor in successors:
            edges += 1
            coverage[action] += 1
            reverse[successor].add(state)
            forward[state].add(successor)
            if successor not in predecessor:
                predecessor[successor] = (state, action)
                queue.append(successor)
    reachable = set(terminals)
    pending = collections.deque(terminals)
    while pending:
        for previous in reverse[pending.popleft()]:
            if previous not in reachable:
                reachable.add(previous)
                pending.append(previous)
    if len(reachable) != len(predecessor):
        stuck = next(state for state in predecessor if state not in reachable)
        return {'exhausted': False, 'states': len(predecessor), 'edges': edges,
                'counterexample': witness(stuck, ['no completion path'])}
    indegree = {state: len(reverse[state]) for state in predecessor}
    ready = collections.deque(state for state, degree in indegree.items() if degree == 0)
    ordered = 0
    while ready:
        state = ready.popleft()
        ordered += 1
        for successor in forward[state]:
            indegree[successor] -= 1
            if indegree[successor] == 0:
                ready.append(successor)
    if ordered != len(predecessor):
        raise AssertionError('progress graph contains a cycle requiring additional fairness analysis')
    return {'exhausted': True, 'states': len(predecessor), 'edges': edges, 'terminals': len(terminals),
            'transition_coverage': dict(coverage), 'invariant_coverage': dict(checked),
            'intentional_wait_states': dict(waiting), 'nonterminal_deadlocks': 0, 'progress_cycles': 0,
            'states_with_completion_path': len(reachable)}


def replay(family, scenario, mutant, witness):
    current = family.initial(scenario)
    for item in witness['trace']:
        choices = [state for action, state in family.steps(current, scenario, mutant)
                   if action == item['action'] and as_json(state) == item['state']]
        if len(choices) != 1:
            raise AssertionError('counterexample replay is ambiguous or invalid')
        current = choices[0]
    return current


def reject(family, name, expected):
    for scenario in family.scenarios():
        found = explore(family, scenario, name).get('counterexample')
        if found is not None:
            break
    else:
        raise AssertionError('meaningful mutant survived: ' + name)
    if not set(found['violations']) & set(expected):
        raise AssertionError('mutant %s failed for an unexpected reason: %r' % (name, found['violations']))
    scenario = rebuilt(family, found)
    final = replay(family, scenario, name, found)
    if found['violations'][0].startswith(('deadlock', 'no completion')):
        if family.steps(final, scenario, name) and found['violations'][0].startswith('deadlock'):
            raise AssertionError('deadlock witness of %s still has successors' % name)
    elif not family.invariants(final, scenario):
        raise AssertionError('counterexample of %s does not violate an invariant on replay' % name)
    return {'rejected': True, 'replayed': True, **found}


def verify(family):
    results = []
    for scenario in family.scenarios():
        result = explore(family, scenario)
        if not result['exhausted']:
            raise AssertionError(json.dumps(result['counterexample'])[:4000])
        results.append({'scenario': dataclasses.asdict(scenario), **result})
    mutants = {name: reject(family, name, expected) for name, expected in family.MUTANTS.items()}
    coverage = collections.Counter()
    checked = collections.Counter()
    for result in results:
        coverage.update(result['transition_coverage'])
        checked.update(result['invariant_coverage'])
    missing = set(family.TRANSITIONS) - coverage.keys()
    if missing:
        raise AssertionError('uncovered pin transitions: ' + ', '.join(sorted(missing)))
    unknown = coverage.keys() - set(family.TRANSITIONS)
    if unknown:
        raise AssertionError('undeclared pin transitions: ' + ', '.join(sorted(unknown)))
    if set(checked) != set(family.INVARIANTS):
        raise AssertionError('independent invariant inventory is incomplete')
    return {'bounds': {**family.BOUNDS, 'state_cap_per_scenario': STATE_CAP, 'seconds_cap_per_scenario': SECONDS_CAP},
            'exhausted': True, 'scenarios': results, 'scenario_count': len(results),
            'states': sum(result['states'] for result in results), 'edges': sum(result['edges'] for result in results),
            'invariants': family.INVARIANTS, 'transition_coverage': dict(coverage), 'invariant_coverage': dict(checked),
            'rejected_mutants': mutants,
            'liveness': 'Every reachable state has a terminal path and the progress graph is acyclic. Completion assumes fair worker steps and searches that terminate; the coordinator waits only on the pool and runs no other command while it waits.',
            'ordering': 'Sequentially consistent abstract steps; the pool mutex publishes queue and state changes and the release store of the completed state ends the reading of a job. No weak-memory or machine-code race proof.'}
