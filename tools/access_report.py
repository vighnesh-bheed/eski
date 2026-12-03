import importlib.util
import math
import re
import statistics
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


shared = load('eski_reference_run', ROOT / 'bench/reference_run.py')
number, middle, spread = shared.number, shared.middle, shared.spread
TENANT_SCHEMA = 'eski-baseline-tenants-v1'
TENANT_STEP = shared.TENANT_STEP
COMPETITORS = shared.STOCK_COMPETITORS
OFF = 'eski-access-off'
GROUPS = (('Eski owner mode against ACL users', 'eski-owners', COMPETITORS),
          ('Eski with access off against ACL users', 'eski', COMPETITORS),
          ('Eski owner mode against Eski with access off (not a competitor)', 'eski-owners', (OFF,)),
          ('Eski labels on against Eski with access off (not a competitor)', 'eski-labelled', (OFF,)))
SOURCE_OF = {OFF: 'eski'}
QUANTITIES = (('throughput', 'ops_per_sec', 'ops/s', True), ('p99', 'p99_us', 'us', False))
MEMORY = (('users_resident_bytes', 'bytes per tenant, users only, resident'), ('loaded_resident_bytes', 'bytes per tenant with its keys, resident'))
AUTH_UNIT = 'ns of server CPU per AUTH beyond a PING'
BELOW_RESOLUTION = 'below resolution: the median server CPU per AUTH beyond a PING was at or below zero'
MODE_STEP = re.compile(r'(labelled|owners-shared|owners-user|owners-only-user)(-threads)?')
CHECK_LINE = re.compile(r'(labelled|owners-shared|owners-user|owners-only-user) (conformance|scripting|vectorset|compare|smoke): '
                        r'(\d+) differences, (\d+) unexpected, (\d+) stale; by category: (.*)')
SMOKE_LINE = re.compile(r'^passed: (\d+) failed: (\d+)$', re.M)
ITEM_LINE = re.compile(r'(pass|FAIL)\s+(\S+)\s+(\S+)(?: \((\d+) tests?\))?\s*')
FUNCTIONAL = re.compile(r'functional(?:-(\d+))?/summary\.json')
RUNNERS = ('conformance', 'scripting', 'vectorset', 'compare', 'smoke')
ACCESS_PACKAGES = ('src/label', 'src/owner')
SCRIPT_MODES = ('off', 'labelled', 'owners')
NOT_COVERED = (
    'The label proofs (python3 -I proofs/verify.py --project label) are not run by the exam, and they are stale until the deferred proof work '
    'brings them up to the current label rules.',
    'No probe in the tree measures whether state that another tenant holds (a WATCH, client tracking, a save child) changes the cost of a '
    'tenant\'s commands, so the exam runs none; timing stays outside the documented guarantees of labels and owners (docs/owners.md, What '
    'stays observable).',
    'The timing probes of access-owner-scale record idle CPU and user against shared round trips without a bound in the tree.',
    'The tenant step probes reads, existence, types, deletes and writes of another tenant\'s key, listing, counting and drawing, INFO keyspace, '
    'MEMORY STATS, a command that names another owner or the shared partition, FLUSHDB, FUNCTION LOAD, FUNCTION LIST and CLIENT TRACKING '
    'OFF; it does not probe what client tracking, keyspace notifications or pub/sub deliver, nor any other command a tenant line allows.',
    'The tenant line of the competitors, of Eski with access off and of Eski with labels on denies the function and script commands '
    '(@scripting) and CLIENT with client tracking, as a careful operator would. On a line that allows them, one tenant can list, dump and '
    'flush every tenant\'s functions and flush the script cache (the Redis and Dragonfly category pages), and whether broadcast tracking then '
    'sends one tenant the key names another writes is a manual check outside the exam. Labels do not separate tenants at one level: with '
    'labels on, a cached script is visible to, and tracking invalidations reach, every login at a dominating label. In owner mode a tenant keeps @scripting '
    'and CLIENT TRACKING: libraries change only at operator top, the script cache follows the owner and tracking invalidations reach only '
    'the connections whose owner sees the written key (docs/owners.md, Server-wide channels); of these the step probes only FUNCTION LOAD, '
    'FUNCTION LIST and whether CLIENT TRACKING is refused.',
    'Every engine shares one maxmemory between all tenants, so a tenant that fills memory learns how much the others hold; owner mode '
    'documents this with timing and connection ids in docs/owners.md, What stays observable.',
    'The tenant step keeps 32 tenants active at a time; at 1,000 and 100,000 tenants the others hold users and keys but send nothing.',
)


