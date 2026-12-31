import argparse
import contextlib
import copy
import csv
import io
import json
import os
import platform
import random
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import time
from importlib import metadata
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
BENCH = HERE.parent
sys.path.insert(0, str(BENCH))
import exam_metrics
import search_bench
import stock_image
from harness import Container, docker, pairs, parse_info

SCHEMA = 'eski-baseline-ann-benchmarks-v1'
PINS_SCHEMA = 'eski-ann-benchmarks-pins-v1'
PINS = HERE / 'pins.json'
CONFIG = HERE / 'vector_sets/config.yml'
MODULE = HERE / 'vector_sets/module.py'
REQUIREMENTS = HERE / 'requirements.txt'
DOWNLOADS = BENCH.parent / '.build/downloads'
ENGINES = ('eski', 'redis')
QUANT_TYPES = {'NOQUANT': 'f32', 'Q8': 'int8', 'BIN': 'bin'}
K = 10
KEY = 'ann:vectors'
DEFAULT_EF = '10,20,40,80,120,200,400,600,800'
EPSILON = 1e-3
VERIFY = dict(dataset='random-xs-20-angular', rows=2000, dim=20, queries=50, depth=100, seed=238)
RECALL_FLOOR = 0.95
POINT_FIELDS = {'recall': 'k-nn', 'queries_per_s': 'qps', 'p50_ms': 'p50', 'p95_ms': 'p95', 'p99_ms': 'p99', 'p999_ms': 'p999'}
STARTS = 20
INSTANTIATED = 'Trying to instantiate'
TIMED_LINE = re.compile(r'Built index in|\d{4}-\d\d-\d\d ')
SHA256 = re.compile(r'[0-9a-f]{64}')
LOCAL = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]*')


def interrupted(signum, frame):
    raise KeyboardInterrupt


def pin_problems(pins):
    if not isinstance(pins, dict) or pins.get('schema') != PINS_SCHEMA:
        return ['the file is not a %s file' % PINS_SCHEMA]
    problems = []
    harness, datasets = pins.get('harness') or {}, pins.get('datasets') or {}
    if not re.fullmatch(r'[0-9a-f]{40}', str(harness.get('revision'))) or str(harness.get('revision')) not in str(harness.get('url')):
        problems.append('the harness has no commit that its URL names')
    for name, row in [('the harness', harness), *datasets.items()]:
        if (not str(row.get('url')).startswith('https://') or not LOCAL.fullmatch(str(row.get('local')))
                or not SHA256.fullmatch(str(row.get('sha256'))) or type(row.get('bytes')) is not int or row['bytes'] < 1):
            problems.append('%s lacks its https URL, local name, byte count or sha256' % name)
    for name, row in datasets.items():
        if row.get('distance') != 'angular' or any(type(row.get(key)) is not int or row[key] < 1 for key in ('rows', 'dim', 'queries')):
            problems.append('%s is not a cosine dataset with its rows, dimension and queries' % name)
    return problems if datasets else problems + ['no dataset is pinned']


def read_pins(path=PINS):
    pins = json.loads(Path(path).read_text())
    problems = pin_problems(pins)
    if problems:
        raise ValueError('%s: %s' % (path, '; '.join(problems)))
    return pins


def pinned_file(row, root):
    path = Path(root) / row['local']
    if not path.is_file():
        raise ValueError('%s is missing; it comes from %s' % (path, row['url']))
    if path.stat().st_size != row['bytes'] or stock_image.sha(path) != row['sha256']:
        raise ValueError('%s does not match its pinned size and sha256' % path)
    return path.resolve()


def packages():
    locked = dict(line.split('==') for line in REQUIREMENTS.read_text().split())
    found = {}
    for name, version in locked.items():
        try:
            found[name] = metadata.version(name)
        except metadata.PackageNotFoundError:
            found[name] = None
    wrong = ['%s %s instead of %s' % (name, found[name], version) for name, version in locked.items() if found[name] != version]
    if wrong:
        raise ValueError('run this driver with the Python of an environment made from %s: %s' % (REQUIREMENTS, ', '.join(wrong)))
    return found


