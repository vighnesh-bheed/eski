import array
import contextlib
import csv
import hashlib
import importlib.util
import io
import json
import os
import socket
import struct
import sys
import tarfile
import tempfile
import threading
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_algorithm():
    base = types.ModuleType('eski_annb.algorithms.base.module')
    base.BaseANN = type('BaseANN', (), {})
    with mock.patch.dict(sys.modules, {base.__name__: base}):
        return load('eski_annb.algorithms.vector_sets.module', HERE / 'ann/vector_sets/module.py')


run = load('eski_ann_run', HERE / 'ann/run.py')
baseline = load('eski_ann_plan', HERE / 'baseline.py')
paired = load('eski_paired_steps', HERE.parent / 'tools/paired_steps.py')
algorithm = load_algorithm()
GIVEN = ['--eski-image-result', 'image.json', '--image', 'redis', '--server-cpus', '1', '--client-cpus', '2', '--port', '18439']
TIMES = {'seconds', 'vectors_per_s', 'queries_per_s', 'started_at', 'finished_at', 'insertion', 'p50_ms', 'p95_ms', 'p99_ms', 'p999_ms',
         'export_command'}


def importable(*names):
    return all(importlib.util.find_spec(name) for name in names)


def keys_of(value):
    if isinstance(value, dict):
        return set(value) | {key for item in value.values() for key in keys_of(item)}
    return {key for item in value for key in keys_of(item)} if isinstance(value, list) else set()


class Matrix(list):
    def astype(self, kind, copy=True):
        assert kind == '<f4'
        return self

    def __getitem__(self, index):
        found = super().__getitem__(index)
        return Matrix(found) if isinstance(index, slice) else found


class Vector(array.array):
    def astype(self, kind, copy=True):
        assert kind == '<f4'
        return self


class Peer:
    def __init__(self, answers=None):
        self.answers, self.seen = answers or {}, []
        self.near, far = socket.socketpair()
        self.far = algorithm.Client(far)
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        with contextlib.suppress(ConnectionError, OSError):
            while True:
                request = self.far.reply()
                self.seen.append(request)
                self.far.connection.sendall(self.answer(request))

    def answer(self, request):
        name = request[0].decode()
        count = sum(1 for item in self.seen if item[0] == b'VADD')
        info = b'# Memory\r\nused_memory_rss:9\r\nused_memory:%d\r\n' % (1024 * (100 + count))
        usual = {'DEL': b':0\r\n', 'VADD': b':1\r\n', 'VCARD': b':%d\r\n' % count, 'INFO': b'$%d\r\n%s\r\n' % (len(info), info),
                 'VINFO': b'*4\r\n+quant-type\r\n+int8\r\n+size\r\n:%d\r\n' % count, 'VSIM': b'*2\r\n$1\r\n7\r\n$3\r\n130\r\n'}
        return self.answers.get(name) or usual[name]

    def algorithm(self, *arguments):
        with (mock.patch.object(algorithm.socket, 'create_connection', return_value=self.near) as connect,
              mock.patch.dict(os.environ, VECTOR_SETS_HOST='127.0.0.1', VECTOR_SETS_PORT='18439'), mock.patch.object(socket.socket, 'setsockopt')):
            made = algorithm.VectorSets(*arguments)
        self.address = connect.call_args.args[0]
        return made

    def close(self):
        with contextlib.suppress(OSError):
            self.far.connection.shutdown(socket.SHUT_RDWR)
        self.thread.join(5)
        self.far.close()
        self.near.close()


