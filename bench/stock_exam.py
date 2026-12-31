import argparse
import copy
import hashlib
import json
import math
import os
import re
import shutil
import signal
import statistics
import subprocess
import sys
import time
import traceback
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE / 'testbed'))
import baseline
import exam_metrics as metrics
import exam_workflow
import harness
import plans
import reference_run
import stock_image
from baseline_run import GUARD_DIR, NOT_QUALIFYING, finish_guard, host_record, start_guard

SCHEMA = 'eski-baseline-stock-v1'
RUNNER = ('run.sh', 'spec.py', 'compare.py', 'exam_scheduler.py', 'exam_metrics.py')
TARGETS = ('eski', 'redis', 'valkey', 'dragonfly')
COMPETITORS = ('redis', 'valkey', 'dragonfly')
ESKI_ROWS = dict(native=('eski',), container=('eski-docker',), both=('eski', 'eski-docker'))
REHEARSAL_WORKLOADS = ('get64-p1', 'zscore16-p1')
PERCENTILES = '50,90,95,99,99.5,99.9,99.95,99.99,100'
SENSORS = (('coretemp', 'Package id 0'), ('k10temp', 'Tctl'), ('zenpower', 'Tdie'), ('k10temp', 'Tdie'))
ADVISORY_PROFILES = ('rehearsal',)
MULTICORE_CONNECTIONS = 32
MULTICORE_SENTENCE = ('Every engine gets the same {count} server CPUs ({server}) and {threads} server threads in total, its main thread '
                      'included: Eski {eski}, Redis and Valkey --io-threads {threads} (their documented setting; in Redis 8 and Valkey 9 the I/O '
                      'threads read, parse and write, and io-threads-do-reads is gone or has no effect), Dragonfly '
                      '--proactor_threads {threads}. Redis, Valkey and Dragonfly run in a fresh container per measurement with that CPU set, a '
                      '{memory} memory and swap cap, {maxmemory} bytes of maxmemory, persistence off and host loopback networking.')
CONTAINER_SENTENCE = (' The eski-docker row runs the qualified native release binary inside an empty image with the libraries it links '
                      '(bench/stock_image.py), as a container with the same CPU set, memory and swap cap, maxmemory, persistence off and host '
                      'networking as the competitors, so it differs from them by the engine alone.')
NATIVE_SENTENCE = (' The eski row runs natively, as the qualified release binary, pinned to the same CPUs with the same maxmemory and '
                   'persistence off and no container memory cap.')
SPEC_VERSION = 'v0.3.46'
SPEC_SHA256 = '763f7dd9d453050c0cebe174437e244eeaf9a185e64de18f70bad20ed07e0ca0'
SPEC_URL = 'https://github.com/redis/redis-benchmarks-specification/archive/refs/tags/v0.3.46.tar.gz'
ENGINE_SENTENCE = ('Redis, Valkey and Dragonfly each run in a fresh container per measurement with the same CPU set, a {memory} memory and swap cap, '
                   '{maxmemory} bytes of maxmemory, persistence off and host loopback networking; Dragonfly runs one proactor thread on its single core. '
                   'A native engine\'s memory is its resident and peak resident size read before it stops, and a container\'s is the kernel memory '
                   'peak of the container and the peak resident size of the server process.')
FIXED_RATE_PHASE = 'fixedrate'
FIXED_RATE_FRACTIONS = (0.5, 0.25)
FIXED_RATE_STEP = 100
FIXED_RATE_REACHED = 0.98
PACED_SOURCE = HERE / 'paced_client.c'
PACED_FLAGS = ('-O2', '-pthread')
PACED_SEED = 1
PACED_LATE_LIMIT_US = 100
PACED_LATE_SHARE = 0.001
PACED_MAX_OUTSTANDING = 4096
FIXED_RATE_SENTENCE = ('After the maximum-rate rows every engine runs each workload again at fixed request rates, the same for every engine at this '
                       'level and workload: {fractions} of the slowest engine\'s median maximum rate measured in this step, each rounded down to a whole '
                       '{step} requests per second per connection. The load comes from bench/paced_client.c, an open-loop client written for this '
                       'phase and built with the host\'s clang {flags}: each of the {connections} connections sends one request, or one batch of the '
                       'workload\'s pipeline depth, every 1/r seconds from a random phase, whether or not earlier replies have arrived, with the '
                       'commands, keys, key range and value sizes of the workload\'s memtier plan. Each request\'s latency is measured in nanoseconds '
                       'from its scheduled send time, so a server stall shows in every request it delays (coordinated omission corrected), and the '
                       'latency from the moment the client put it in its connection\'s send buffer is kept beside it. One run holds the rates in turn, {seconds} timed seconds each, after {warmup} '
                       'seconds of warmup at the first rate; {repetitions} repetitions in rotated engine order through the same gates. A rate is not '
                       'valid when the client fell behind its schedule (more than {late_share:g} of sends over {late_us} microseconds late), reached '
                       '{outstanding} outstanding requests on a connection, got an error reply or an unanswered request, began while requests of the '
                       'rate before it were still unanswered (their replies are not counted in it), or its achieved rate is below '
                       '{reached:g} of the target. When the competitors come from a reference run, Eski runs at the rates of the reference run\'s '
                       'fixed-rate phase, and only when the reference ran on the same CPU model.')


class Refused(Exception):
    pass


def sha(path):
    value = hashlib.sha256()
    with open(path, 'rb') as handle:
        for block in iter(lambda: handle.read(1 << 20), b''):
            value.update(block)
    return value.hexdigest()