def unpack(archive, revision, target):
    with tarfile.open(archive) as source:
        source.extractall(target, filter='data')
    harness = Path(target) / ('ann-benchmarks-' + revision)
    folder = harness / 'ann_benchmarks/algorithms/vector_sets'
    folder.mkdir()
    shutil.copyfile(MODULE, folder / 'module.py')
    (harness / 'data').mkdir()
    shutil.rmtree(harness / 'results')
    return harness


def case_config(engine, quantisation, efs):
    config = json.loads(CONFIG.read_text())
    entry = config['float']['angular'][0]
    group = copy.deepcopy(entry['run_groups'][quantisation])
    group['query_args'] = [list(efs)]
    entry.update(name='%s-%s' % (engine, quantisation.lower()), run_groups={quantisation: group})
    return config


def cases(args):
    found = []
    for rep in range(1, args.repetitions + 1):
        order = ENGINES if rep % 2 else ENGINES[::-1]
        found += [dict(rep=rep, dataset=name, quantisation=quantisation, engine=engine)
                  for name in args.datasets for quantisation in args.quantisations for engine in order]
    return found


def synthetic(path):
    import h5py
    import numpy
    source, count = random.Random(VERIFY['seed']), VERIFY['rows']
    vectors = numpy.array([[source.gauss(0, 1) for _ in range(VERIFY['dim'])] for _ in range(count + VERIFY['queries'])], dtype='<f4')
    unit = vectors.astype('<f8')
    unit /= numpy.linalg.norm(unit, axis=1)[:, None]
    exact = 1 - unit[count:] @ unit[:count].T
    order = numpy.argsort(exact, axis=1, kind='stable')[:, :VERIFY['depth']]
    with h5py.File(path, 'w') as target:
        target.attrs['distance'] = 'angular'
        for name, value, kind in (('train', vectors[:count], '<f4'), ('test', vectors[count:], '<f4'), ('neighbors', order, '<i4'),
                                  ('distances', numpy.take_along_axis(exact, order, axis=1), '<f4')):
            target.create_dataset(name, data=value.astype(kind))
    return exact.tolist()


def independent_recall(found, exact):
    hits = 0
    for number, (ids, distances) in enumerate(zip(found, exact, strict=True)):
        if len(ids) != K or len(set(ids)) != K or not all(0 <= item < len(distances) for item in ids):
            raise RuntimeError('query %d returned %r, not %d distinct rows below %d' % (number, ids, K, len(distances)))
        bound = sorted(distances)[K - 1] + EPSILON
        hits += sum(distances[item] <= bound for item in ids)
    return hits / (K * len(found))


def result_files(harness, dataset, config, efs):
    entry = config['float']['angular'][0]
    arguments = next(iter(entry['run_groups'].values()))['args']
    folder = harness / 'results' / dataset / str(K) / entry['name']
    return {ef: folder / ('_'.join(map(str, [*arguments, ef])) + '.hdf5') for ef in efs}


def verified_points(harness, dataset, files, exact, quantisation):
    import h5py
    if str(harness) not in sys.path:
        sys.path.insert(0, str(harness))
    from ann_benchmarks.plotting.metrics import all_metrics
    with h5py.File(harness / 'data' / (dataset + '.hdf5')) as source:
        truth = list(source['distances'])
    points = []
    for ef, path in files.items():
        with h5py.File(path, 'r+') as run, contextlib.redirect_stdout(io.StringIO()):
            printed = float(all_metrics['k-nn']['function'](truth, run['distances'][:], run.require_group('metrics'), None, dict(count=K)))
            own = independent_recall(run['neighbors'][:].tolist(), exact)
        if abs(printed - own) > 1e-9:
            raise RuntimeError('the harness counts recall %.6f at ef %d and an independent count gives %.6f' % (printed, ef, own))
        points.append(dict(ef=ef, recall=printed, independent_recall=own))
    if quantisation == 'NOQUANT' and points[-1]['recall'] < RECALL_FLOOR:
        raise RuntimeError('recall %.4f at ef %d is below %g without quantisation' % (points[-1]['recall'], points[-1]['ef'], RECALL_FLOOR))
    return points