def note(cells, key, figure, limited, reason):
    cell = cells.setdefault(key, dict(values=[], limited=0, reasons=set()))
    cell['values'].append(figure)
    cell['limited'] += int(bool(limited))
    if reason:
        cell['reasons'].add(reason)


def tenant_cells(summaries):
    cells = {}
    for summary in summaries:
        counts = [count for count in summary.get('tenant_counts') or [] if isinstance(count, int)]
        largest = max(counts) if counts else None
        workloads = [name for name in summary.get('workloads') or [] if isinstance(name, str)]
        for block in summary.get('blocks') or []:
            if not isinstance(block, dict) or not block.get('timed'):
                continue
            target, count = block.get('target'), block.get('tenants')
            runs = {run.get('workload'): run for run in block.get('runs') or [] if isinstance(run, dict)}
            for workload in workloads:
                run = runs.get(workload) or {}
                good = run.get('valid') is True
                reason = None if good else str(run.get('reason') or block.get('error') or 'not measured')
                for quantity, field, _, _ in QUANTITIES:
                    note(cells, (target, count, workload, quantity), number(run.get(field)) if good else None, good and run.get('client_limited'), reason)
            if count == largest:
                figures = block.get('per_tenant') if isinstance(block.get('per_tenant'), dict) else {}
                for field, _ in MEMORY:
                    figure = number(figures.get(field))
                    note(cells, (target, count, 'memory', field), figure, False, None if figure is not None else str(block.get('error') or 'no memory figure'))
            auth = block.get('auth') if isinstance(block.get('auth'), dict) else {}
            figure = number(auth.get('auth_server_ns'))
            note(cells, (target, count, 'auth', 'auth_server_ns'), figure, False, None if figure is not None else str(block.get('error') or 'no AUTH figure'))
    return cells


def value_of(cell):
    found = [value for value in cell['values'] if value is not None]
    return dict(median=middle(found), spread=spread(found), valid=len(found), planned=len(cell['values']), client_limited=cell['limited'],
                reasons=sorted(cell['reasons']))


def failed_value(reason):
    return dict(median=None, spread=None, valid=0, planned=0, client_limited=0, reasons=[reason])


def below_resolution(value, quantity):
    return quantity == 'auth' and value['median'] is not None and value['median'] <= 0


def grouped(step, area, group, key, case, quantity, unit, higher, cells, failed, reused):
    own, others = group[1], group[2]
    if own in failed:
        values = dict(eski=failed_value(failed[own]))
    elif (own,) + key in cells:
        values = dict(eski=value_of(cells[(own,) + key]))
    else:
        return []
    if below_resolution(values['eski'], quantity):
        return []
    for other in others:
        source = SOURCE_OF.get(other, other)
        if reused and source in COMPETITORS:
            continue
        if source in failed:
            values[other] = failed_value(failed[source])
        elif (source,) + key in cells:
            value = value_of(cells[(source,) + key])
            values[other] = dict(value, median=None, spread=None, valid=0, reasons=[BELOW_RESOLUTION]) if below_resolution(value, quantity) else value
    return [dict(step=step, area=area, case=case, name=case, quantity=quantity, unit=unit, higher=higher, values=values,
                 against_competitors=any(SOURCE_OF.get(other, other) in COMPETITORS for other in others))]