class PinTests(unittest.TestCase):
    def test_the_shipped_pins_are_complete_and_name_cosine_datasets(self):
        pins = run.read_pins()
        self.assertEqual(run.pin_problems(pins), [])
        self.assertEqual(set(run.parse(GIVEN + ['--out', 'never']).datasets), set(pins['datasets']))
        self.assertEqual(pins['harness']['licence'], 'MIT')

    def test_incomplete_pins_are_named(self):
        for change, text in ((lambda pins: pins['harness'].update(revision='main'), 'no commit'),
                             (lambda pins: pins['datasets']['glove-100-angular'].update(sha256='00'), 'glove-100-angular lacks'),
                             (lambda pins: pins['datasets']['glove-100-angular'].update(url='http://example.org/x'), 'glove-100-angular lacks'),
                             (lambda pins: pins['datasets']['glove-100-angular'].update(bytes=True), 'glove-100-angular lacks'),
                             (lambda pins: pins['datasets']['nytimes-256-angular'].update(distance='euclidean'), 'not a cosine dataset'),
                             (lambda pins: pins.update(datasets={}), 'no dataset')):
            pins = json.loads(run.PINS.read_text())
            change(pins)
            self.assertIn(text, '; '.join(run.pin_problems(pins)))

    def test_a_download_must_match_its_size_and_hash(self):
        with tempfile.TemporaryDirectory() as folder:
            row = dict(local='data', url='https://example.org/data', bytes=3, sha256=hashlib.sha256(b'abc').hexdigest())
            with self.assertRaisesRegex(ValueError, 'is missing'):
                run.pinned_file(row, folder)
            (Path(folder) / 'data').write_text('abd')
            with self.assertRaisesRegex(ValueError, 'does not match'):
                run.pinned_file(row, folder)
            (Path(folder) / 'data').write_text('abc')
            self.assertEqual(run.pinned_file(row, folder), (Path(folder) / 'data').resolve())

    def test_every_package_is_locked_to_one_version_and_another_environment_is_refused(self):
        lines = run.REQUIREMENTS.read_text().splitlines()
        self.assertEqual(lines, sorted(lines))
        self.assertTrue(all(len(line.split('==')) == 2 for line in lines))
        with mock.patch.object(run.metadata, 'version', return_value='0'), self.assertRaisesRegex(ValueError, 'numpy 0 instead of'):
            run.packages()


class AlgorithmTests(unittest.TestCase):
    def test_commands_are_encoded_and_replies_parsed(self):
        self.assertEqual(algorithm.encode(('VADD', b'\r\n', 12)), b'*3\r\n$4\r\nVADD\r\n$2\r\n\r\n\r\n$2\r\n12\r\n')
        near, far = socket.socketpair()
        client = algorithm.Client(near)
        far.sendall(b'+OK\r\n:-3\r\n$4\r\na\r\nb\r\n$-1\r\n*2\r\n$1\r\n5\r\n*0\r\n-ERR no\r\n!x\r\n$9\r\nshort')
        far.close()
        self.assertEqual([client.reply() for _ in range(5)], [b'OK', -3, b'a\r\nb', None, [b'5', []]])
        for kind, text in ((RuntimeError, 'ERR no'), (ValueError, 'unknown reply'), (ConnectionError, 'closed'), (ConnectionError, 'closed')):
            with self.assertRaisesRegex(kind, text):
                client.reply()
        client.close()

    def test_fit_names_every_vector_by_its_row_and_a_query_maps_names_back(self):
        peer = Peer()
        made = peer.algorithm('Q8', 16, 200)
        rows = Matrix(Vector('f', (index, 1)) for index in range(300))
        before = made.get_memory_usage()
        made.fit(rows)
        added = [item for item in peer.seen if item[0] == b'VADD']
        self.assertEqual(peer.address, ('127.0.0.1', 18439))
        self.assertEqual([int(item[4]) for item in added], list(range(300)))
        self.assertEqual([item[3] for item in added], [struct.pack('<2f', index, 1) for index in range(300)])
        self.assertEqual(added[7][:3] + added[7][5:], [b'VADD', run.KEY.encode(), b'FP32', b'Q8', b'EF', b'200', b'M', b'16'])
        self.assertEqual((before, made.get_memory_usage()), (0, 300))
        self.assertEqual(made.get_additional(), {'vinfo-quant-type': 'int8', 'vinfo-size': 300})
        made.set_query_arguments(40)
        self.assertEqual(made.query(Vector('f', (1, 2)), 10), [7, 130])
        self.assertEqual(peer.seen[-1], [b'VSIM', run.KEY.encode(), b'FP32', struct.pack('<2f', 1, 2), b'COUNT', b'10', b'EF', b'40'])
        self.assertEqual(made.name, 'vector-sets(Q8, M=16, efConstruction=200, ef=40)')
        made.done()
        peer.close()

    def test_a_refused_or_lost_vector_fails_the_case(self):
        for answers, text in ((dict(VADD=b'-OOM command not allowed\r\n'), 'OOM command'), (dict(VADD=b':0\r\n'), 'instead of 1'),
                              (dict(VCARD=b':1\r\n'), 'VCARD is 1 after 3')):
            peer = Peer(answers)
            made = peer.algorithm('NOQUANT', 16, 200)
            with self.assertRaisesRegex(RuntimeError, text):
                made.fit(Matrix(Vector('f', (index,)) for index in range(3)))
            peer.close()