def timed_points(path, efs, count):
    with open(path, newline='') as handle:
        rows = {int(re.search(r'ef=(\d+)\)$', row['parameters'])[1]): row for row in csv.DictReader(handle)}
    if sorted(rows) != list(efs):
        raise RuntimeError('the export of the harness names ef %s instead of %s' % (sorted(rows), list(efs)))
    seconds = float(rows[efs[0]]['build'])
    return dict(insertion=dict(seconds=seconds, vectors_per_s=count / seconds),
                points=[dict(ef=ef, **{name: float(rows[ef][field]) for name, field in POINT_FIELDS.items()}) for ef in efs])


def command(args, harness, log, *argv):
    line = ['taskset', '-c', args.client_cpus, sys.executable, '-u', *argv]
    environment = {key: value for key, value in os.environ.items() if not key.startswith('PYTHON')}
    environment.update(PYTHONDONTWRITEBYTECODE='1', PYTHONNOUSERSITE='1', OPENBLAS_NUM_THREADS='1', VECTOR_SETS_HOST='127.0.0.1',
                       VECTOR_SETS_PORT=str(args.port))
    with open(log, 'wb') as handle:
        process = subprocess.Popen(line, cwd=harness, env=environment, stdin=subprocess.DEVNULL, stdout=handle, stderr=subprocess.STDOUT,
                                   start_new_session=True)
        try:
            code = process.wait(timeout=args.build_timeout)
        except BaseException as error:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
            if isinstance(error, subprocess.TimeoutExpired):
                raise TimeoutError('%s did not finish within %d s' % (argv[0], args.build_timeout)) from None
            raise
    return line, code


def start(args, engine, folder):
    name = 'eski-ann-%s-%d-%d' % (engine, args.port, os.getpid())
    tmpfs = '/data:rw,mode=1777,size=64m'
    if engine == 'eski':
        return search_bench.start_eski(args, args.port, folder, name, args.maxmemory, args.server_memory, tmpfs)[0]
    argv = ['redis-server', '--bind', '127.0.0.1', '--port', args.port, '--protected-mode', 'yes', '--save', '', '--appendonly', 'no', '--maxmemory',
            args.maxmemory]
    return Container(name, args.image, argv, args.port, folder, cpus=args.server_cpus, memory=args.server_memory, tmpfs=tmpfs)


def memory(server):
    connection = server.conn()
    try:
        return search_bench.memory(connection, server.pid, server)
    finally:
        connection.close()


def described(server, config, shape):
    arguments = next(iter(config['float']['angular'][0]['run_groups'].values()))['args']
    connection = server.conn()
    try:
        info = parse_info(connection.call('INFO', 'server'))
        vinfo = {key: value.decode() if isinstance(value, bytes) else value for key, value in pairs(connection.call('VINFO', KEY)).items()}
        count = connection.call('VCARD', KEY)
    finally:
        connection.close()
    wanted = {'size': shape['rows'], 'vector-dim': shape['dim'], 'quant-type': QUANT_TYPES[arguments[0]], 'hnsw-m': arguments[1]}
    if count != shape['rows'] or any(vinfo.get(key) != value for key, value in wanted.items()):
        raise RuntimeError('the server holds %r vectors and describes %r, not %r' % (count, vinfo, wanted))
    return dict(version=(info.get('eski_version') or info.get('redis_version')).strip(), vinfo=vinfo, vcard=count)


def tail(log):
    return log.read_text(errors='replace')[-1500:]