def tenant_entries(step, area, summaries):
    summaries = [summary for summary in summaries if isinstance(summary, dict) and summary.get('timed')]
    if not summaries:
        return []
    cells = tenant_cells(summaries)
    reused = any(isinstance(summary.get('competitors_from_reference'), dict) for summary in summaries)
    failed = {}
    why = dict(refused='cannot express the tenant line', isolation='failed the isolation check')
    for summary in summaries:
        for target, check in (summary.get('verify') or {}).items():
            if isinstance(check, dict) and check.get('holds') is False:
                failed[target] = '%s at verification: %s' % (why.get(check.get('failure'), 'not measured'), check.get('reason'))
    counts = sorted({count for summary in summaries for count in summary.get('tenant_counts') or [] if isinstance(count, int)})
    workloads = list(dict.fromkeys(name for summary in summaries for name in summary.get('workloads') or [] if isinstance(name, str)))
    found = []
    for group in GROUPS:
        for count in counts:
            for workload in workloads:
                for quantity, _, unit, higher in QUANTITIES:
                    found += grouped(step, area, group, (count, workload, quantity), '%s, %d tenants, %s' % (group[0], count, workload), quantity, unit,
                                     higher, cells, failed, reused)
            found += grouped(step, area, group, (count, 'auth', 'auth_server_ns'), '%s, %d tenants, AUTH' % (group[0], count), 'auth', AUTH_UNIT, False,
                             cells, failed, reused)
        if counts:
            for field, unit in MEMORY:
                found += grouped(step, area, group, (counts[-1], 'memory', field), '%s, %d tenants, %s' % (group[0], counts[-1], field), 'bytes', unit,
                                 False, cells, failed, reused)
    return found


def read_text(source, name):
    try:
        return source.text(name)
    except (KeyError, ValueError, OSError):
        return ''


def ratio_of(value, reference):
    value, reference = number(value), number(reference)
    if value is None or reference is None or reference == 0:
        return None
    found = value / reference
    return found if math.isfinite(found) else None


def functional_summary(source):
    stage = ((source.json('summary.json') or {}).get('stages') or {}).get('functional') or {}
    names = [stage['artifact']] if isinstance(stage.get('artifact'), str) else []
    names += sorted((name for name in source.names() if FUNCTIONAL.fullmatch(name)), key=lambda name: -int(FUNCTIONAL.fullmatch(name).group(1) or 1))
    for name in names:
        value = source.json(name)
        if value and isinstance(value.get('steps'), list):
            return name.rpartition('/')[0], value
    return None, None


def step_rows(functional):
    return [row for row in functional.get('steps') or [] if isinstance(row, dict) and isinstance(row.get('step'), str)]


def step_log(source, directory, row):
    return read_text(source, '%s/%s' % (directory, row.get('log') or row['step'] + '.log'))


def totals(source, folder, runner):
    if runner in ('conformance', 'scripting', 'vectorset'):
        found = (source.json('%s/%s.json' % (folder, runner)) or {}).get('totals') or {}
        return dict(passed=found.get('passed'), failed=found.get('failed'))
    if runner == 'compare':
        found = source.json(folder + '/compare.json') or {}
        return dict(passed=found.get('passed'), failed=found.get('failed'))
    match = SMOKE_LINE.search(read_text(source, folder + '/smoke.log'))
    return dict(passed=int(match[1]), failed=int(match[2])) if match else dict(passed=None, failed=None)


def modes(source, directory, functional, missing):
    if functional is None:
        return []
    rows = {row['step']: row for row in step_rows(functional)}
    planned = [name for name in functional.get('planned') or [] if isinstance(name, str) and MODE_STEP.fullmatch(name)]
    if not planned:
        missing.append('the functional check of this run (profile %s) plans no labelled or owner mode step' % functional.get('profile'))
        return []
    found = []
    for name in planned:
        row = rows.get(name)
        if row is None:
            found.append(dict(step=name, state='not run', exit_code=None, seconds=None, error=None, runners=[]))
            continue
        checks = {}
        for line in step_log(source, directory, row).splitlines():
            match = CHECK_LINE.fullmatch(line.strip())
            if match:
                checks[match[2]] = dict(differences=int(match[3]), unexpected=int(match[4]), stale=int(match[5]), categories=match[6])
        runners = []
        for runner in RUNNERS:
            entry = dict(runner=runner, differences=None, unexpected=None, stale=None, categories=None)
            entry.update(checks.get(runner) or {})
            entry.update(totals(source, '%s/%s' % (directory, name), runner))
            runners.append(entry)
        found.append(dict(step=name, state='passed' if row.get('exit_code') == 0 else 'failed', exit_code=row.get('exit_code'), seconds=row.get('seconds'),
                          error=row.get('error'), runners=runners))
    return found