class DriverTests(unittest.TestCase):
    def test_options_are_checked(self):
        args = run.parse(GIVEN + ['--out', 'never', '--ef', '40,10,40'])
        self.assertEqual((args.ef, args.quantisations), ([10, 40], ['NOQUANT', 'Q8', 'BIN']))
        for wrong in (['--ef', '9'], ['--ef', 'x'], ['--runs', '0'], ['--quantisations', 'Q4'], ['--client-cpus', '1-2'], ['--client-cpus', 'x']):
            with self.subTest(wrong), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                run.parse(GIVEN + ['--out', 'never', *wrong])

    def test_each_case_gets_one_definition_with_its_ef_values(self):
        shipped = json.loads(run.CONFIG.read_text())['float']['angular'][0]
        self.assertEqual({name: group['args'] for name, group in shipped['run_groups'].items()}, {name: [name, 16, 200] for name in run.QUANT_TYPES})
        self.assertTrue(all(group['query_args'] == [[int(ef) for ef in run.DEFAULT_EF.split(',')]] for group in shipped['run_groups'].values()))
        config = run.case_config('redis', 'BIN', [10, 64])
        group = dict(args=['BIN', 16, 200], query_args=[[10, 64]])
        self.assertEqual(config, {'float': {'angular': [dict(shipped, name='redis-bin', run_groups={'BIN': group})]}})
        files = run.result_files(Path('/h'), 'glove-100-angular', config, [10, 64])
        self.assertEqual(str(files[64]), '/h/results/glove-100-angular/10/redis-bin/BIN_16_200_64.hdf5')

    def test_the_engine_order_reverses_with_every_repetition(self):
        args = run.parse(GIVEN + ['--out', 'never', '--datasets', 'nytimes-256-angular', '--quantisations', 'Q8,BIN'])
        self.assertEqual([(case['rep'], case['quantisation'], case['engine']) for case in run.cases(args)],
                         [(1, 'Q8', 'eski'), (1, 'Q8', 'redis'), (1, 'BIN', 'eski'), (1, 'BIN', 'redis'),
                          (2, 'Q8', 'redis'), (2, 'Q8', 'eski'), (2, 'BIN', 'redis'), (2, 'BIN', 'eski')])

    def test_recall_is_counted_independently_and_rows_are_checked(self):
        exact = [[index / 10 for index in range(20)]]
        self.assertEqual(run.independent_recall([[0, 1, 2, 3, 4, 5, 6, 7, 8, 19]], exact), 0.9)
        self.assertEqual(run.independent_recall([[0, 1, 2, 3, 4, 5, 6, 7, 8, 10]], [[0.5] * 20]), 1.0)
        for wrong in ([0] * 10, [0, 1], [*range(9), 20], [*range(9), -1]):
            with self.assertRaisesRegex(RuntimeError, 'distinct rows'):
                run.independent_recall([wrong], exact)

    def test_the_export_of_the_harness_becomes_points(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'metrics.csv'
            with open(path, 'w', newline='') as handle:
                writer = csv.writer(handle)
                writer.writerow(['parameters', 'k-nn', 'rel', 'qps', 'p50', 'p95', 'p99', 'p999', 'build'])
                writer.writerow(['vector-sets(Q8, M=16, efConstruction=200, ef=40)', 0.9, 'nan', 500.0, 2, 3, 4, 5, 20.0])
                writer.writerow(['vector-sets(Q8, M=16, efConstruction=200, ef=10)', 0.5, 'nan', 900.0, 1, 1, 1, 1, 20.0])
            found = run.timed_points(path, [10, 40], 1000)
            self.assertEqual(found['insertion'], dict(seconds=20.0, vectors_per_s=50.0))
            self.assertEqual(found['points'][1], dict(ef=40, recall=0.9, queries_per_s=500.0, p50_ms=2, p95_ms=3, p99_ms=4, p999_ms=5))
            with self.assertRaisesRegex(RuntimeError, r'names ef \[10, 40\]'):
                run.timed_points(path, [10], 1000)

    def test_a_harness_that_never_ends_is_killed_with_its_worker(self):
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / 'slow.py').write_text('import os, time\nif os.fork():\n    print(os.getpid(), flush=True)\ntime.sleep(600)\n')
            args = types.SimpleNamespace(client_cpus=str(min(os.sched_getaffinity(0))), port=18439, build_timeout=1)
            with self.assertRaisesRegex(TimeoutError, 'slow.py did not finish within 1 s'):
                run.command(args, folder, Path(folder) / 'log', 'slow.py')
            with self.assertRaises(ProcessLookupError):
                for _ in range(200):
                    os.killpg(int((Path(folder) / 'log').read_text()), 0)
                    threading.Event().wait(0.02)