def write(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    pending = path.with_name('.' + path.name + '.part')
    pending.write_text(json.dumps(value, indent=1, sort_keys=True, allow_nan=False) + '\n')
    pending.replace(path)


def load(path):
    return json.loads(Path(path).read_text())


def interrupted(signum, frame):
    raise KeyboardInterrupt


def sensor():
    for chip, label in SENSORS:
        if metrics.Reader(None, chip, label).sensor()['available']:
            return chip, label
    return None


def power_source():
    supplies = metrics.power_supplies()
    if supplies is None:
        return None
    if any(device['type'] == 'Mains' for device in supplies.values()):
        return 'mains'
    return 'no-power-supply-devices' if not supplies else None


def roles(args, threads):
    server = sorted(metrics.cpu_set(args.server_cpus))
    client = sorted(metrics.cpu_set(args.client_cpus))
    control = sorted(metrics.cpu_set(args.control_cpus))
    if set(server) & set(client):
        raise Refused('server and client CPUs overlap')
    if set(control) & (set(server) | set(client)):
        raise Refused('the controller CPUs %s overlap the server or client role' % args.control_cpus)
    if not set(control) <= os.sched_getaffinity(0):
        raise Refused('the controller CPUs %s are not all permitted by this process\'s affinity' % args.control_cpus)
    if args.mode == 'multicore':
        found, reason = baseline.multicore_roles(args.server_cpus, args.client_cpus, args.threads, args.spare_cpus or '')
        if found is None:
            raise Refused(reason)
        return dict(server=found['server'], client=found['client'], control=control)
    if len(client) < threads:
        raise Refused('the method needs %d client CPUs and %d are given' % (threads, len(client)))
    return dict(server=[server[0]], client=client[:threads], control=control)


def thread_args(threads):
    workers = str(baseline.eski_keyspace_workers(threads))
    return {'eski': ['--keyspace-threads', workers], 'eski-docker': ['--keyspace-threads', workers],
            'redis': ['--io-threads', str(threads)], 'valkey': ['--io-threads', str(threads)]}


def base_design(client_cpus):
    if len(metrics.cpu_set(client_cpus)) >= 4:
        return HERE / 'testbed/designs/cloud-four-client-cores.json'
    return HERE / 'testbed/design.json'


def effective_design(args, role_cpus, chip, label, source):
    design = load(base_design(args.client_cpus))
    resources = design['resources']
    resources.update(server_cpus=','.join(map(str, role_cpus['server'])), client_cpus=','.join(map(str, role_cpus['client'])),
                     control_cpus=','.join(map(str, role_cpus['control'])), server_memory=args.server_memory, client_memory=args.client_memory,
                     maxmemory=args.maxmemory, dragonfly_threads=1)
    gates = design['gates']
    gates.update(sensor_chip=chip, sensor_label=label, power_source=source, idle_watch_seconds=600)
    chosen = list(getattr(args, 'workloads', None) or [])
    unknown = sorted(set(chosen) - {row['key'] for row in design['workloads']})
    if unknown:
        raise Refused('the design has no workload %s' % ', '.join(unknown))
    if args.profile == 'rehearsal':
        design['dataset'].update(keys=2000, sample_keys=[1, 1000, 2000])
        design['client'].update(warmup_seconds=1, test_seconds=2, timeout_seconds=120)
        design['repetitions'] = 1
        design['workloads'] = [w for w in design['workloads'] if w['key'] in (chosen or REHEARSAL_WORKLOADS)]
        design['calibration']['workloads'] = [design['workloads'][0]['key']]
        gates.update(min_rest=0, stable_seconds=0, max_wait=30, sample_seconds=1, min_free_bytes=1 << 30, idle_watch_seconds=3)
    elif chosen:
        design['workloads'] = [w for w in design['workloads'] if w['key'] in chosen or w['key'] in design['calibration']['workloads']]
    design['benchmark_workloads'] = [w['key'] for w in design['workloads'] if not chosen or w['key'] in chosen]
    design['fixed_rate'] = fixed_rate_settings(args)
    design['methodology']['engines'] = ENGINE_SENTENCE.format(memory=args.server_memory, maxmemory=args.maxmemory)
    if args.mode == 'multicore':
        threads = len(role_cpus['client'])
        design['client'].update(threads=threads, connections_per_thread=-(-MULTICORE_CONNECTIONS // threads))
        resources['dragonfly_threads'] = args.threads
        design['title'] = 'Eski, Redis, Valkey and Dragonfly with %d server threads on %d server CPUs' % (args.threads, len(role_cpus['server']))
        design['methodology']['scope'] = ('%d server CPUs for every engine, %d separate client CPUs for the load generator and the controller CPUs '
                                          'outside both; the CPU roles come from bench/baseline.py multicore_roles.' % (len(role_cpus['server']), threads))
        design['methodology']['engines'] = MULTICORE_SENTENCE.format(count=len(role_cpus['server']), server=resources['server_cpus'], threads=args.threads,
                                                                     eski='--keyspace-threads %d (keyspace workers beside its main thread)'
                                                                          % baseline.eski_keyspace_workers(args.threads),
                                                                     memory=args.server_memory, maxmemory=args.maxmemory)
    if getattr(args, 'repetitions', None):
        design['calibration' if args.mode == 'calibrate' else 'repetitions'] = (dict(design['calibration'], repetitions=args.repetitions)
                                                                              if args.mode == 'calibrate' else args.repetitions)
    design['methodology']['latency'] = (design['methodology']['latency'] + ' Every timed run keeps its raw memtier output with the full histogram '
                                        'and the percentiles ' + PERCENTILES + '.')
    settings = design['fixed_rate']
    if settings:
        design['methodology']['fixed_rate'] = FIXED_RATE_SENTENCE.format(
            fractions=' and '.join('%g' % fraction for fraction in settings['fractions']), step=settings['step_per_connection'],
            flags=' '.join(PACED_FLAGS), connections=connections(design), warmup=settings['warmup_seconds'], seconds=settings['test_seconds'],
            repetitions=settings['repetitions'], late_share=settings['late_share'], late_us=settings['late_limit_us'],
            outstanding=settings['max_outstanding'], reached=settings['reached'])
    return plans.validate(design)


def fixed_rate_settings(args):
    if args.mode not in ('exam', 'multicore'):
        return None
    rehearsal = args.profile == 'rehearsal'
    repetitions = getattr(args, 'fixed_rate_repetitions', None)
    repetitions = (1 if rehearsal else 2) if repetitions is None else repetitions
    if repetitions < 1:
        return None
    seconds = getattr(args, 'fixed_rate_seconds', None)
    return dict(client='paced', fractions=list(FIXED_RATE_FRACTIONS), step_per_connection=FIXED_RATE_STEP, reached=FIXED_RATE_REACHED,
                repetitions=repetitions, test_seconds=seconds or (2 if rehearsal else 20), warmup_seconds=1 if rehearsal else 5,
                workloads=getattr(args, 'fixed_rate_workloads', None), late_limit_us=PACED_LATE_LIMIT_US, late_share=PACED_LATE_SHARE,
                max_outstanding=PACED_MAX_OUTSTANDING)


def fixed_keys(design):
    keys = design['benchmark_workloads']
    limit = (design.get('fixed_rate') or {}).get('workloads')
    return keys[:limit] if limit else keys


def connections(design):
    return design['client']['threads'] * design['client']['connections_per_thread']


def fixed_key(key):
    return key + '-fixed'


def fixed_points(settings, slowest, count):
    points = []
    for fraction in settings['fractions']:
        share = fraction * slowest / count
        per_connection = int(share // settings['step_per_connection'] * settings['step_per_connection']) or int(share)
        if per_connection >= 1:
            points.append(dict(fraction=fraction, per_connection=per_connection, requests_per_s=per_connection * count))
    return points


def fixed_rates(cells, keys, count, settings):
    rates = {}
    for key in keys:
        found = {cell['target']: cell['ops_per_sec_median'] for cell in cells if cell.get('workload') == key
                 and isinstance(cell.get('ops_per_sec_median'), (int, float)) and not isinstance(cell.get('ops_per_sec_median'), bool)
                 and math.isfinite(cell['ops_per_sec_median']) and cell['ops_per_sec_median'] > 0}
        if not found:
            rates[key] = dict(requests_per_s=None, reason='no engine had a valid maximum-rate measurement of this workload')
            continue
        slowest = min(sorted(found), key=lambda target: found[target])
        points = fixed_points(settings, found[slowest], count)
        if not points:
            rates[key] = dict(requests_per_s=None, reason='the share of the slowest engine\'s rate is below one request per second per connection')
            continue
        rates[key] = dict(requests_per_s=points[0]['requests_per_s'], per_connection=points[0]['per_connection'], points=points, connections=count,
                          slowest=slowest, slowest_ops_per_sec=found[slowest], maximum_rates=found)
    return rates


def reference_fixed_rates(reference_result, keys, count):
    recorded = (((reference_result or {}).get('fixed_rate') or {}).get('rates') or {})
    rates, missing = {}, []
    for key in keys:
        rate = recorded.get(key) if isinstance(recorded.get(key), dict) else {}
        points = rate.get('points') if isinstance(rate.get('points'), list) else []
        if not points or not all(isinstance(point, dict) and type(point.get('per_connection')) is int and point['per_connection'] > 0
                                 and point.get('requests_per_s') == point['per_connection'] * count for point in points):
            missing.append(key)
            continue
        rates[key] = dict(rate, connections=count)
    return rates, missing


def build_paced(base):
    clang = shutil.which('clang')
    if clang is None:
        raise Refused('the fixed-rate phase needs clang on PATH to build bench/paced_client.c')
    source = base / 'bench/paced_client.c'
    shutil.copy2(PACED_SOURCE, source)
    target = base / 'bin/paced'
    done = subprocess.run([clang, *PACED_FLAGS, '-o', str(target), str(source)], capture_output=True, text=True, timeout=300)
    if done.returncode or not target.is_file():
        raise Refused('building bench/paced_client.c failed: %s' % (done.stderr or done.stdout).strip()[-500:])
    version = subprocess.run([clang, '--version'], capture_output=True, text=True, timeout=30).stdout.splitlines()
    return dict(source='bench/paced_client.c', source_sha256=sha(source), binary=str(target), binary_sha256=sha(target),
                compiler=version[0] if version else None, flags=list(PACED_FLAGS))


def paced_client_differs(theirs):
    theirs = theirs if isinstance(theirs, dict) else {}
    if theirs.get('source_sha256') != sha(PACED_SOURCE):
        return ('the reference timed its fixed rates with the paced client of source sha256 %s and this tree holds %s, so the competitors\' '
                'rows would come from another instrument' % (theirs.get('source_sha256') or 'that it does not name', sha(PACED_SOURCE)))
    if list(theirs.get('flags') or []) != list(PACED_FLAGS):
        return ('the reference built its paced client with the flags %s and this step builds it with %s'
                % (' '.join(theirs.get('flags') or []) or 'that it does not name', ' '.join(PACED_FLAGS)))
    return None


def fixed_rate_plan(design, rates, server_args=None, client=None):
    settings = design['fixed_rate']
    timed = copy.deepcopy(design)
    timed['client'].update(warmup_seconds=settings['warmup_seconds'])
    label = 'paced_client.c sha256 %s' % (client or {}).get('source_sha256', '')
    binary = (client or {}).get('binary', '')
    items = []
    for workload in timed['workloads']:
        points = (rates.get(workload['key']) or {}).get('points') or []
        if workload['key'] not in fixed_keys(timed) or not points:
            continue
        item = plans.plan_item(timed, workload)
        item.update(key=fixed_key(workload['key']), name='%s, at %s requests/s' % (workload['name'], ' and '.join('%d' % point['requests_per_s'] for point in points)))
        item['display'] = item['name']
        timeout = settings['warmup_seconds'] + len(points) * (settings['test_seconds'] + 3) + 60
        extra = ['--max-outstanding', str(settings['max_outstanding']), '--late-limit-us', str(settings['late_limit_us']),
                 '--late-share', str(settings['late_share']), '--limit', str(timeout), '--label', label]

        def paced(seconds, chosen):
            return dict(tool='paced', image='', cpus=timed['resources']['client_cpus'], requested_cpus=timed['client']['threads'], timeout=timeout,
                        declared_test_time=seconds, test_time=seconds,
                        argv=[binary] + plans.paced_argv(timed, workload, seconds, [point['per_connection'] for point in chosen], PACED_SEED) + extra)
        item['warmup'] = paced(settings['warmup_seconds'], points[:1])
        item['clients'] = [paced(settings['test_seconds'], points)]
        item['info'].update(fixed_rate_points=points, fixed_rate_requests_per_s=points[0]['requests_per_s'], test_time_s=settings['test_seconds'] * len(points),
                            declared_test_time_s=settings['test_seconds'] * len(points), paced_client=label)
        if server_args:
            item['server_args'] = server_args
        items.append(item)
    return dict(schema=plans.PLAN_SCHEMA, items=items)


def number_or_none(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) else None


def fixed_rate_summary(summary, rates, settings):
    by_item = {fixed_key(key): key for key in rates}
    cells = {}
    for row in summary.get('measurements') or []:
        key = by_item.get(row['workload'])
        points = (rates.get(key) or {}).get('points') or []
        phases = row.get('paced') if isinstance(row.get('paced'), list) else []
        row.update(fixed_rate_workload=key, points=[])
        for index, point in enumerate(points):
            phase = phases[index] if index < len(phases) and isinstance(phases[index], dict) else {}
            achieved = number_or_none(phase.get('ops_per_sec'))
            reasons = [] if row['state'] == 'successful' else (list(row.get('reasons') or []) or [row['state']])
            if row['state'] == 'successful':
                if not phase:
                    reasons.append('no_paced_result')
                reasons += [str(reason) for reason in phase.get('invalid_reasons') or []]
                if phase and not (achieved is not None and achieved >= settings['reached'] * point['requests_per_s']):
                    reasons.append('short_of_its_rate')
            sched, send = phase.get('from_schedule_ms') or {}, phase.get('from_send_ms') or {}
            entry = dict(requests_per_s=point['requests_per_s'], fraction=point.get('fraction'), achieved_requests_per_s=achieved,
                         achieved_fraction=achieved / point['requests_per_s'] if achieved is not None else None, valid=not reasons, reasons=reasons,
                         p50_ms=number_or_none(sched.get('p50.00')), p90_ms=number_or_none(sched.get('p90.00')), p99_ms=number_or_none(sched.get('p99.00')),
                         p999_ms=number_or_none(sched.get('p99.90')), max_ms=number_or_none(sched.get('p100.00')),
                         send_p50_ms=number_or_none(send.get('p50.00')), send_p99_ms=number_or_none(send.get('p99.00')),
                         send_p999_ms=number_or_none(send.get('p99.90')), client_cpu_cores=number_or_none(phase.get('client_cpu_cores')),
                         lateness_p99_us=number_or_none((phase.get('lateness_us') or {}).get('p99')), per_second_completed=phase.get('per_second_completed'),
                         server_cpu_cores=number_or_none(phase.get('server_cpu_cores')), server_cpu_samples=phase.get('server_cpu_samples'))
            entry['server_cpu_us_per_request'] = (1e6 * entry['server_cpu_cores'] / achieved if entry['server_cpu_cores'] is not None and achieved
                                                  else None)
            row['points'].append(entry)
            cell = cells.setdefault((key, row['target'], point['requests_per_s']), dict(workload=key, target=row['target'], requests_per_s=point['requests_per_s'],
                                                                                         fraction=point.get('fraction'), planned_repetitions=0, rows=[], reasons=set()))
            cell['planned_repetitions'] += 1
            if entry['valid']:
                cell['rows'].append(entry)
            else:
                cell['reasons'].update(reasons)
    found = []
    for _, cell in sorted(cells.items(), key=lambda pair: (str(pair[0][0]), pair[0][1], -pair[0][2])):
        rows, reasons = cell.pop('rows'), cell.pop('reasons')
        for field in ('p50_ms', 'p90_ms', 'p99_ms', 'p999_ms', 'send_p50_ms', 'send_p99_ms', 'send_p999_ms', 'achieved_requests_per_s',
                      'client_cpu_cores', 'lateness_p99_us', 'server_cpu_cores', 'server_cpu_us_per_request'):
            values = [row[field] for row in rows if row.get(field) is not None]
            cell[field + '_median'] = statistics.median(values) if values else None
        maxima = [row['max_ms'] for row in rows if row.get('max_ms') is not None]
        cell.update(max_ms_max=max(maxima) if maxima else None, p99_ms_values=[row['p99_ms'] for row in rows if row.get('p99_ms') is not None],
                    valid_repetitions=len(rows), client_limited=0, reasons=sorted(reasons))
        found.append(cell)
    return found


def full_histogram(plan):
    for item in plan['items']:
        for client in item['clients']:
            client['argv'] = [part for part in client['argv'] if part != '--hide-histogram' and not part.startswith('--print-percentiles')]
            client['argv'].append('--print-percentiles=' + PERCENTILES)
    return plan


def workspace(root, binary):
    base = root / 'workspace'
    (base / 'bench').mkdir(parents=True)
    (base / 'bin').mkdir()
    for name in RUNNER:
        shutil.copy2(HERE / name, base / 'bench' / name)
    shutil.copy2(binary, base / 'bin/eski')
    (base / 'bin/eski').chmod(0o755)
    return base


def profile_for(base, args, ports, digest, dragonfly_threads=1):
    files = {str(path.relative_to(base)): sha(path) for path in sorted(base.rglob('*')) if path.is_file()}
    images = dict(args.image)
    profile = dict(schema='eski-exam-profile-v1', source_revision='eski-binary-sha256:' + digest, source_sha256=digest, harness='bench/run.sh',
                   dragonfly_threads=dragonfly_threads, images=dict(redis=images['redis'], valkey=images['valkey'], dragonfly=images['dragonfly'],
                                                     memtier=images['memtier'], cli=images['redis'],
                                                     **({'eski-docker': args.eski_docker_image} if getattr(args, 'eski_docker_image', None) else {})),
                   files=files, native=dict(path='bin/eski', files={}), ports=ports)
    write(base / 'profile.json', profile)
    return profile


def scheduler_argv(base, root, phase, design, targets, advisory):
    resources, gates = design['resources'], design['gates']
    repetitions = dict(benchmark=design['repetitions'], calibration=design['calibration']['repetitions'],
                       **{FIXED_RATE_PHASE: (design.get('fixed_rate') or {}).get('repetitions')})[phase]
    pool = ','.join(resources[role + '_cpus'] for role in ('server', 'client', 'control'))
    argv = ['taskset', '--cpu-list', pool, sys.executable, '-B', str(base / 'bench/exam_scheduler.py'), 'run',
            '--plan', str(base / 'plans' / phase / 'plan.json'), '--profile', str(base / 'profile.json'),
            '--output', str(root / phase / 'results'), '--host-lock', str(root / 'control/child-host.lock'), '--targets', ','.join(targets),
            '--repetitions', str(repetitions), '--power-source', gates['power_source']]
    for name in ('server_cpus', 'client_cpus', 'control_cpus', 'server_memory', 'client_memory', 'maxmemory', 'resource_policy'):
        argv += ['--' + name.replace('_', '-'), str(resources[name])]
    for name in plans.GATES:
        argv += ['--' + name.replace('_', '-'), str(gates[name])]
    if advisory:
        argv.append('--advisory-gates')
    return argv


def run_scheduler(argv, root, phase, log):
    entry = Path(os.environ[GUARD_DIR]) / ('exam-' + phase)
    entry.write_text(str(root / phase / 'results') + '\n')
    with open(log, 'ab') as output:
        process = subprocess.Popen(argv, stdout=output, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, cwd=str(root))
        try:
            code = process.wait()
        except KeyboardInterrupt:
            try:
                process.wait(timeout=90)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            raise
    checkpoint = root / phase / 'results/checkpoint.json'
    state = load(checkpoint) if checkpoint.exists() else None
    if state is not None and not any(row['state'] == 'running' for row in state['cases']):
        entry.unlink()
    return code, state


def owner_memory(directory):
    peaks = []
    path = Path(directory) / 'owners.jsonl'
    if not path.exists():
        return peaks
    for line in path.read_text().splitlines():
        try:
            owner = json.loads(line)
        except ValueError:
            continue
        if owner.get('event') == 'before-stop' and owner.get('role') == 'server':
            status = owner.get('status') or {}
            members = [row for row in owner.get('cgroup_processes') or [] if isinstance(row, dict) and isinstance(row.get('VmHWM'), int)]
            server = max(members, key=lambda row: row['VmHWM']) if owner.get('container') and members else None
            peaks.append(dict(container=owner.get('container'), pid=owner.get('pid'), peak_rss_bytes=(server or status).get('VmHWM'),
                              rss_bytes=(server or status).get('VmRSS'), cgroup_peak_bytes=(owner.get('cgroup') or {}).get('memory.peak'),
                              attribution=owner.get('cgroup_attribution'),
                              peak_rss_source=('the process of the container cgroup with the highest peak, pid %s (%s)' % (server.get('pid'), server.get('comm'))
                                               if server else 'the container\'s main process' if owner.get('container') else 'the server process')))
    return peaks


def engine_memory(directory):
    found = {}
    for path in sorted(Path(directory).glob('run/*/*.info_memory.txt')):
        for line in path.read_text(errors='replace').splitlines():
            name, _, value = line.partition(':')
            if name in ('used_memory', 'used_memory_rss', 'used_memory_peak', 'used_memory_dataset'):
                found[name] = value.strip()
    return found


def server_usage(sample):
    found, contained = {}, False
    for row in sample.get('owned_cgroups') or []:
        if not isinstance(row, dict) or row.get('role') != 'server' or not row.get('container'):
            continue
        contained = True
        group = row.get('cgroup')
        if row.get('status') == 'running' and isinstance(group, dict) and group.get('path'):
            match = re.search(r'usage_usec (\d+)', group.get('cpu.stat') or '')
            stamp = number_or_none(group.get('cpu.stat_monotonic'))
            if match:
                found[group['path']] = (int(match[1]), sample['monotonic'] if stamp is None else stamp)
    rows = [row for row in sample.get('owned_processes') or [] if isinstance(row, dict) and row.get('role') == 'server']
    values = [number_or_none(row.get('cpu_cores')) for row in rows]
    return found, sum(values) if values and None not in values else None, contained


def server_cpu(directory, phases):
    path = Path(directory) / 'metrics.jsonl'
    if not path.is_file():
        return
    samples = []
    for line in path.read_text(errors='replace').splitlines():
        try:
            sample = json.loads(line)
        except ValueError:
            continue
        if number_or_none(sample.get('monotonic')) is not None:
            samples.append((sample['monotonic'], *server_usage(sample)))
    contained = any(sample[3] for sample in samples)
    intervals = []
    for (before, earlier, _, _), (at, later, process, _) in zip(samples, samples[1:]):
        if not contained:
            intervals.append((before, at, process))
            continue
        common = [group for group in later if group in earlier and later[group][0] >= earlier[group][0] and later[group][1] > earlier[group][1]]
        if common:
            cores = sum((later[group][0] - earlier[group][0]) / 1e6 / (later[group][1] - earlier[group][1]) for group in common)
            intervals.append((min(earlier[group][1] for group in common), max(later[group][1] for group in common), cores))
    for phase in phases:
        if not isinstance(phase, dict):
            continue
        start, end = number_or_none(phase.get('start_monotonic_ns')), number_or_none(phase.get('end_monotonic_ns'))
        if start is None or end is None:
            continue
        inside = [cores for before, at, cores in intervals if before >= start / 1e9 and at <= end / 1e9 and cores is not None]
        phase.update(server_cpu_cores=statistics.mean(inside) if inside else None, server_cpu_samples=len(inside))


def phase_summary(root, phase, state):
    if state is None:
        return dict(state='not started')
    measurements = []
    cells = {}
    for row in state['cases']:
        attempt = row['attempts'][-1] if row['attempts'] else {}
        details = attempt.get('details') or {}
        record = details.get('record') or {}
        directory = root / phase / 'results' / attempt['directory'] if attempt.get('directory') else None
        entry = dict(id=row['id'], workload=row['key'], target=row['target'], repetition=row['repetition'], state=row['state'],
                     reasons=details.get('reasons') or [], annotations=details.get('annotations') or [],
                     ops_per_sec=record.get('ops_per_sec'), p50_ms=record.get('p50_ms'), p99_ms=record.get('p99_ms'), p999_ms=record.get('p999_ms'),
                     max_ms=record.get('max_ms'), directory=str(directory.relative_to(root)) if directory else None,
                     memory=owner_memory(directory) if directory else [], engine_memory=engine_memory(directory) if directory else {},
                     client_utilization_pct=details.get('client_utilization_pct'))
        if isinstance(record.get('paced'), dict):
            entry['paced'] = record['paced'].get('phases')
            if directory and isinstance(entry['paced'], list):
                server_cpu(directory, entry['paced'])
        measurements.append(entry)
        cell = cells.setdefault('%s/%s' % (row['key'], row['target']), dict(workload=row['key'], target=row['target'], valid=[], states=[]))
        cell['states'].append(row['state'])
        if row['state'] == 'successful' and isinstance(entry['ops_per_sec'], (int, float)):
            cell['valid'].append(entry['ops_per_sec'])
    for cell in cells.values():
        values = cell.pop('valid')
        cell.update(valid_repetitions=len(values), planned_repetitions=len(cell['states']),
                    ops_per_sec_median=statistics.median(values) if values else None,
                    ops_per_sec_min=min(values) if values else None, ops_per_sec_max=max(values) if values else None)
    counts = {}
    for row in state['cases']:
        counts[row['state']] = counts.get(row['state'], 0) + 1
    return dict(state=state.get('state'), counts=counts, planned=len(state['cases']), measurements=measurements, cells=sorted(cells.values(), key=lambda c: (c['workload'], c['target'])))


def idle(root, design, profile):
    resources, gates = design['resources'], design['gates']
    reader = metrics.Reader(None, gates['sensor_chip'], gates['sensor_label'])
    cpus = metrics.cpu_set(resources['server_cpus']) | metrics.cpu_set(resources['client_cpus'])
    samples = root / 'control/idle-watch.jsonl'
    result = exam_workflow.idle_watch(reader, gates['idle_watch_seconds'], gates['sample_seconds'], cpus, record=lambda row: metrics.append_json(samples, row))
    roles_map = {role: metrics.cpu_set(resources[role + '_cpus']) for role in ('server', 'client', 'control')}
    result['reason'] = None if result['passed'] else exam_workflow.idle_watch_reason(result, roles_map) if result['offenders'] else 'interrupted'
    write(root / 'control/idle-watch.json', result)
    return result


def prepare(args, root):
    chip_label = sensor()
    source = power_source()
    advisory = args.profile in ADVISORY_PROFILES
    if chip_label is None and not advisory:
        raise Refused('no package temperature sensor resolves uniquely (coretemp Package id 0, k10temp Tctl or zenpower Tdie); the gates need one')
    if source is None and not advisory:
        raise Refused('the machine lists power supply devices but no Mains device, so neither power gate applies')
    chip, label = chip_label or SENSORS[0]
    threads = load(base_design(args.client_cpus))['client']['threads']
    role_cpus = roles(args, threads)
    if not args.inspect_only:
        os.sched_setaffinity(0, set(role_cpus['control']))
    design = effective_design(args, role_cpus, chip, label, source or 'mains')
    write(root / 'design.json', design)
    first = int(args.ports.split('-')[0])
    ports = dict(redis=first, valkey=first + 1, dragonfly=first + 2, eski=first + 3)
    if getattr(args, 'eski_docker_image', None):
        ports['eski-docker'] = first + 4
    base = workspace(root, args.eski)
    digest = sha(base / 'bin/eski')
    return dict(design=design, roles=role_cpus, ports=ports, base=base, digest=digest, advisory=advisory, sensor=[chip, label],
                sensor_found=chip_label is not None, power_source=source)


def write_plans(base, design, corrupt=False, server_args=None):
    for phase in plans.PHASES:
        plan = full_histogram(plans.plan(design, phase))
        if phase == 'benchmark' and design.get('benchmark_workloads') is not None:
            plan['items'] = [item for item in plan['items'] if item['key'] in design['benchmark_workloads']]
        if corrupt:
            plan['items'][0]['check']['replies'][0]['equals'] += 1
        if server_args:
            for item in plan['items']:
                item['server_args'] = server_args
        write(base / 'plans' / phase / 'plan.json', plan)


def inspect(base, root, design, targets):
    found = {}
    for phase in plans.PHASES + (FIXED_RATE_PHASE,):
        if not (base / 'plans' / phase / 'plan.json').exists():
            continue
        argv = scheduler_argv(base, root, phase, design, targets, True)
        argv[argv.index('run')] = 'inspect'
        done = subprocess.run(argv, capture_output=True, text=True, cwd=str(root))
        try:
            reply = json.loads(done.stdout)
        except ValueError:
            reply = dict(output=done.stdout[-2000:])
        found[phase] = dict(exit=done.returncode, argv=argv, planned_cases=reply.get('planned_cases'), error=reply.get('error'),
                            config=(reply.get('identity') or {}).get('config'), stderr=done.stderr[-2000:])
    return found


def eski_docker(args, result):
    args.eski_docker_image = None
    wanted = list(ESKI_ROWS[args.eski_rows])
    if 'eski-docker' not in wanted and not args.eski_image_result:
        return wanted
    found, reason = stock_image.usable(args.eski_image_result) if args.eski_image_result else (None, 'no --eski-image-result was given')
    if found is not None and found.get('native_sha256') != sha(args.eski):
        reason = 'the image holds the binary %s and this step was given %s' % (found.get('native_sha256'), sha(args.eski))
        found = None
    if found is None and wanted == ['eski-docker'] and os.environ.get(harness.SERVER_IMAGES):
        raise Refused('every measured server runs in a container and the image of Eski is unusable: %s' % reason)
    if found is None:
        result['eski_docker'] = dict(left_out=reason)
        if wanted == ['eski-docker']:
            result['eski_docker']['native_instead'] = ('the container row was asked for alone and its image is unusable, so native Eski runs instead '
                                                       'and its rows compare a native engine with containerised competitors')
            return ['eski']
        return [target for target in wanted if target != 'eski-docker']
    args.eski_docker_image = found['image_id']
    result['eski_docker'] = dict(image_id=found['image_id'], image_binary_sha256=found.get('image_binary_sha256'), native_sha256=found.get('native_sha256'),
                                 same_binary=found.get('same_binary'), differs=found.get('differs'), result=str(args.eski_image_result))
    return wanted if 'eski-docker' in wanted else wanted + ['eski-docker']


def reference_step(args, result, design=None, cases=None, check=None):
    if not args.reference_run:
        return False
    try:
        source = reference_run.opened(args.reference_run)
        holding = reference_run.step_holding(source, args.reference_step, baseline.METHOD_VERSIONS.get(args.reference_step, 1))
        reason = holding['reason']
        if reason is None and check is not None:
            reason = check(source)
        elif reason is None and design is not None:
            missing = sorted(set(cases or []) - set(holding.get('cases') or []))
            reason = ('the reference lacks the cases %s' % ', '.join(missing)) if missing else reference_run.stock_cover(
                source.json(args.reference_step + '/result.json'), design, cases or [])
            if reason is None and design.get('fixed_rate'):
                wanted = [key for key in fixed_keys(design) if key in (cases or [])]
                lacking = reference_fixed_rates(source.json(args.reference_step + '/result.json'), wanted, connections(design))[1]
                reason = ('the reference holds no fixed rate of %s' % ', '.join(lacking)) if lacking else None
            if reason is None and design.get('fixed_rate'):
                theirs = reference_run.run_cpu_model(source)
                mine = reference_run.cpu_model_text((result.get('host_start') or {}).get('cpu_model'))
                if theirs is None or theirs != mine:
                    reason = ('the reference measured its fixed rates on the CPU %s and this host is %s, so the same absolute rate would be another '
                              'relative load' % (theirs or 'it does not name', mine or 'unknown'))
            if reason is None and design.get('fixed_rate'):
                reason = paced_client_differs(source.json(args.reference_step + '/result.json').get('paced_client'))
    except Exception as error:
        source, reason = None, 'the reference cannot be read: %s: %s' % (type(error).__name__, error)
    if reason:
        result['reference_not_used'] = dict(run=str(args.reference_run), step=args.reference_step, reason=reason,
                                            note='the competitors were measured in this step instead')
        return False
    held = sorted(cases or holding.get('cases') or [])
    result['competitors_from_reference'] = dict(run=source.name, path=str(args.reference_run), step=args.reference_step,
                                                cpu_model=reference_run.run_cpu_model(source), cases=held, reference_state=holding.get('state'),
                                                not_valid_in_reference=[cell for cell in holding.get('not_valid') or [] if cell['case'] in held])
    if result['competitors_from_reference']['not_valid_in_reference']:
        result['competitors_from_reference']['note'] = ('these competitor cells had no valid measurement in the reference and are not measured '
                                                        'again here; the where-to-improve rows of their cases name them')
    return True


def reference_spec_cases(args):
    if not args.reference_run:
        return None
    try:
        source = reference_run.opened(args.reference_run)
        holding = reference_run.step_holding(source, args.reference_step, baseline.METHOD_VERSIONS.get(args.reference_step, 1))
        chosen = ((source.json(args.reference_step + '/result.json') or {}).get('spec') or {}).get('chosen')
    except Exception:
        return None
    if not holding.get('usable') or not isinstance(chosen, list):
        return None
    return [row for row in chosen if isinstance(row, dict) and isinstance(row.get('key'), str)]


def spec_from_reference(plan, held, pool):
    items = {item['key']: item for item in plan['items']}
    chosen, left = [], []
    for row in held:
        item = items.get(row['key'])
        if item is None:
            left.append(dict(key=row['key'], reason='this run\'s specification plan has no such case'))
        elif item['info'].get('test_time_s') != row.get('test_time_s'):
            left.append(dict(key=row['key'], reason='this run plans a test time of %s s and the reference measured %s s' % (
                item['info'].get('test_time_s'), row.get('test_time_s'))))
        elif pool is not None and not fits(item, pool):
            left.append(dict(key=row['key'], reason='its clients do not fit this run\'s client CPUs'))
        else:
            chosen.append(item)
    groups = sorted({group for item in chosen for group in item['info'].get('tested_groups') or ['ungrouped']})
    return dict(plan, items=chosen), groups, left


def exam(args, root, result):
    own = eski_docker(args, result)
    setup = prepare(args, root)
    design, base = setup['design'], setup['base']
    result.update(design=design, roles=setup['roles'], ports=setup['ports'], eski_sha256=setup['digest'], advisory_gates=setup['advisory'],
                  sensor=setup['sensor'], sensor_found=setup['sensor_found'], power_source=setup['power_source'])
    multicore = args.mode == 'multicore'
    if multicore:
        result['threads'] = dict(level=args.threads, server_args=thread_args(args.threads), dragonfly_threads=args.threads,
                                 eski_compute_threads='not set: no stock workload sends LCS or vector set searches')
    write_plans(base, design, args.corrupt_check, thread_args(args.threads) if multicore else None)
    if design.get('fixed_rate'):
        try:
            result['paced_client'] = build_paced(base)
        except (OSError, subprocess.SubprocessError, Refused) as error:
            result['paced_client'] = dict(error=str(error))
    profile_for(base, args, setup['ports'], setup['digest'], args.threads if multicore else 1)
    if args.targets:
        targets = args.targets.split(',')
    else:
        reused = args.mode != 'calibrate' and reference_step(args, result, design, design['benchmark_workloads'])
        targets = own + ([] if reused else list(COMPETITORS))
    design['methodology']['engines'] += (CONTAINER_SENTENCE if 'eski-docker' in targets else '') + (NATIVE_SENTENCE if 'eski' in targets else '')
    if result.get('competitors_from_reference'):
        design['methodology']['engines'] += (' The competitors were not measured here: their numbers come from the step %s of the reference run %s, '
                                             'measured by the same method on the same machine type.' % (args.reference_step, result['competitors_from_reference']['run']))
    write(root / 'design.json', design)
    result['targets'] = targets
    if getattr(args, 'workloads', None):
        result['selected_workloads'] = design['benchmark_workloads']
    if args.inspect_only:
        if design.get('fixed_rate') and (result.get('paced_client') or {}).get('binary'):
            provisional = {key: dict(points=[dict(fraction=fraction, per_connection=FIXED_RATE_STEP, requests_per_s=FIXED_RATE_STEP * connections(design))
                                             for fraction in design['fixed_rate']['fractions']]) for key in fixed_keys(design)}
            write(base / 'plans' / FIXED_RATE_PHASE / 'plan.json', fixed_rate_plan(design, provisional, thread_args(args.threads) if multicore else None,
                                                                                result['paced_client']))
        result['inspect'] = inspect(base, root, design, targets)
        return 0 if all(row['exit'] == 0 for row in result['inspect'].values()) else 1
    result['idle_watch'] = idle(root, design, args.profile)
    if not result['idle_watch']['passed'] and not setup['advisory']:
        raise Refused('idle watch held the run: %s' % result['idle_watch']['reason'])
    phases = {}
    result['phases'] = phases
    for phase in (('calibration',) if args.mode == 'calibrate' else plans.PHASES):
        argv = scheduler_argv(base, root, phase, design, targets, setup['advisory'])
        code, state = run_scheduler(argv, root, phase, root / ('%s.log' % phase))
        phases[phase] = dict(phase_summary(root, phase, state), scheduler_exit=code, argv=argv)
        if phase == 'calibration':
            valid = state is not None and all(row['state'] == 'successful' for row in state['cases'])
            phases[phase]['all_valid'] = valid
            broken = sorted({row['target'] for row in (state or {}).get('cases', []) if row['state'] != 'successful'})
            if not valid and broken == ['eski-docker'] and args.mode == 'exam' and 'eski' in targets:
                targets.remove('eski-docker')
                result['targets'] = targets
                result['eski_docker']['left_out'] = 'its calibration case did not pass, so the benchmark phase ran without it'
                phases[phase]['all_valid_without_eski_docker'] = True
                continue
            if not valid and not setup['advisory']:
                raise Refused('calibration did not pass for every engine; the benchmark phase was not started')
    if args.mode == 'calibrate':
        calibration = phases['calibration']
        return 0 if calibration['all_valid'] or (setup['advisory'] and calibration.get('state') in ('finished', 'finished-with-nonsuccess')
                                                 and not calibration['counts'].get('failed')) else 1
    code = measured_verdict(result, setup['advisory'])
    if design.get('fixed_rate') and phases['benchmark'].get('state') in ('finished', 'finished-with-nonsuccess'):
        try:
            fixed_rate_phase(args, root, result, design, base, targets, setup)
        except Exception as error:
            result.setdefault('fixed_rate', {})['state'] = 'failed: %s: %s' % (type(error).__name__, error)
    return code


def fixed_rate_phase(args, root, result, design, base, targets, setup):
    settings, count, keys = design['fixed_rate'], connections(design), fixed_keys(design)
    record = dict(settings=settings, connections=count, workloads=keys, client=result.get('paced_client'))
    result['fixed_rate'] = record
    if not (result.get('paced_client') or {}).get('binary'):
        record['state'] = 'not run: the paced client did not build: %s' % (result.get('paced_client') or {}).get('error')
        return
    borrowed = result.get('competitors_from_reference')
    if borrowed:
        rates, missing = reference_fixed_rates(reference_run.opened(args.reference_run).json(args.reference_step + '/result.json'), keys, count)
        record.update(source='the fixed-rate phase of the reference run %s' % borrowed['run'], missing_in_reference=missing)
    else:
        rates = fixed_rates(result['phases']['benchmark'].get('cells') or [], keys, count, settings)
        record['source'] = 'the maximum-rate rows of this step'
    record['rates'] = rates
    plan = fixed_rate_plan(design, rates, thread_args(args.threads) if args.mode == 'multicore' else None, result['paced_client'])
    if not plan['items']:
        record['state'] = 'not run: no workload has a fixed rate'
        return
    write(base / 'plans' / FIXED_RATE_PHASE / 'plan.json', plan)
    argv = scheduler_argv(base, root, FIXED_RATE_PHASE, design, targets, setup['advisory'])
    code, state = run_scheduler(argv, root, FIXED_RATE_PHASE, root / ('%s.log' % FIXED_RATE_PHASE))
    summary = dict(phase_summary(root, FIXED_RATE_PHASE, state), scheduler_exit=code, argv=argv)
    result['phases'][FIXED_RATE_PHASE] = summary
    record['cells'] = fixed_rate_summary(summary, rates, settings)
    record['state'] = summary.get('state')


def verdict(phases, advisory):
    benchmark = phases['benchmark']
    if not advisory:
        return 0 if benchmark.get('state') == 'finished' else 1
    broken = sum(count for phase in phases.values() for state, count in (phase.get('counts') or {}).items() if state in ('failed', 'skipped'))
    finished = benchmark.get('state') in ('finished', 'finished-with-nonsuccess')
    return 0 if finished and benchmark.get('planned') and not broken else 1


def fits(item, pool):
    needs = [max(1, math.ceil(float(client['requested_cpus']))) if client.get('requested_cpus') else 1 for client in item['clients']]
    return all(need <= pool for need in needs) and (len(needs) == 1 or sum(needs) <= pool)


def spec_select(plan, per_group, rehearsal, max_groups=0, pool=None):
    groups = {}
    for item in plan['items']:
        if pool is not None and not fits(item, pool):
            continue
        for group in item['info'].get('tested_groups') or ['ungrouped']:
            groups.setdefault(group, []).append(item)

    def preload_size(item):
        argv = (item.get('preload') or {}).get('argv') or []
        for index, part in enumerate(argv):
            if part.startswith('--key-maximum='):
                value = part.split('=', 1)[1]
                return int(value) if value.isdigit() else 1 << 40
            if part in ('--key-maximum', '-n') and index + 1 < len(argv) and argv[index + 1].isdigit():
                return int(argv[index + 1])
        return 0

    def rank(item):
        priority = item['info'].get('priority')
        priority = priority if isinstance(priority, int) else 1 << 20
        return (preload_size(item), priority, item['key']) if rehearsal else (priority, preload_size(item), item['key'])
    chosen, keys = [], set()
    names = sorted(groups)
    if max_groups:
        names = sorted(names, key=lambda group: (min(preload_size(item) for item in groups[group]), group))[:max_groups]
    for group in sorted(names):
        for item in sorted(groups[group], key=rank)[:per_group]:
            if item['key'] not in keys:
                keys.add(item['key'])
                chosen.append(item)
    return dict(plan, items=chosen), sorted(names)


def stage_spec_archive(archive, cache):
    cache.mkdir(parents=True, exist_ok=True)
    if archive is not None and archive.is_file():
        if sha(archive) != SPEC_SHA256:
            raise Refused('the cached specification archive %s does not match sha256 %s; fetch it again with tools/host_setup.sh user' % (archive, SPEC_SHA256))
        shutil.copyfile(archive, cache / ('redis-benchmarks-specification-%s.tar.gz' % SPEC_VERSION.lstrip('v')))
        return dict(source='cached', path=str(archive), sha256=SPEC_SHA256)
    try:
        done = subprocess.run(['curl', '-sSfIL', '--max-time', '20', '-o', '/dev/null', SPEC_URL], capture_output=True, text=True, timeout=60)
        problem = (done.stderr or done.stdout).strip()[-300:] if done.returncode else None
    except (OSError, subprocess.SubprocessError) as error:
        problem = str(error)
    if problem is not None:
        raise Refused('the benchmark specification archive is neither cached at %s (tools/host_setup.sh user fetches it) nor reachable at %s: %s' % (
            archive if archive is not None else 'a given --spec-archive', SPEC_URL, problem or 'no detail'))
    return dict(source='downloaded by the step', url=SPEC_URL, sha256=SPEC_SHA256)


def exclusions(phases, advisory):
    benchmark = phases.get('benchmark') or {}
    if advisory or benchmark.get('state') != 'finished-with-nonsuccess':
        return None
    rows = benchmark.get('measurements') or []
    excluded = [dict(id=row['id'], workload=row['workload'], target=row['target'], repetition=row['repetition'], state=row['state'],
                     reasons=row['reasons']) for row in rows if row['state'] != 'successful']
    valid = len(rows) - len(excluded)
    if not excluded or not valid:
        return None
    benchmark['excluded'] = excluded
    return dict(excluded=len(excluded), valid=valid, cases=len(rows), list='phases.benchmark.excluded')


def spec(args, root, result):
    own = eski_docker(args, result)
    setup = prepare(args, root)
    design, base = setup['design'], setup['base']
    result.update(design=design, roles=setup['roles'], ports=setup['ports'], eski_sha256=setup['digest'], advisory_gates=setup['advisory'],
                  sensor=setup['sensor'], power_source=setup['power_source'])
    images = dict(args.image)
    cache = root / 'spec-cache'
    result['spec_archive'] = stage_spec_archive(args.spec_archive, cache)
    environment = {key: value for key, value in os.environ.items() if not key.startswith('BENCH_') and key != 'ESKI_BIN'}
    environment.update(ESKI_BIN=str(base / 'bin/eski'), BENCH_SPEC_CACHE=str(cache), BENCH_REDIS_IMAGE=images['redis'],
                       BENCH_MEMTIER_IMAGE=images['memtier'], BENCH_PORT_ESKI=str(setup['ports']['eski']), BENCH_PORT_REDIS=str(setup['ports']['redis']),
                       BENCH_RUN_ID='spec-probe-%d' % os.getpid(), PYTHONDONTWRITEBYTECODE='1')
    (Path(os.environ[GUARD_DIR]) / ('label-spec-probe-%d' % os.getpid())).write_text(environment['BENCH_RUN_ID'] + '\n')
    with open(root / 'spec-list.log', 'wb') as log:
        listed = subprocess.run(['bash', str(base / 'bench/run.sh'), '--spec-list'], cwd=str(base), env=environment, stdout=log, stderr=subprocess.STDOUT)
    if listed.returncode:
        raise Refused('bash bench/run.sh --spec-list failed with %d; see spec-list.log' % listed.returncode)
    tree = cache / ('redis-benchmarks-specification-' + SPEC_VERSION.lstrip('v'))
    planned = root / 'spec-plan-all.json'
    clients = design['resources']['client_cpus']
    command = [sys.executable, '-I', str(base / 'bench/spec.py'), 'plan', '--out', str(planned), '--client-cpus', clients,
               '--memtier-image', images['memtier'], '--default-memtier-image', images['memtier'], '--rb-image', images['redis'],
               '--client-timeout', '1800', '--preload-timeout', '3600', '--tree', str(tree), '--release', SPEC_VERSION, '--sha256', SPEC_SHA256,
               '--url', SPEC_URL, '--select', '', '--quick-cap', str(args.spec_test_seconds), '--probe', str(cache / 'eski_commands.json'),
               '--reference', str(cache / 'reference_commands.json')]
    with open(root / 'spec-plan.log', 'wb') as log:
        built = subprocess.run(command, cwd=str(base), env=environment, stdout=log, stderr=subprocess.STDOUT)
    if built.returncode:
        raise Refused('spec.py plan failed with %d; see spec-plan.log' % built.returncode)
    full_plan = load(planned)
    pool = len(metrics.cpu_set(clients))
    held = reference_spec_cases(args)
    left = None
    if held is not None:
        chosen, groups, left = spec_from_reference(full_plan, held, pool)
    else:
        chosen, groups = spec_select(full_plan, args.spec_cases_per_group, args.profile == 'rehearsal', args.spec_max_groups, pool)
    every = {group for item in full_plan['items'] for group in item['info'].get('tested_groups') or ['ungrouped']}
    fitting = {group for item in full_plan['items'] if fits(item, pool) for group in item['info'].get('tested_groups') or ['ungrouped']}
    result['spec'] = dict(release=SPEC_VERSION, sha256=SPEC_SHA256, groups=groups, applicable=len(full_plan['items']),
                          chosen=[dict(key=item['key'], name=item['name'], groups=item['info'].get('tested_groups'), test_time_s=item['info'].get('test_time_s'),
                                       declared_test_time_s=item['info'].get('declared_test_time_s')) for item in chosen['items']],
                          skipped=((full_plan.get('suites') or {}).get('spec') or {}).get('skipped'),
                          groups_without_a_case_that_fits_the_client_cpus=sorted(every - fitting), client_cpus=pool)
    if left is not None:
        result['spec']['selection'] = 'the chosen cases and test times of the reference step %s' % args.reference_step
        result['spec']['left_out_from_reference'] = left
    if not chosen['items']:
        raise Refused('no applicable specification case')
    spec_design = copy.deepcopy(design)
    spec_design['repetitions'] = args.spec_repetitions
    write(base / 'plans/benchmark/plan.json', dict(schema=plans.PLAN_SCHEMA, items=chosen['items']))
    profile_for(base, args, setup['ports'], setup['digest'])
    if args.inspect_only:
        result['inspect'] = inspect(base, root, spec_design, own + list(COMPETITORS))
        return int(any(row['exit'] for row in result['inspect'].values()))
    result['idle_watch'] = idle(root, design, args.profile)
    if not result['idle_watch']['passed'] and not setup['advisory']:
        raise Refused('idle watch held the run: %s' % result['idle_watch']['reason'])
    chosen_keys = sorted(item['key'] for item in chosen['items'])

    def spec_cover(source):
        theirs = (source.json(args.reference_step + '/result.json') or {}).get('spec') or {}
        mine = {(row['key'], row['test_time_s']) for row in result['spec']['chosen']}
        held = {(row.get('key'), row.get('test_time_s')) for row in theirs.get('chosen') or [] if isinstance(row, dict)}
        if not mine <= held:
            return 'the reference chose other specification cases or test times'
        return reference_run.stock_cover(source.json(args.reference_step + '/result.json'), design, [])
    reused = reference_step(args, result, cases=chosen_keys, check=spec_cover)
    argv = scheduler_argv(base, root, 'benchmark', spec_design, own + ([] if reused else list(COMPETITORS)), setup['advisory'])
    code, state = run_scheduler(argv, root, 'benchmark', root / 'benchmark.log')
    result['phases'] = dict(benchmark=dict(phase_summary(root, 'benchmark', state), scheduler_exit=code, argv=argv))
    return measured_verdict(result, setup['advisory'])


def measured_verdict(result, advisory):
    code = verdict(result['phases'], advisory)
    measured = exclusions(result['phases'], advisory) if code else None
    if measured:
        result['measured'] = measured
    return code


def cooling(chip, label, cool, rest_until, max_wait, advisory):
    deadline = time.monotonic() + max_wait
    reader = metrics.Reader(None, chip, label)
    while True:
        celsius = reader.sensor()['celsius']
        if advisory or (celsius is not None and celsius <= cool and time.monotonic() >= rest_until):
            return 'met' if not advisory else 'advisory (%s C)' % celsius, celsius
        if time.monotonic() >= deadline:
            return 'not met within %d s (package %s C)' % (max_wait, celsius), celsius
        time.sleep(1)


def fill(args, root, result):
    own = eski_docker(args, result)
    setup = prepare(args, root)
    design, base = setup['design'], setup['base']
    result.update(design=design, roles=setup['roles'], ports=setup['ports'], eski_sha256=setup['digest'], advisory_gates=setup['advisory'],
                  sensor=setup['sensor'], power_source=setup['power_source'], fill_keys=args.fill_keys)
    images = dict(args.image)
    resources, settings = design['resources'], design['fill']
    engines = []
    result['engines'] = engines
    rest_until = 0

    def fill_cover(source):
        theirs = source.json(args.reference_step + '/result.json') or {}
        if theirs.get('fill_keys') != args.fill_keys:
            return 'the reference filled %s keys and this step fills %s' % (theirs.get('fill_keys'), args.fill_keys)
        return reference_run.stock_cover(theirs, design, [])
    targets = own + ([] if reference_step(args, result, check=fill_cover) else list(COMPETITORS))
    result['targets'] = targets
    for target in targets:
        directory = root / 'fill' / target
        directory.mkdir(parents=True)
        gate, before = cooling(setup['sensor'][0], setup['sensor'][1], settings['cool_temp_c'], rest_until, settings['max_wait_seconds'], setup['advisory'])
        entry = dict(target=target, gate=gate, package_c_before=before, image_id=args.eski_docker_image if target == 'eski-docker' else images.get(target),
                     started_at=time.time())
        engines.append(entry)
        if not gate.startswith(('met', 'advisory')):
            entry.update(status='skipped', error='cooling gate ' + gate)
            continue
        run_id = 'fill-%d-%s' % (os.getpid(), target)
        environment = {key: value for key, value in os.environ.items() if not key.startswith('BENCH_') and key != 'ESKI_BIN'}
        environment.update(ESKI_BIN=str(base / 'bin/eski'), BENCH_REDIS_IMAGE=images['redis'], BENCH_VALKEY_IMAGE=images['valkey'],
                           BENCH_DRAGONFLY_IMAGE=images['dragonfly'], BENCH_MEMTIER_IMAGE=images['memtier'], BENCH_SERVER_CPUS=resources['server_cpus'],
                           BENCH_CLIENT_CPUS=resources['client_cpus'], BENCH_DRAGONFLY_THREADS='1', BENCH_SERVER_MEMORY=resources['server_memory'],
                           BENCH_CLIENT_MEMORY=resources['client_memory'], BENCH_SERVER_MAXMEMORY=str(resources['maxmemory']),
                           BENCH_OUTPUT_DIR=str(directory / 'run'), BENCH_RUN_ID=run_id, BENCH_OWNER_EVENTS=str(directory / 'owners.jsonl'),
                           BENCH_SPEC_CACHE=str(directory / 'probe-cache'), BENCH_FILL_KEYS=str(args.fill_keys), PYTHONDONTWRITEBYTECODE='1')
        if target == 'eski-docker':
            environment['BENCH_ESKI_IMAGE'] = args.eski_docker_image
        for name, port in setup['ports'].items():
            environment['BENCH_PORT_' + name.upper().replace('-', '_')] = str(port)
        label = Path(os.environ[GUARD_DIR]) / ('label-' + run_id)
        label.write_text(run_id + '\n')
        started = time.monotonic()
        with (directory / 'harness.log').open('wb') as log:
            code = subprocess.run(['bash', str(base / 'bench/run.sh'), '--targets', target, '--scenarios', 'fill10m'], cwd=str(base), env=environment,
                                  stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
        label.unlink()
        rest_until = time.monotonic() + (0 if setup['advisory'] else settings['rest_seconds'])
        records = []
        if (directory / 'run/records.jsonl').exists():
            records = [json.loads(line) for line in (directory / 'run/records.jsonl').read_text().splitlines() if line.strip()]
        record = next((item for item in records if item.get('scenario') == 'fill10m'), {})
        for field in ('keys_requested', 'dbsize', 'used_memory', 'used_memory_rss', 'bytes_per_key_rss', 'bytes_per_key_used', 'ops_per_sec',
                      'p50_ms', 'p99_ms', 'p999_ms', 'max_ms', 'error', 'settled', 'settle_s', 'settle_samples', 'settle_timeout_s'):
            entry[field] = record.get(field)
        memory = owner_memory(directory)
        entry['server_memory_before_stop'] = memory
        peaks = [m['cgroup_peak_bytes'] for m in memory if m.get('container') and isinstance(m.get('cgroup_peak_bytes'), (int, float))]
        rss_peaks = [m['peak_rss_bytes'] for m in memory if isinstance(m.get('peak_rss_bytes'), (int, float))]
        entry['cgroup_peak_bytes'] = max(peaks) if peaks else None
        entry['peak_rss_bytes'] = max(rss_peaks) if rss_peaks else None
        if entry['dbsize']:
            entry['bytes_per_key_cgroup_peak'] = entry['cgroup_peak_bytes'] / entry['dbsize'] if entry['cgroup_peak_bytes'] else None
            entry['bytes_per_key_peak_rss'] = entry['peak_rss_bytes'] / entry['dbsize'] if entry['peak_rss_bytes'] else None
        entry.update(returncode=code, seconds=time.monotonic() - started, finished_at=time.time())
        valid = code == 0 and not record.get('error') and isinstance(record.get('dbsize'), int) and record['dbsize'] >= args.fill_keys and entry['bytes_per_key_rss'] is not None
        entry['status'] = 'valid' if valid else 'failed'
        invalid = reference_run.fill_invalid_fields(entry) if valid else {}
        if invalid:
            entry['invalid_fields'] = invalid
            for field in invalid:
                entry[field] = None
    code = 0 if all(engine['status'] == 'valid' for engine in engines) else 1
    good = [engine for engine in engines if engine['status'] == 'valid']
    if code and good and not setup['advisory']:
        result['measured'] = dict(excluded=len(engines) - len(good), valid=len(good), cases=len(engines), list='engines')
    return code


def image_pair(text):
    key, _, value = text.partition('=')
    if key not in ('redis', 'valkey', 'dragonfly', 'memtier') or not value:
        raise argparse.ArgumentTypeError('expected KEY=IMAGE with a key among redis, valkey, dragonfly, memtier')
    return key, value


def main():
    parser = argparse.ArgumentParser(description='Measure Eski against Redis, Valkey and Dragonfly by the method of bench/testbed/design.json on this host: '
                                     'an idle watch, a calibration that every engine must pass, rotated engine order, repetitions, the cooling, idle '
                                     'and frequency gates and per-second machine telemetry of the exam scheduler, the raw memtier output with the full '
                                     'histogram of every timed run; or the cases of the Redis benchmarks specification, one or more per command group; '
                                     'or the fill that gives memory per key.')
    parser.add_argument('mode', choices=('exam', 'multicore', 'calibrate', 'spec', 'fill'))
    parser.add_argument('--out', type=Path, required=True, help='new directory for this measurement')
    parser.add_argument('--profile', choices=('full', 'rehearsal'), required=True)
    parser.add_argument('--eski', type=Path, required=True)
    parser.add_argument('--server-cpus', required=True)
    parser.add_argument('--client-cpus', required=True)
    parser.add_argument('--control-cpus', required=True, help='CPUs outside both roles for the scheduler, the gates and the telemetry')
    parser.add_argument('--ports', required=True, help='FIRST-LAST, at least four free loopback ports')
    parser.add_argument('--image', type=image_pair, action='append', required=True)
    parser.add_argument('--server-memory', default='8g')
    parser.add_argument('--client-memory', default='2g')
    parser.add_argument('--maxmemory', type=int, default=6442450944)
    parser.add_argument('--spec-test-seconds', type=int, default=30)
    parser.add_argument('--spec-repetitions', type=int, default=2)
    parser.add_argument('--spec-cases-per-group', type=int, default=1)
    parser.add_argument('--spec-max-groups', type=int, default=0, help='keep only this many command groups, those with the smallest preloads; 0 keeps every group')
    parser.add_argument('--spec-archive', type=Path, help='the specification archive fetched ahead of time (tools/host_setup.sh user); '
                        'without it, or when it is missing, the step downloads the archive into its own directory')
    parser.add_argument('--threads', type=int, help='multicore: the server thread level; every engine gets this many server CPUs by '
                        'bench/baseline.py multicore_roles, Eski this many keyspace threads, the others this many I/O or proactor threads')
    parser.add_argument('--repetitions', type=int, help='repetitions of the benchmark phase instead of the design\'s')
    parser.add_argument('--eski-image-result', type=Path, help='exam, multicore, spec and fill: the result of bench/stock_image.py; when it holds an '
                        'image of the given binary, the eski-docker target runs, and otherwise the result records why it was left out')
    parser.add_argument('--eski-rows', choices=sorted(ESKI_ROWS), default='native', help='exam, multicore, spec and fill: Eski natively, in the '
                        'container of --eski-image-result, or both; when the container is asked for alone and its image is unusable, native '
                        'Eski runs instead and the result says so')
    parser.add_argument('--spare-cpus', help='multicore: CPUs outside every role that may serve as extra client CPUs (bench/baseline.py multicore_roles)')
    parser.add_argument('--reference-run', type=Path, help='exam, multicore, spec and fill: a reference run directory or bundle; when its step '
                        '--reference-step holds valid competitor measurements by this method for every case of this step, only Eski is measured '
                        'here and the result names the reference')
    parser.add_argument('--reference-step', help='the name of this step in the reference run')
    parser.add_argument('--targets', help='exam, multicore and calibrate: a comma separated subset of %s' % ','.join(TARGETS))
    parser.add_argument('--inspect-only', action='store_true', help='write the design, plans and profile and let the exam scheduler validate them '
                        'without the idle watch or a measurement; spec starts Eski and Redis once to list the commands they know')
    parser.add_argument('--workloads', help='exam and multicore: a comma separated subset of the design\'s workload keys to measure, every engine '
                        'through the same calibration, gates, maximum-rate and fixed-rate phases; the calibration workload still runs')
    parser.add_argument('--fixed-rate-repetitions', type=int, help='exam and multicore: repetitions of the fixed-rate phase, 2 by default '
                        '(1 in a rehearsal); 0 leaves the phase out')
    parser.add_argument('--fixed-rate-seconds', type=int, help='exam and multicore: timed seconds of each fixed-rate run, 30 by default (2 in a rehearsal)')
    parser.add_argument('--fixed-rate-workloads', type=int, help='exam and multicore: run the fixed-rate phase for the first N measured workloads '
                        'only, which keeps a rehearsal short; every workload by default')
    parser.add_argument('--fill-keys', type=int, default=10000000)
    parser.add_argument('--corrupt-check', action='store_true', help='deliberately expect one key too many in the first workload\'s DBSIZE check, to prove the check fails')
    args = parser.parse_args()
    if args.mode == 'multicore' and not (args.threads and args.threads >= 2):
        parser.error('multicore needs --threads of at least 2; one thread is the exam mode')
    if args.repetitions is not None and args.repetitions < 1:
        parser.error('--repetitions must be positive')
    if args.workloads is not None:
        args.workloads = args.workloads.split(',')
        if args.mode not in ('exam', 'multicore') or not all(args.workloads) or len(set(args.workloads)) != len(args.workloads):
            parser.error('--workloads takes distinct workload keys, for exam and multicore')
    if (args.fixed_rate_repetitions is not None and args.fixed_rate_repetitions < 0) or (args.fixed_rate_seconds is not None and args.fixed_rate_seconds < 1) \
            or (args.fixed_rate_workloads is not None and args.fixed_rate_workloads < 1):
        parser.error('--fixed-rate-repetitions must not be negative and --fixed-rate-seconds and --fixed-rate-workloads must be positive')
    if args.inspect_only and args.mode == 'fill':
        parser.error('--inspect-only applies to every mode but fill')
    if args.targets is not None and (args.mode not in ('exam', 'multicore', 'calibrate') or not args.targets.split(',')
                                     or not set(args.targets.split(',')) <= set(TARGETS) or len(set(args.targets.split(','))) != len(args.targets.split(','))):
        parser.error('--targets takes distinct names among %s, for exam, multicore and calibrate' % ','.join(TARGETS))
    if {key for key, _ in args.image} != {'redis', 'valkey', 'dragonfly', 'memtier'}:
        parser.error('--image is needed for redis, valkey, dragonfly and memtier')
    first, _, last = args.ports.partition('-')
    if not (first.isdigit() and last.isdigit() and int(last) - int(first) >= 3):
        parser.error('--ports needs a range of at least four ports')
    if args.eski_image_result is not None and (args.mode not in ('exam', 'multicore', 'spec', 'fill') or int(last) - int(first) < 4):
        parser.error('--eski-image-result applies to exam, multicore, spec and fill with a range of at least five ports')
    if (args.reference_run is None) != (args.reference_step is None) or (args.reference_run is not None and args.mode == 'calibrate'):
        parser.error('--reference-run and --reference-step go together, for exam, multicore, spec and fill')
    if args.reference_run is not None and args.targets:
        parser.error('--targets and --reference-run exclude each other')
    root = args.out.resolve()
    if args.spec_archive is not None:
        args.spec_archive = args.spec_archive.resolve()
    if root.exists():
        parser.error('%s already exists' % root)
    root.mkdir(parents=True)
    (root / 'control').mkdir()
    result = dict(schema=SCHEMA, mode=args.mode, profile=args.profile, qualifying=args.profile == 'full', note=None if args.profile == 'full' else NOT_QUALIFYING,
                  exit_code=1, started_at=time.time(), host_start=host_record(root, args.server_cpus, args.client_cpus))
    guard, watcher, write_end = start_guard(root)
    os.environ[GUARD_DIR] = str(guard)
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    message = 'finished'
    code = 1
    try:
        code = dict(exam=exam, multicore=exam, calibrate=exam, spec=spec, fill=fill)[args.mode](args, root, result)
    except Refused as error:
        result['error'] = str(error)
        code = 1
    except Exception as error:
        traceback.print_exc()
        result['error'] = '%s: %s' % (type(error).__name__, error)
        code = 1
    except KeyboardInterrupt:
        result['error'] = 'interrupted by a signal'
        message = 'interrupted'
        code = 130
    finally:
        leaked = finish_guard(guard, watcher, write_end, message)
        if leaked:
            result['leaked_and_cleaned'] = leaked
        result['guard_log'] = [json.loads(line) for line in (root / 'guard.log').read_text().splitlines()] if (root / 'guard.log').exists() else []
        result.update(exit_code=code, finished_at=time.time(), seconds=time.time() - result['started_at'],
                      host_end=host_record(root, args.server_cpus, args.client_cpus))
        write(root / 'result.json', result)
    return code


if __name__ == '__main__':
    sys.exit(main())