def twins(source, directory, functional, missing):
    if functional is None:
        return []
    found = []
    counted = False
    for row in step_rows(functional):
        if not row['step'].startswith('packages-drivers'):
            continue
        items = []
        for line in step_log(source, directory, row).splitlines():
            match = ITEM_LINE.fullmatch(line)
            if match and 'twins' in match[3]:
                items.append(match)
        tests = [int(match[4]) for match in items if match[4]]
        counted = counted or bool(tests)
        found.append(dict(step=row['step'], exit_code=row.get('exit_code'), runs=len(items), passed=sum(1 for match in items if match[1] == 'pass'),
                          failed=sorted({match[2] for match in items if match[1] == 'FAIL'}), drivers=sorted({match[2] for match in items}),
                          tests=sum(tests) if tests else None))
    if not found:
        missing.append('the functional check of this run ran no packages-drivers step, so no twin driver result is read')
    elif not counted:
        missing.append('the packages-drivers logs give one line per twin driver; the number of twin comparisons inside each driver is not in the run')
    return found


def packages(source, directory, functional, missing):
    if functional is None:
        return []
    found = []
    for row in step_rows(functional):
        if not row['step'].startswith('packages-') or row['step'].startswith('packages-drivers'):
            continue
        for line in step_log(source, directory, row).splitlines():
            match = ITEM_LINE.fullmatch(line)
            if match and match[3] in ACCESS_PACKAGES:
                found.append(dict(step=row['step'], mode=match[2], package=match[3], state='passed' if match[1] == 'pass' else 'failed',
                                  tests=int(match[4]) if match[4] else None))
    if not found:
        missing.append('no test line of %s is in the package logs of the functional check of this run' % ' or '.join(ACCESS_PACKAGES))
    return found


def figure(value, digits=3):
    value = number(value)
    return None if value is None else round(value, digits)


def probes(source, missing):
    scale = source.json('access-owner-scale/rep-01/result.json')
    if scale is None:
        missing.append('the run holds no access-owner-scale result, so its owner isolation checks and timing probes are not read')
        return []
    timing = scale.get('timing') if isinstance(scale.get('timing'), dict) else {}
    checks, failures = scale.get('checks'), scale.get('failures')
    found = [dict(probe='owner isolation during the scale load', source='access-owner-scale',
                  measures='each user reads its own key and element, the shared graph, and not its neighbour\'s element, while users are loaded',
                  result='%s checks, %s failures' % (checks, failures), bound='no failure',
                  met=isinstance(failures, int) and failures == 0 and isinstance(checks, int) and checks > 0)]
    if not timing:
        missing.append('the access-owner-scale result holds no timing probes')
        return found
    without = timing.get('idle_without_owners') if isinstance(timing.get('idle_without_owners'), dict) else {}
    holding = timing.get('idle_with_owners') if isinstance(timing.get('idle_with_owners'), dict) else {}
    found.append(dict(probe='idle server CPU with owners', source='access-owner-scale', measures='server CPU while idle before and after the users exist',
                      result='%s s in %s s with %s users, %s s in %s s before' % (figure(holding.get('server_cpu_s')), figure(holding.get('wall_s')),
                                                                                    scale.get('users'), figure(without.get('server_cpu_s')),
                                                                                    figure(without.get('wall_s'))),
                      bound='none in the tree', met=None))
    latency = timing.get('latency') if isinstance(timing.get('latency'), dict) else {}
    for kind in ('get', 'vsim'):
        user = latency.get('user_' + kind) if isinstance(latency.get('user_' + kind), dict) else {}
        common = latency.get('shared_' + kind) if isinstance(latency.get('shared_' + kind), dict) else {}
        found.append(dict(probe='user against shared %s round trip' % kind.upper(), source='access-owner-scale',
                          measures='the median round trip of a user\'s %s against the shared reader\'s, alternating' % kind.upper(),
                          result='%s us against %s us, ratio %s' % (figure(user.get('median_us')), figure(common.get('median_us')),
                                                                    figure(ratio_of(user.get('median_us'), common.get('median_us')))),
                          bound='none in the tree', met=None))
    return found


def tenant_summaries(source):
    pattern = re.compile(re.escape(TENANT_STEP) + r'/rep-\d+/run/summary\.json')
    found = []
    for name in source.names():
        if pattern.fullmatch(name):
            value = source.json(name)
            if value and value.get('schema') == TENANT_SCHEMA:
                found.append(value)
    return found