class RunTests(unittest.TestCase):
    def setUp(self):
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        self.root = Path(holder.name)
        self.stopped, self.attempts, self.broken = [], [], None

    def archive(self, args, summary):
        name = 'ann-benchmarks-' + 'a' * 40
        with tarfile.open(self.root / 'source.tar', 'w') as target:
            for path in ('ann_benchmarks/algorithms/base/module.py', 'results/old.png'):
                target.addfile(tarfile.TarInfo(name + '/' + path))
        harness = run.unpack(self.root / 'source.tar', 'a' * 40, args.out / 'harness')
        return harness, {dataset: dict(rows=1000, dim=20) for dataset in args.datasets}, []

    def command(self, args, harness, log, *argv):
        self.attempts.append(argv)
        if argv[0] == 'data_export.py':
            Path(argv[2]).write_text('parameters,k-nn,qps,p50,p95,p99,p999,build\n' + ''.join('x(ef=%d),1,2,3,4,5,6,7\n' % ef for ef in args.ef))
            return ['export'], 0
        config = json.loads((harness / 'ann_benchmarks/algorithms/vector_sets/config.yml').read_text())
        name = config['float']['angular'][0]['name']
        log.write_text('Trying to instantiate x\nBuilt index in 12.5\n2026-12-31 15:00:00,000 - annb - INFO - Terminating\n')
        if len(self.attempts) == 1:
            log.write_text('')
        elif name == self.broken:
            log.write_text('Trying to instantiate x\nTraceback: the worker died\n')
        else:
            for path in run.result_files(harness, args.datasets[0], config, args.ef).values():
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('result')
        return ['harness'], 0

    def measure(self, *extra):
        server = types.SimpleNamespace(stop=lambda: self.stopped.append(1))
        figures = iter(range(1000))
        fakes = dict(prepare=self.archive, command=self.command, start=lambda args, engine, folder: server,
                     memory=lambda given: dict(rss_bytes=1000 * next(figures), used_memory=0, cgroup={'memory.peak': 5}),
                     described=lambda given, config, shape: dict(version='1'),
                     verified_points=lambda *given: [dict(ef=10, recall=1.0, independent_recall=1.0)])
        with mock.patch.multiple(run, **fakes), mock.patch.object(run.signal, 'signal'), contextlib.redirect_stderr(io.StringIO()) as errors:
            code = run.main(GIVEN + ['--out', str(self.root / 'out'), '--ef', '10,20', *extra])
        return code, json.loads((self.root / 'out/summary.json').read_text()), errors.getvalue()

    def test_a_timed_run_keeps_the_raw_results_and_starts_an_idle_harness_again(self):
        code, summary, _ = self.measure('--datasets', 'glove-100-angular', '--quantisations', 'Q8', '--repetitions', '1')
        self.assertEqual((code, summary['exit_code'], summary['timed'], summary['exclusions']), (0, 0, True, []))
        self.assertEqual([row['harness_starts'] for row in summary['rows']], [2, 1])
        self.assertEqual(summary['rows'][0]['bytes_per_vector'], dict(resident=1.0, used_memory=0.0))
        self.assertEqual(summary['rows'][0]['insertion'], dict(seconds=7.0, vectors_per_s=1000 / 7))
        self.assertEqual(len(summary['rows'][1]['raw']), 2)
        report = {(row['case'], row['quantity']): row['values'] for row in paired.ann('ann-benchmarks', 'vector-sets', [summary])}
        self.assertEqual(report[('glove-100-angular Q8 at recall 0.95', 'throughput')]['redis']['median'], 2)
        self.assertEqual(report[('glove-100-angular Q8', 'build')]['eski']['median'], 7)
        self.assertTrue(all((self.root / 'out' / path).is_file() for row in summary['rows'] for path in row['raw']))
        self.assertFalse(list((self.root / 'out').rglob('old.png')) + list((self.root / 'out').glob('harness')))

    def test_a_failed_case_is_excluded_with_its_reason_and_the_others_run(self):
        self.broken = 'redis-q8'
        code, summary, errors = self.measure('--datasets', 'glove-100-angular', '--quantisations', 'Q8,BIN', '--repetitions', '1')
        self.assertEqual((code, summary['exit_code'], len(summary['rows']), len(self.stopped)), (1, 1, 3, 4))
        self.assertEqual([(row['engine'], row['quantisation']) for row in summary['exclusions']], [('redis', 'Q8')])
        self.assertIn('left no result for ef [10, 20]: Trying to instantiate x\nTraceback: the worker died', summary['exclusions'][0]['reason'])
        self.assertIn('excluded: glove-100-angular Q8 redis repetition 1', errors)
        [lost] = [row for row in paired.ann('ann-benchmarks', 'vector-sets', [summary]) if row['case'] == 'glove-100-angular Q8 at recall 0.9']
        self.assertEqual((lost['values']['redis']['valid'], lost['values']['redis']['reasons']), (0, [summary['exclusions'][0]['reason']]))

    def test_verification_writes_no_time_and_keeps_no_timed_file(self):
        code, summary, _ = self.measure('--verify-only', '--repetitions', '4')
        self.assertEqual((code, summary['timed'], len(summary['rows']), summary['runs']), (0, False, 6, 1))
        self.assertFalse(keys_of(summary) & TIMES)
        self.assertFalse(any(argv[0] == 'data_export.py' for argv in self.attempts))
        self.assertFalse(list((self.root / 'out').rglob('*.hdf5')) + list((self.root / 'out').rglob('*.csv')))
        logs = [path.read_text() for path in (self.root / 'out').rglob('harness.log')]
        self.assertEqual(logs, ['Trying to instantiate x\n'] * 6)


