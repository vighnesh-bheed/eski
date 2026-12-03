import argparse
import json
import signal
import statistics
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))
import reference_run
SCHEMA = 'eski-match-calibration-v1'
TARGET = 'redis'


def interrupted(signum, frame):
    raise KeyboardInterrupt


def cpu_model(path='/proc/cpuinfo'):
    try:
        text = Path(path).read_text()
    except OSError:
        return None
    return reference_run.cpu_model_text([line.split(':', 1)[1] for line in text.splitlines() if line.split(':', 1)[0].strip() == 'model name'])


def finite(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and value == value and value not in (float('inf'), float('-inf'))


def floor_of(result):
    workloads = ((result or {}).get('floor') or {}).get('workloads') or {}
    values = [row.get('floor') for row in workloads.values() if isinstance(row, dict) and row.get('verdict') == 'ok' and finite(row.get('floor'))]
    return max(values) if values else None


def competitor_of(result):
    cells = ((((result or {}).get('phases') or {}).get('calibration') or {}).get('cells') or [])
    rows = [row for row in (((result or {}).get('phases') or {}).get('calibration') or {}).get('measurements') or []
            if row.get('target') == TARGET and row.get('state') == 'successful' and finite(row.get('ops_per_sec'))]
    if not rows:
        return None, cells
    return statistics.median(row['ops_per_sec'] for row in rows), cells


def redis_image(result):
    engines = ((result or {}).get('design') or {}).get('engines') or []
    return next((row.get('image') for row in engines if isinstance(row, dict) and row.get('target') == TARGET), None)


def compare(reference, competitor, floor, host, image=None, client=None):
    findings = []
    if reference is None:
        return ['no reference run is recorded in the reference file, so this host cannot be compared; tools/improve_report.py reference '
                'writes it from the main bundle of a full run'], None
    if image is not None and reference.get('redis_image') != image:
        return ['the reference measured its calibration figure on the Redis image %s and this run calibrates on %s, so the figures are not '
                'comparable' % (reference.get('redis_image') or 'that it does not name', image)], None
    calibration = reference.get('calibration') or {}
    reference_floor = reference.get('noise_floor')
    reference_client = reference.get('noise_floor_client') or reference_run.FLOOR_CLIENT_BEFORE
    other_client = client is not None and reference_floor is not None and reference_client != client
    if other_client:
        reference_floor = None
    if reference_floor is not None and (not finite(reference_floor) or reference_floor <= 0):
        reference_floor = 'invalid'
    if competitor is None:
        findings.append('the competitor workload gave no valid measurement')
    if floor is None:
        findings.append('the A/A noise floor gave no clean workload')
    if reference_floor == 'invalid' or not finite(calibration.get('ops_per_sec')) or calibration['ops_per_sec'] <= 0:
        findings.append('the reference record holds an invalid noise floor or lacks its calibration figure')
    if findings:
        return findings, None
    width = max(reference_floor, floor) if reference_floor is not None else floor
    ratio = competitor / calibration['ops_per_sec']
    mine, theirs = reference_run.cpu_model_text(host), reference_run.cpu_model_text(reference.get('cpu_model'))
    note = None if reference_floor is not None else 'the reference run measured no A/A noise floor, so the width is this host\'s floor alone'
    if other_client:
        note = ('the reference run measured the fixed-rate rows of its A/A noise floor with %s and this host measures them with %s, so the '
                'reference floor is not used and the width is this host\'s floor alone' % (reference_client, client))
    verdict = dict(ratio=ratio, width=width, reference_floor=reference_floor, floor=floor, reference_cpu=theirs, cpu=mine,
                   reference_floor_client=reference_client, floor_client=client, note=note)
    if abs(ratio - 1) > width:
        findings.append('%s on %s differs from the reference run by a factor of %.4f, beyond the noise floor %.4f' % (
            calibration.get('workload'), TARGET, ratio, width))
    if reference_floor is not None and floor > 2 * reference_floor:
        findings.append('the A/A noise floor %.4f is more than twice the reference run\'s %.4f' % (floor, reference_floor))
    if theirs and mine and theirs != mine:
        findings.append('the CPU model %s differs from the reference run\'s %s' % (mine, theirs))
    return findings, verdict


def main():
    parser = argparse.ArgumentParser(description='Calibrate a repeat rental against the recorded reference run: one competitor workload '
                                     '(the stock calibration workload on Redis, through the exam scheduler and its gates) and the A/A noise '
                                     'floor of bench/ab.py, compared with the reference; a host that differs beyond the noise floor is flagged '
                                     'and the step fails, which stops nothing else.')
    parser.add_argument('--profile', choices=('full', 'rehearsal'), required=True)
    parser.add_argument('--eski', required=True)
    parser.add_argument('--server-cpus', required=True)
    parser.add_argument('--client-cpus', required=True)
    parser.add_argument('--control-cpus', required=True)
    parser.add_argument('--ports', required=True, help='FIRST-LAST, at least ten free loopback ports')
    parser.add_argument('--repetitions', type=int, required=True)
    parser.add_argument('--floor-rounds', type=int, required=True)
    parser.add_argument('--floor-seconds', type=int, required=True)
    parser.add_argument('--floor-warmup', type=int, required=True)
    parser.add_argument('--floor-workloads', required=True)
    parser.add_argument('--image', action='append', required=True)
    parser.add_argument('--server-memory', required=True)
    parser.add_argument('--client-memory', required=True)
    parser.add_argument('--maxmemory', required=True)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--reference', type=Path, help='the reference record file, bench/match_reference.json')
    group.add_argument('--reference-run', type=Path, help='a reference run directory or its main bundle; the record is derived from its stock '
                       'exam, its noise floor when it has one and its host')
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--result', type=Path, required=True)
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, interrupted)
    out = args.out.resolve()
    out.mkdir(parents=True)
    images = dict(item.split('=', 1) for item in args.image)
    first = int(args.ports.split('-')[0])
    result = dict(schema=SCHEMA, profile=args.profile, target=TARGET, exit_code=1, reference_file=str(args.reference or args.reference_run))
    try:
        try:
            if args.reference_run is not None:
                record = reference_run.reference_record(reference_run.Source(args.reference_run))
            else:
                record = json.loads((args.reference if args.reference.is_absolute() else ROOT / args.reference).read_text())
        except (OSError, ValueError, KeyError) as error:
            record = None
            result['reference_error'] = str(error)
        reference = record.get('reference') if isinstance(record, dict) and isinstance(record.get('reference'), dict) else None
        result['reference'] = reference
        exam = [sys.executable, '-IB', str(HERE / 'stock_exam.py'), 'calibrate', '--targets', TARGET, '--repetitions', str(args.repetitions),
                '--out', str(out / 'competitor'), '--profile', args.profile, '--eski', args.eski, '--server-cpus', args.server_cpus,
                '--client-cpus', args.client_cpus, '--control-cpus', args.control_cpus, '--ports', '%d-%d' % (first, first + 3),
                '--server-memory', args.server_memory, '--client-memory', args.client_memory, '--maxmemory', args.maxmemory]
        for key in ('redis', 'valkey', 'dragonfly', 'memtier'):
            exam += ['--image', '%s=%s' % (key, images[key])]
        with (out / 'competitor.log').open('wb') as log:
            result['competitor_exit'] = subprocess.run(exam, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
        competitor_result = json.loads((out / 'competitor/result.json').read_text()) if (out / 'competitor/result.json').exists() else {}
        result['competitor'], result['competitor_cells'] = competitor_of(competitor_result)
        floor = [sys.executable, '-IB', str(HERE / 'ab_floor_run.py'), '--binary', args.eski, '--server-cpus', args.server_cpus,
                 '--client-cpus', args.client_cpus, '--control-cpus', args.control_cpus, '--port', str(first + 4),
                 '--memtier-image', images['memtier'], '--rounds', str(args.floor_rounds), '--seconds', str(args.floor_seconds),
                 '--warmup', str(args.floor_warmup), '--workloads', args.floor_workloads, '--out', str(out / 'noise-floor'),
                 '--result', str(out / 'noise-floor.json')]
        with (out / 'noise-floor.log').open('wb') as log:
            result['floor_exit'] = subprocess.run(floor, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
        floor_result = json.loads((out / 'noise-floor.json').read_text()) if (out / 'noise-floor.json').exists() else {}
        result['floor'] = floor_result.get('floor')
        result['fixed_rate_client'] = floor_result.get('fixed_rate_client')
        result['noise_floor'] = floor_of(floor_result)
        result['noise_floor_client'] = reference_run.floor_client(floor_result)
        result['cpu_model'] = cpu_model()
        result['redis_image'] = redis_image(competitor_result)
        result['findings'], result['comparison'] = compare(reference, result['competitor'], result['noise_floor'], result['cpu_model'],
                                                           result['redis_image'] or images['redis'], result['noise_floor_client'])
        if reference is None and result.get('reference_error'):
            result['findings'] = ['the reference gives no calibration record: %s' % result['reference_error']]
        result['host_differs'] = bool(result['findings'])
        result['exit_code'] = int(bool(result['findings']) or result['competitor_exit'] != 0 or result['floor_exit'] != 0)
    except KeyboardInterrupt:
        result.update(error='interrupted', exit_code=130)
    finally:
        args.result.write_text(json.dumps(result, indent=1, sort_keys=True, default=str) + '\n')
    return result['exit_code']


if __name__ == '__main__':
    sys.exit(main())