def by_count(summary, target, pick):
    found = {}
    for block in summary.get('blocks') or []:
        if isinstance(block, dict) and block.get('timed') and block.get('target') == target:
            value = pick(block)
            if value is not None:
                found.setdefault(block.get('tenants'), []).append(value)
    return {str(count): middle(values) for count, values in sorted(found.items(), key=lambda item: number(item[0]) or 0)}


def auth_part(block, name, field):
    auth = block.get('auth') if isinstance(block.get('auth'), dict) else {}
    part = auth.get(name) if isinstance(auth.get(name), dict) else {}
    return number(part.get(field)) if name else number(auth.get(field))


def state_of(verify, checks, passed, refused):
    if passed < checks:
        return 'failed'
    if verify.get('failure') == 'refused':
        return 'cannot express the tenant line'
    if not checks:
        return 'not measured'
    if verify.get('holds') is not True:
        return 'held, not measured'
    if refused:
        return 'held; refused the tenant line at %s tenants' % ', '.join(str(count) for count in refused)
    return 'held'


def resolution(figures):
    return {count: 'below resolution' if isinstance(figure, (int, float)) and figure <= 0 else figure for count, figure in figures.items()}


def isolation(source, missing):
    summaries = tenant_summaries(source)
    if not summaries:
        missing.append('the run holds no %s summary, so the tenant isolation checks and what a tenant learns are not read' % TENANT_STEP)
        return []
    found = []
    for summary in summaries:
        attackers = summary.get('attacker') if isinstance(summary.get('attacker'), dict) else {}
        for target in summary.get('targets') or []:
            checks = passed = 0
            refused, failed_at = set(), set()
            for block in summary.get('blocks') or []:
                if isinstance(block, dict) and block.get('target') == target:
                    if block.get('timed') and block.get('failure') == 'refused':
                        refused.add(str(block.get('tenants')))
                    for run in block.get('runs') or []:
                        if isinstance(run, dict) and isinstance(run.get('isolation'), dict):
                            checks += 1
                            passed += int(run['isolation'].get('passed') is True)
                            if run['isolation'].get('passed') is not True:
                                failed_at.update(str(name) for name in run['isolation'].get('failed') or [])
            verify = (summary.get('verify') or {}).get(target) or {}
            learned = attackers.get(target) if isinstance(attackers.get(target), dict) else {}
            forms = learned.get('forms') if isinstance(learned.get('forms'), dict) else {}
            state = state_of(verify, checks, passed, sorted(refused, key=lambda item: number(item) or 0))
            if state.startswith('held'):
                learns = learned.get('summary')
            elif failed_at:
                learns = 'the isolation check failed at %s' % ', '.join(sorted(failed_at))
            else:
                learns = verify.get('reason')
            found.append(dict(target=target, holds=state, reason=verify.get('reason'), checks=checks, passed=passed,
                              read=forms.get('read'), absent=forms.get('read-absent'), write=forms.get('write'), listing=forms.get('list-scan'),
                              counting=forms.get('count'), denials=learned.get('denials') or [], existence_hidden=learned.get('existence_hidden'),
                              learns=learns,
                              auth_server_ns=resolution(by_count(summary, target, lambda block: auth_part(block, None, 'auth_server_ns'))),
                              auth_p50_us=by_count(summary, target, lambda block: auth_part(block, 'auth', 'p50_us')),
                              ping_p50_us=by_count(summary, target, lambda block: auth_part(block, 'ping', 'p50_us')),
                              users_resident_bytes=by_count(summary, target,
                                                            lambda block: number((block.get('per_tenant') or {}).get('users_resident_bytes'))),
                              loaded_resident_bytes=by_count(summary, target,
                                                             lambda block: number((block.get('per_tenant') or {}).get('loaded_resident_bytes')))))
    return found