def run_case(args, case, harness, shape, exact):
    engine, dataset, quantisation = case['engine'], case['dataset'], case['quantisation']
    row, server = dict(case), None
    folder = args.out / ('rep-%d-%s-%s-%s' % (case['rep'], dataset, quantisation.lower(), engine))
    folder.mkdir()
    try:
        config = case_config(engine, quantisation, args.ef)
        text = json.dumps(config, indent=1) + '\n'
        for path in (folder, harness / 'ann_benchmarks/algorithms/vector_sets'):
            (path / 'config.yml').write_text(text)
        server = start(args, engine, folder / 'server')
        empty = memory(server)
        files, log = result_files(harness, dataset, config, args.ef), folder / 'harness.log'
        try:
            for attempt in range(1, STARTS + 1):
                row['command'], code = command(args, harness, log, 'run.py', '--local', '--dataset', dataset, '--count', str(K), '--algorithm',
                                               config['float']['angular'][0]['name'], '--runs', str(args.runs))
                row['harness_starts'] = attempt
                if code or INSTANTIATED in log.read_text(errors='replace'):
                    break
        finally:
            if args.verify_only:
                log.write_text(''.join(line for line in log.read_text(errors='replace').splitlines(True) if not TIMED_LINE.match(line)))
        missing = [ef for ef, path in files.items() if not path.is_file()]
        if code or missing:
            raise RuntimeError('the harness exited with %d and left no result for ef %s: %s' % (code, missing, tail(log)))
        full = memory(server)
        grown = {name: (full[field] - empty[field]) / shape['rows'] for name, field in (('resident', 'rss_bytes'), ('used_memory', 'used_memory'))}
        row.update(described(server, config, shape), memory_empty=empty, memory_full=full, bytes_per_vector=grown,
                   container_memory_peak=(full.get('cgroup') or {}).get('memory.peak'))
        if args.verify_only:
            row['points'] = verified_points(harness, dataset, files, exact, quantisation)
        else:
            log, metrics = folder / 'export.log', folder / 'metrics.csv'
            row['export_command'], code = command(args, harness, log, 'data_export.py', '--output', str(metrics))
            if code:
                raise RuntimeError('the export of the harness exited with %d: %s' % (code, tail(log)))
            row.update(timed_points(metrics, args.ef, shape['rows']))
    except (Exception, SystemExit) as error:
        row['reason'] = '%s: %s' % (type(error).__name__, str(error)[:3000])
    finally:
        try:
            if server is not None:
                server.stop()
        finally:
            if args.verify_only:
                shutil.rmtree(harness / 'results', ignore_errors=True)
            elif (harness / 'results').is_dir():
                shutil.move(harness / 'results', folder / 'results')
    if not args.verify_only:
        row['raw'] = {str(path.relative_to(args.out)): stock_image.sha(path) for path in sorted((folder / 'results').rglob('*.hdf5'))}
    return row


def image_id(image):
    done = docker('image', 'inspect', '--format', '{{.Id}}', image)
    if done.returncode:
        raise ValueError('the image %s is not on this host: %s' % (image, done.stderr.strip()[-300:]))
    return done.stdout.strip()


def write_summary(path, summary):
    pending = path.with_name('.' + path.name + '.part')
    pending.write_text(json.dumps(summary, indent=1) + '\n')
    pending.replace(path)


def parse(argv=None):
    parser = argparse.ArgumentParser(description='The public ann-benchmarks harness on the vector sets of Eski and Redis: for every dataset, '
                                     'quantisation and engine a fresh server container is filled and searched by the pinned harness itself, and '
                                     'recall and queries per second are the ones its own export prints. Start it with the Python of an environment '
                                     'made from bench/ann/requirements.txt.')
    parser.add_argument('--eski-image-result', type=Path, required=True, help='the result of bench/stock_image.py that names the Eski image')
    parser.add_argument('--image', required=True, help='the Redis image')
    parser.add_argument('--server-cpus', required=True)
    parser.add_argument('--client-cpus', required=True)
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--datasets', default='glove-100-angular,nytimes-256-angular')
    parser.add_argument('--ef', default=DEFAULT_EF)
    parser.add_argument('--quantisations', default=','.join(QUANT_TYPES))
    parser.add_argument('--runs', type=int, default=3, help='passes over the queries at each ef, of which the harness counts the fastest')
    parser.add_argument('--repetitions', type=int, default=2, help='fresh servers per case; the engine order reverses each time')
    parser.add_argument('--data-root', type=Path, default=DOWNLOADS, help='the folder that holds the files of pins.json under their local names')
    parser.add_argument('--server-memory', default='8g')
    parser.add_argument('--maxmemory', default='6442450944')
    parser.add_argument('--build-timeout', type=int, default=14400, help='seconds the harness may take for one case, insertion and searches together')
    parser.add_argument('--verify-only', action='store_true', help='check the whole path on a small generated dataset; nothing is timed')
    args = parser.parse_args(argv)
    try:
        args.ef = sorted({int(value) for value in args.ef.split(',')})
        shared = exam_metrics.cpu_set(args.server_cpus) & exam_metrics.cpu_set(args.client_cpus)
    except ValueError as error:
        parser.error('--ef takes whole numbers and the CPUs are Linux CPU lists: %s' % error)
    args.datasets, args.quantisations = args.datasets.split(','), args.quantisations.split(',')
    if args.verify_only:
        args.datasets, args.runs, args.repetitions = [VERIFY['dataset']], 1, 1
    if shared or min(args.ef) < K or min(args.runs, args.repetitions, args.build_timeout) < 1 or set(args.quantisations) - set(QUANT_TYPES):
        parser.error('server and client CPUs must differ, every ef must be at least %d, the counts positive and the quantisations among %s'
                     % (K, ', '.join(QUANT_TYPES)))
    return args