class PlanTests(unittest.TestCase):
    def plan(self, profile):
        context = dict(profile=profile, out='/srv/run', binaries={key: '/srv/bin/' + key for key in baseline.BINARY_KEYS}, server_cpus='1', client_cpus='2-5',
                       control_cpus='6', ports=[17840, 17879], images={key: 'image-' + key for key in baseline.IMAGE_KEYS},
                       limits=dict(server_memory='8g', client_memory='2g', maxmemory=1 << 30), python=['python3'], seeds=dict(first=1, count=2, steps=3))
        return next(row for row in baseline.steps(context) if row['name'] == baseline.ANN_STEP)

    def options(self, profile):
        command = self.plan(profile)['command']
        driver = command[command.index('--') + 1:]
        self.assertEqual(driver[:3], [baseline.ANN_PYTHON, '-IB', baseline.ANN_DRIVER])
        return run.parse(driver[3:])

    def test_the_step_measures_in_a_full_run_and_only_verifies_in_a_rehearsal(self):
        full, rehearsal = self.options('full'), self.options('rehearsal')
        self.assertEqual((full.verify_only, full.runs, full.repetitions, full.image, full.server_memory), (False, 3, 2, 'image-redis-search', '8g'))
        self.assertTrue(rehearsal.verify_only)
        self.assertEqual(set(full.datasets), set(run.read_pins()['datasets']))
        self.assertEqual(sum(full.ef), baseline.ANN_EF_TOTAL)
        self.assertEqual(len(full.quantisations) * len(run.ENGINES), baseline.ANN_CASES)
        self.assertGreater(self.plan('full')['estimate_seconds'], 3600)
        self.assertLess(self.plan('rehearsal')['estimate_seconds'], 120)

    def test_the_plan_downloads_exactly_the_pinned_files_where_the_driver_looks(self):
        pins = run.read_pins()
        rows = {row['path']: row for row in baseline.DOWNLOADS if baseline.ANN_STEP in row['steps']}
        wanted = [pins['harness'], *pins['datasets'].values()]
        self.assertEqual({path: (row['url'], row['sha256']) for path, row in rows.items()},
                         {'.build/downloads/' + row['local']: (row['url'], row['sha256']) for row in wanted})
        self.assertEqual(run.DOWNLOADS, HERE.parent / '.build/downloads')


@unittest.skipUnless(importable('numpy', 'h5py'), 'needs the locked environment of bench/ann/requirements.txt')
class DatasetTests(unittest.TestCase):
    def test_the_generated_dataset_is_the_same_every_time_and_holds_its_exact_neighbours(self):
        import h5py
        with tempfile.TemporaryDirectory() as folder:
            paths = [Path(folder) / name for name in ('one.hdf5', 'two.hdf5')]
            exact = [run.synthetic(path) for path in paths]
            self.assertEqual(paths[0].read_bytes(), paths[1].read_bytes())
            self.assertEqual(exact[0], exact[1])
            with h5py.File(paths[0]) as source:
                self.assertEqual({name: source[name].shape for name in source},
                                 dict(train=(2000, 20), test=(50, 20), neighbors=(50, 100), distances=(50, 100)))
                self.assertEqual(source.attrs['distance'], 'angular')
                self.assertEqual(run.independent_recall(source['neighbors'][:, :run.K].tolist(), exact[0]), 1.0)


if __name__ == '__main__':
    unittest.main()