def tenant_runs(source):
    found = []
    for summary in tenant_summaries(source):
        runs = [run for block in summary.get('blocks') or [] if isinstance(block, dict) and block.get('timed')
                for run in block.get('runs') or [] if isinstance(run, dict)]
        reference = summary.get('competitors_from_reference') if isinstance(summary.get('competitors_from_reference'), dict) else {}
        unused = summary.get('reference_not_used') if isinstance(summary.get('reference_not_used'), dict) else {}
        found.append(dict(exit_code=summary.get('exit_code'), error=summary.get('error'), problems=[str(item) for item in summary.get('problems') or []],
                          findings=[str(item) for item in summary.get('findings') or []], competitors_from=reference.get('run'),
                          reference_not_used=unused.get('reason'), timed_runs=len(runs),
                          above_cool_temp=sum(1 for run in runs if run.get('above_cool_temp') is True),
                          cool_temp_c=(summary.get('gates') or {}).get('cool_temp_c') if isinstance(summary.get('gates'), dict) else None))
    return found


def script_costs(value):
    names = [item.get('name') for item in value.get('binaries') or [] if isinstance(item, dict)]
    runs = ((value.get('runs') or {}).get(names[0]) or {}) if names else {}
    found = {}
    for workload, rows in sorted(runs.items()):
        costs = [number(row.get('server_cpu_s')) * 1e6 / row['commands'] for row in rows or []
                 if isinstance(row, dict) and number(row.get('server_cpu_s')) is not None and isinstance(row.get('commands'), int) and row['commands'] > 0]
        if costs:
            found[workload] = statistics.median(costs)
    return found


def speed(source, rows, missing):
    found = []
    costs = {}
    for mode in SCRIPT_MODES:
        value = source.json('access-scripts-%s/rep-01/result.json' % mode)
        if value is None:
            missing.append('the run holds no access-scripts-%s result' % mode)
            continue
        costs[mode] = script_costs(value)
    for mode in ('labelled', 'owners'):
        if mode not in costs or 'off' not in costs:
            continue
        for workload, cost in sorted(costs[mode].items()):
            base = costs['off'].get(workload)
            found.append(dict(source='access-scripts', case=workload, mode=mode, against='access off', value=cost, reference=base,
                              unit='us of server CPU per command', ratio=ratio_of(cost, base)))
    tenant = [row for row in rows if isinstance(row, dict) and row.get('step') == TENANT_STEP and row.get('quantity') == 'throughput']
    for row in tenant:
        found.append(dict(source=TENANT_STEP, case=row.get('case'), mode=str(row.get('case') or '').split(',')[0], against=row.get('best'),
                          value=row.get('eski_value'), reference=row.get('best_value'), unit=row.get('unit'), ratio=row.get('ratio')))
    if not tenant:
        missing.append('the ranking holds no throughput row of %s' % TENANT_STEP)
    return found


def section(source, rows=()):
    missing = []
    directory, functional = functional_summary(source)
    if functional is None:
        missing.append('the run holds no functional summary, so the labelled and owner modes, the twin drivers and the label and owner package tests '
                       'are not read')
    return dict(functional=(directory + '/summary.json') if functional is not None else None,
                modes=modes(source, directory, functional, missing), twins=twins(source, directory, functional, missing),
                packages=packages(source, directory, functional, missing), isolation=isolation(source, missing), tenant_runs=tenant_runs(source),
                probes=probes(source, missing),
                speed=speed(source, list(rows), missing), not_covered=list(NOT_COVERED), missing=missing)


def shown(value):
    if value is None:
        return ''
    if isinstance(value, bool):
        return 'yes' if value else 'no'
    if isinstance(value, float):
        return '%.3g' % value
    if isinstance(value, (list, tuple)):
        return ', '.join(shown(item) for item in value)
    if isinstance(value, dict):
        return '; '.join('%s: %s' % (name, shown(item)) for name, item in value.items())
    return str(value).replace('|', '\\|').replace('\n', ' ')


def table(head, rows):
    lines = ['| ' + ' | '.join(head) + ' |', '| ' + ' | '.join('---' for _ in head) + ' |']
    return lines + ['| ' + ' | '.join(shown(item) for item in row) + ' |' for row in rows]