def prepare(args, summary):
    pins = read_pins()
    unknown = set(args.datasets) - set(pins['datasets']) - {VERIFY['dataset']}
    if unknown:
        raise ValueError('%s is not pinned in %s' % (', '.join(sorted(unknown)), PINS))
    summary['software'] = dict(packages(), python=platform.python_version())
    built, reason = stock_image.usable(args.eski_image_result)
    if built is None:
        raise ValueError(reason)
    args.eski_image = built['image_id']
    summary['images'] = dict(eski=image_id(built['image_id']), redis=image_id(args.image), redis_reference=args.image)
    summary['eski_binary_sha256'] = built.get('native_sha256')
    archive = pinned_file(pins['harness'], args.data_root)
    harness = unpack(archive, pins['harness']['revision'], args.out / 'harness')
    files, exact = {path.name: path for path in (PINS, CONFIG, MODULE, REQUIREMENTS, archive)}, None
    if args.verify_only:
        shapes = {VERIFY['dataset']: VERIFY}
        files['generated dataset'] = harness / 'data' / (VERIFY['dataset'] + '.hdf5')
        exact = synthetic(files['generated dataset'])
    else:
        shapes = {name: pins['datasets'][name] for name in args.datasets}
        for name, row in shapes.items():
            files[row['local']] = pinned_file(row, args.data_root)
            (harness / 'data' / (name + '.hdf5')).symlink_to(files[row['local']])
    summary.update(harness=pins['harness'], datasets=shapes, inputs={name: stock_image.sha(path) for name, path in files.items()})
    return harness, shapes, exact


def main(argv=None):
    args = parse(argv)
    args.out = args.out.resolve()
    args.out.mkdir(parents=True)
    signal.signal(signal.SIGTERM, interrupted)
    report = args.out / 'summary.json'
    summary = dict(schema=SCHEMA, exit_code=1, timed=not args.verify_only, k=K, ef_search=args.ef, quantisations=args.quantisations, runs=args.runs,
                   repetitions=args.repetitions, server_cpus=args.server_cpus, client_cpus=args.client_cpus, server_memory=args.server_memory,
                   maxmemory=args.maxmemory, rows=[], exclusions=[])
    if not args.verify_only:
        summary['started_at'] = time.time()
    try:
        harness, shapes, exact = prepare(args, summary)
        for case in cases(args):
            row = run_case(args, case, harness, shapes[case['dataset']], exact)
            summary['exclusions' if 'reason' in row else 'rows'].append(row)
            write_summary(report, summary)
        summary['exit_code'] = int(bool(summary['exclusions']))
    except KeyboardInterrupt:
        summary.update(error='interrupted', exit_code=130)
        raise
    except (Exception, SystemExit) as error:
        summary['error'] = '%s: %s' % (type(error).__name__, error)
        print(summary['error'], file=sys.stderr)
    finally:
        if not args.verify_only:
            summary['finished_at'] = time.time()
        write_summary(report, summary)
        shutil.rmtree(args.out / 'harness', ignore_errors=True)
    for row in summary['exclusions']:
        print('excluded: {dataset} {quantisation} {engine} repetition {rep}: {reason}'.format(**row), file=sys.stderr)
    return summary['exit_code']


if __name__ == '__main__':
    sys.exit(main())