def markdown_lines(found):
    lines = ['', '## Access boundary', '',
             'Read from this run\'s own files; a source the run does not hold is listed under missing sources and never filled in. The functional '
             'summary read is %s.' % (found.get('functional') or 'missing'), '', '### Key isolation through the probed commands, and what a tenant learns',
             '']
    if found.get('isolation'):
        lines += table(('Engine', 'Key isolation', 'Checks passed', 'Another tenant\'s key', 'An absent name', 'A write', 'Listing (SCAN)',
                        'Counting (DBSIZE)', 'What a tenant learns'),
                       [(row['target'], row['holds'], '%s of %s' % (row['passed'], row['checks']), row['read'], row['absent'], row['write'],
                         row['listing'], row['counting'], row['learns'] or row['reason']) for row in found['isolation']])
        lines += ['', 'Labels have no competitor: the labelled row runs the same ACL users with labels on and is ranked against Eski with access off.']
        for item in found.get('tenant_runs') or []:
            lines += ['', 'The tenant step exited %s%s. Problems: %s. Findings: %s. %s of %s timed runs started or ended above the cool '
                      'temperature of %s C.' % (item['exit_code'], ' with the error %s' % item['error'] if item['error'] else '',
                                                '; '.join(item['problems']) or 'none', '; '.join(item['findings']) or 'none', item['above_cool_temp'],
                                                item['timed_runs'], item['cool_temp_c'])]
            if item['competitors_from']:
                lines += ['', 'The competitors were verified in this run and timed in the reference run %s: their speed, AUTH and memory figures '
                          'are that run\'s, so their AUTH and memory cells below are empty.' % item['competitors_from']]
            elif item['reference_not_used']:
                lines += ['', 'The reference run was not used, so the competitors were timed in this run: %s.' % item['reference_not_used']]
        lines += ['', '### AUTH and memory of the tenants', '',
                  'Memory is the growth of the server process\'s resident size per tenant on every engine. The engines\' own used_memory figures '
                  'stay in the step\'s summary only, because Eski\'s used_memory does not count its ACL users, so it cannot be compared with an '
                  'engine whose figure does.', '']
        lines += table(('Engine', 'AUTH server ns beyond a PING', 'AUTH p50 us', 'PING p50 us', 'Users only, resident bytes per tenant',
                        'With keys, resident bytes per tenant'),
                       [(row['target'], row['auth_server_ns'], row['auth_p50_us'], row['ping_p50_us'], row['users_resident_bytes'],
                         row['loaded_resident_bytes']) for row in found['isolation']])
    lines += ['', '### Labelled and owner modes of the functional check', '']
    if found.get('modes'):
        lines += table(('Step', 'State', 'Runner', 'Passed', 'Failed', 'Differences', 'Unexpected', 'Stale'),
                       [(row['step'], row['state'], runner['runner'], runner['passed'], runner['failed'], runner['differences'], runner['unexpected'],
                         runner['stale']) for row in found['modes'] for runner in row['runners'] or [dict(runner='', passed=None, failed=None,
                                                                                                          differences=None, unexpected=None, stale=None)]])
    lines += ['', '### Twin drivers', '']
    if found.get('twins'):
        lines += table(('Step', 'Exit', 'Driver runs', 'Passed', 'Failed drivers', 'Tests'),
                       [(row['step'], row['exit_code'], row['runs'], row['passed'], row['failed'], row['tests']) for row in found['twins']])
    lines += ['', '### Label and owner package tests', '']
    if found.get('packages'):
        lines += table(('Step', 'Mode', 'Package', 'State', 'Tests'),
                       [(row['step'], row['mode'], row['package'], row['state'], row['tests']) for row in found['packages']])
    lines += ['', '### Timing probes', '']
    if found.get('probes'):
        lines += table(('Probe', 'Step', 'Measures', 'Result', 'Bound', 'Met'),
                       [(row['probe'], row['source'], row['measures'], row['result'], row['bound'], row['met']) for row in found['probes']])
    lines += ['', '### Speed of the access modes', '']
    if found.get('speed'):
        lines += table(('Step', 'Case', 'Mode', 'Against', 'Value', 'Reference', 'Unit', 'Ratio'),
                       [(row['source'], row['case'], row['mode'], row['against'], row['value'], row['reference'], row['unit'], row['ratio'])
                        for row in found['speed']])
    lines += ['', '### Not covered', ''] + ['- ' + item for item in found.get('not_covered') or []]
    lines += ['', '### Missing sources', ''] + (['- ' + item for item in found.get('missing') or []] or ['- none'])
    return lines
