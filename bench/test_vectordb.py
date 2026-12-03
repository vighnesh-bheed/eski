import array
import contextlib
import hashlib
import importlib.util
import io
import itertools
import json
import socket
import struct
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.dont_write_bytecode = True


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


compare = load('eski_vectordb_compare', HERE / 'vectordb/compare.py')
dataset, clients, reference_run = compare.dataset, compare.clients, compare.reference_run
prepare = load('eski_vectordb_prepare', HERE / 'vectordb/prepare.py')
baseline = load('eski_vectordb_baseline', HERE / 'baseline.py')
improve = load('eski_vectordb_improve', ROOT / 'tools/improve_report.py')
rented = load('eski_vectordb_rented', ROOT / 'tools/rented_run.py')
STEP = baseline.VECTORDB_STEP


def message(kind, body):
    return kind + struct.pack('!i', len(body) + 4) + body


def data_row(*values):
    return message(b'D', struct.pack('!h', len(values)) + b''.join(struct.pack('!i', len(value)) + value for value in values))


def pending(sock):
    sock.setblocking(False)
    found = b''
    try:
        while True:
            chunk = sock.recv(1 << 20)
            if not chunk:
                break
            found += chunk
    except BlockingIOError:
        pass
    finally:
        sock.setblocking(True)
    return found


def context(profile='rehearsal', **changes):
    value = dict(profile=profile, out='/srv/run/run-1', binaries={key: '/srv/run/bin/' + key for key in baseline.BINARY_KEYS},
                 server_cpus='1', client_cpus='2-5', control_cpus='6', ports=[17840, 17879],
                 images={key: 'sha256:' + '%064x' % index for index, key in enumerate(baseline.IMAGE_KEYS, 1)},
                 limits=dict(server_memory='8g', client_memory='2g', maxmemory=6442450944), python=[sys.executable, '-IB'],
                 seeds=dict(first=8, count=256, steps=128))
    value.update(changes)
    return value


def filled_pins():
    pins = json.loads((HERE / 'vectordb/pins.json').read_text())
    for index, entry in enumerate(pins['images'].values(), 1):
        entry['digest'] = 'sha256:' + ('%x' % index) * 64
    pins['dataset'].update(revision='a' * 40, files=[dict(path='data/train-00000-of-00026.parquet', local='dbpedia-openai-1536-00.parquet',
                                                          bytes=10, sha256='b' * 64, rows=5)])
    return pins


class Truth:
    def __init__(self, k, count, relevant):
        self.k, self.count, self.relevant = k, count, relevant


def sweep_point(ef, level, recall, rate, valid=True):
    return dict(ef=ef, connections=level, requests=100, expected_requests=100, errors=0, error_examples=[], problems=[], valid=valid, recall=recall,
                hits=int(recall * 1000), seconds=1.0, successful_requests_per_s=rate, latency_us=dict(p50=1e6 / rate, p99=2e6 / rate),
                client_cpu_seconds=0.1, client_cpus=level, client_utilization_pct=10.0, client_limited=False, client_cpu_us_per_request=10.0)


CURVES = {'eski-ft': {16: (0.96, 1000.0), 64: (0.995, 400.0)}, 'eski-vset': {16: (0.90, 1500.0), 64: (0.97, 800.0)},
          'redis-search-ft': {16: (0.95, 900.0), 64: (0.99, 450.0)}, 'redis-search-vset': {16: (0.93, 1200.0), 64: (0.985, 600.0)},
          'qdrant': {16: (0.97, 2000.0), 64: (0.98, 1000.0)}, 'pgvector': {16: (0.80, 500.0), 64: (0.95, 200.0)}}


def case_rows(targets, repetitions=2, broken=()):
    rows = []
    for rep in range(1, repetitions + 1):
        for target in targets:
            row = dict(rep=rep, target=target, gate=dict(met=True), build=dict(seconds=100.0 + rep, load_seconds=20.0, index_seconds=80.0 + rep),
                       memory_empty=dict(working_set=1000, resident=500), memory_built=dict(working_set=1000 + 1000 * (8000 + len(target)), peak=10 ** 7),
                       memory_served=dict(resident=500 + 1000 * (9000 + len(target))), disk=dict(bytes=0), exact=dict(recall=1.0),
                       sweep=[sweep_point(ef, level, CURVES[target][ef][0], CURVES[target][ef][1] / level * (1 + 0.01 * rep)) for ef in (16, 64)
                              for level in (1, 2)])
            if (target, rep) in broken:
                row['error'] = 'RuntimeError: the container exited'
            rows.append(row)
    return rows


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value if isinstance(value, str) else json.dumps(value))


def importable(*names):
    return all(importlib.util.find_spec(name) is not None for name in names)


class DatasetTests(unittest.TestCase):
    def test_recall_counts_ties_within_the_tolerance(self):
        ids = [5, 3, 9, 1, 7, 2, 8, 4, 6, 0, 11, 12]
        distances = [0.1, 0.2, 0.2, 0.3, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.8 + dataset.TIE / 2, 0.81]
        wanted = dataset.relevant(ids, distances, 10)
        self.assertEqual(wanted, frozenset(ids[:11]))
        self.assertEqual(dataset.hits([5, 3, 9, 1, 7, 2, 8, 4, 6, 11], wanted, 10), 10)
        self.assertEqual(dataset.hits([5, 3, 9, 1, 7, 2, 8, 4, 6, 12], wanted, 10), 9)
        self.assertEqual(dataset.hits([12, 13, 14], wanted, 10), 0)
        with self.assertRaises(ValueError):
            dataset.relevant(ids[:5], distances[:5], 10)

    def test_a_reply_may_be_short_but_holds_only_distinct_known_ids(self):
        self.assertEqual(dataset.check_ids(list(range(10)), 10, 10), list(range(10)))
        self.assertEqual(dataset.check_ids(list(range(9)), 10, 10), list(range(9)))
        self.assertEqual(dataset.check_ids([], 10, 10), [])
        for bad in ([0] * 10, [3, 3], list(range(1, 11)), [True] + list(range(1, 10)), None, list(range(11)), [[1]]):
            with self.assertRaises(ValueError):
                dataset.check_ids(bad, 10, 10)

    def test_the_split_spreads_the_queries_and_keeps_the_rest_in_order(self):
        positions = dataset.query_positions(101000, 1000)
        self.assertEqual(len(set(positions)), 1000)
        self.assertEqual(positions[:3], [50, 151, 252])
        self.assertTrue(all(0 <= position < 101000 for position in positions))
        self.assertEqual(dataset.query_positions(7, 7), list(range(7)))
        with self.assertRaises(ValueError):
            dataset.query_positions(5, 6)

    def test_the_pins_name_what_is_missing_and_a_filled_file_gives_downloads(self):
        filled = filled_pins()
        self.assertEqual(dataset.missing_pins(filled), [])
        self.assertTrue(all(dataset.image_reference(entry).startswith(entry['repository'] + ':' + entry['tag'] + '@sha256:')
                            for entry in filled['images'].values()))
        empty = json.loads(json.dumps(filled))
        empty['images']['qdrant']['digest'] = ''
        empty['dataset']['files'][0]['sha256'] = 'x'
        missing = dataset.missing_pins(empty)
        self.assertEqual(len(missing), 2)
        self.assertIn('qdrant', missing[0])
        self.assertEqual(dataset.download_rows(empty), [])
        module = types.ModuleType('plan')
        module.DOWNLOADS = tuple(dataset.download_rows(filled))
        checked = rented.plan_downloads(module, [STEP])
        self.assertEqual(checked[0]['url'], 'https://huggingface.co/datasets/KShivendu/dbpedia-entities-openai-1M/resolve/%s/data/train-00000-of-00026.parquet'
                         % ('a' * 40))
        self.assertEqual(checked[0]['path'], '.build/downloads/dbpedia-openai-1536-00.parquet')

    def test_the_shipped_pins_fit_the_plan(self):
        pins = dataset.read_pins()
        source = pins['dataset']
        self.assertEqual(source['dim'], baseline.VECTORDB_DIM)
        self.assertEqual(sorted(pins['images']), ['pgvector', 'qdrant'])
        for profile in ('full', 'rehearsal'):
            sizes = baseline.SIZES[profile]
            self.assertIn(sizes['vdb_vectors'], source['subsets'])
            self.assertLessEqual(sizes['vdb_queries'], source['queries'])
            self.assertLessEqual(max(source['subsets']), source['base'])
            self.assertGreaterEqual(min(int(value) for value in sizes['vdb_ef'].split(',')), compare.K)

    def test_a_prepared_folder_is_read_and_checked(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            pins = filled_pins()
            pins['dataset'].update(name='tiny', dim=2, base=4, queries=2, subsets=[4])
            place = root / 'tiny'
            place.mkdir()
            base = array.array('f', [1.0, 0.0, 0.0, 1.0, 0.7, 0.7, -1.0, 0.0])
            queries = array.array('f', [1.0, 0.1, 0.0, -1.0])
            ids = array.array('i', [0, 2, 1, 3] + [3, 1, 2, 0])
            distances = array.array('f', [0.005, 0.22, 0.9, 1.99] + [0.0, 1.0, 1.7, 1.0])
            (place / 'base.f32').write_bytes(base.tobytes())
            (place / 'queries.f32').write_bytes(queries.tobytes())
            (place / 'truth-4-ids.i32').write_bytes(ids.tobytes())
            (place / 'truth-4-distances.f32').write_bytes(distances.tobytes())
            files = {path.name: dict(bytes=path.stat().st_size, sha256=hashlib.sha256(path.read_bytes()).hexdigest()) for path in place.iterdir()}
            manifest = dict(schema=dataset.MANIFEST_SCHEMA, source=pins['dataset'], name='tiny', dim=2, metric='cosine', base=4, queries=2, depth=4,
                            subsets={'4': dict(ids='truth-4-ids.i32', distances='truth-4-distances.f32')}, files=files)
            (place / 'manifest.json').write_text(json.dumps(manifest))
            data = dataset.Dataset(root, pins, 4, 2, 1)
            self.assertEqual(data.vector(2), struct.pack('<2f', 0.7, 0.7))
            self.assertEqual(data.query(1), struct.pack('<2f', 0.0, -1.0))
            self.assertEqual(data.relevant, [frozenset({0}), frozenset({3})])
            self.assertEqual(dataset.prepared_problems(root, pins), [])
            with self.assertRaises(ValueError):
                dataset.Dataset(root, pins, 3, 2, 1)
            (place / 'base.f32').write_bytes(base.tobytes()[:-4] + b'\x00\x00\x80\x3f')
            self.assertIn('does not match its sha256', ' '.join(dataset.prepared_problems(root, pins)))
            other = json.loads(json.dumps(pins))
            other['dataset']['revision'] = 'c' * 40
            self.assertIn('other pins', ' '.join(dataset.prepared_problems(root, other, verify=False)))


@unittest.skipUnless(importable('numpy', 'pyarrow'), 'needs the locked environment of bench/vectordb/requirements.txt')
class PrepareTests(unittest.TestCase):
    def test_preparing_twice_writes_the_same_manifest(self):
        import pyarrow
        import pyarrow.parquet
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            downloads = root / 'downloads'
            downloads.mkdir()
            rows = [[float((7 * index + 3 * part) % 11 - 5) for part in range(4)] for index in range(dataset.DEPTH + 2)]
            source = downloads / 'tiny-00.parquet'
            pyarrow.parquet.write_table(pyarrow.table({'openai': pyarrow.array(rows, type=pyarrow.list_(pyarrow.float32()))}), source)
            pins = filled_pins()
            pins['dataset'].update(name='tiny', dim=4, base=dataset.DEPTH, queries=2, subsets=[dataset.DEPTH],
                                   files=[dict(path='data/train-00000-of-00001.parquet', local=source.name, bytes=source.stat().st_size,
                                               sha256=dataset.sha256_file(source))])
            (root / 'pins.json').write_text(json.dumps(pins))
            args = types.SimpleNamespace(pins=root / 'pins.json', root=root / 'prepared', downloads=downloads)
            ticks = (1000.0 + 10.0 * step * step for step in itertools.count())
            manifests = []
            with mock.patch.object(prepare.time, 'time', side_effect=lambda: next(ticks)), contextlib.redirect_stdout(io.StringIO()):
                for _ in range(2):
                    self.assertEqual(prepare.build(args), 0)
                    manifests.append((root / 'prepared/tiny/manifest.json').read_bytes())
            self.assertEqual(manifests[0], manifests[1])
            self.assertEqual(dataset.prepared_problems(root / 'prepared', pins), [])
            data = dataset.Dataset(root / 'prepared', pins, dataset.DEPTH, 2, 10)
            self.assertEqual(len(data.relevant), 2)
            self.assertTrue(all(len(wanted) >= 10 for wanted in data.relevant))


class ClientTests(unittest.TestCase):
    def test_float32_text_round_trips_exactly(self):
        values = [0.1, -1e-8, 3.0e38, 1.17549435e-38, -0.0123456789, 1 / 3, 1e-45]
        blob = struct.pack('<%df' % len(values), *values)
        text = clients.vector_text(blob)
        self.assertEqual(struct.pack('<%df' % len(values), *[float(part) for part in text.split(',')]), blob)

    def test_pgvector_binary_forms(self):
        blob = struct.pack('<2f', 1.0, -2.0)
        self.assertEqual(clients.pg_vector(blob), struct.pack('>hh2f', 2, 0, 1.0, -2.0))
        chunks = clients.copy_chunks(3, lambda index: struct.pack('<2f', index, -index), rows_per_message=2)
        self.assertEqual(len(chunks), 3)
        data = b''.join(chunks)
        self.assertTrue(data.startswith(b'PGCOPY\n\xff\r\n\x00' + b'\x00' * 8))
        self.assertTrue(data.endswith(b'\xff\xff'))
        offset = 19
        for index in range(3):
            fields, size, identity, length, dim, unused, first, second = struct.unpack_from('>hiiihhff', data, offset)
            self.assertEqual((fields, size, identity, length, dim, unused, first, second), (2, 4, index, 12, 2, 0, index, -index))
            offset += 2 + 4 + 4 + 4 + 12
        self.assertEqual(offset + 2, len(data))
        bound = clients.pg_bound(b'q', clients.pg_vector(blob))
        self.assertEqual(bound[:1], b'B')
        length = struct.unpack_from('!i', bound, 1)[0]
        body = bound[5:1 + length]
        self.assertEqual(body[:3], b'\x00q\x00')
        self.assertEqual(struct.unpack_from('!hhhi', body, 3), (1, 1, 1, 12))
        self.assertEqual(body[13:25], clients.pg_vector(blob))
        self.assertEqual(body[25:], struct.pack('!hh', 1, 0))
        self.assertEqual(bound[1 + length:], b'E\x00\x00\x00\x09\x00\x00\x00\x00\x00' + b'S\x00\x00\x00\x04')

    def test_replies_become_ids(self):
        self.assertEqual(clients.ft_ids([2, b'v:3', [b'd', b'0.1'], b'v:17', [b'd', b'0.2']]), [3, 17])
        for bad in ([b'v:3'], [1, b'w:3', []], [1, b'v:x', []], 'OK'):
            with self.assertRaises(ValueError):
                clients.ft_ids(bad)
        self.assertEqual(clients.vsim_ids([b'3', b'14']), [3, 14])
        with self.assertRaises(ValueError):
            clients.vsim_ids([b'3', b'e1'])
        query = b'{"result":{"points":[{"id":4,"version":0,"score":0.9},{"id":2,"version":1,"score":0.8}]},"status":"ok","time":0.001}'
        self.assertEqual(clients.qdrant_ids(query), [4, 2])
        self.assertEqual(clients.qdrant_ids(b'{"result":[{"id":1,"version":0,"score":0.5}],"status":"ok","time":0.0}'), [1])
        for bad in (b'{"status":{"error":"Not found: Collection `vdb` doesn\'t exist!"},"time":0.0}', b'{"result":{"points":[{"id":"a"}]},"status":"ok"}'):
            with self.assertRaises(ValueError):
                clients.qdrant_ids(bad)
        text = '# HELP memory_resident_bytes resident\n# TYPE memory_resident_bytes gauge\nmemory_resident_bytes 1234\nmemory_active_bytes 5e3\napp_info{a="b"} 1\n'
        self.assertEqual(clients.metrics_memory(text), {'memory_resident_bytes': 1234.0, 'memory_active_bytes': 5000.0})

    def test_http_reads_sized_and_chunked_bodies_on_one_connection(self):
        left, right = socket.socketpair()
        try:
            connection = clients.Http(sock=left)
            right.sendall(b'HTTP/1.1 200 OK\r\ncontent-length: 2\r\ncontent-type: application/json\r\n\r\n{}'
                          b'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n{"a"\r\n3\r\n:1}\r\n0\r\n\r\n'
                          b'HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\nnot found')
            self.assertEqual(connection.send(clients.http_request(b'GET', b'/x')), (200, b'{}'))
            self.assertEqual(connection.response(), (200, b'{"a":1}'))
            with self.assertRaises(RuntimeError):
                connection.call(b'PUT', b'/y', dict(a=1))
            sent = pending(right)
            self.assertTrue(sent.startswith(b'GET /x HTTP/1.1\r\nHost: 127.0.0.1\r\n'))
            self.assertIn(b'Content-Length: 0\r\n\r\nPUT /y HTTP/1.1\r\n', sent)
            self.assertTrue(sent.endswith(b'Content-Length: 7\r\n\r\n{"a":1}'))
        finally:
            left.close()
            right.close()

    def test_postgres_startup_queries_copy_and_errors(self):
        left, right = socket.socketpair()
        try:
            right.sendall(message(b'R', struct.pack('!i', 0)) + message(b'S', b'server_version\x0018.1\x00') + message(b'K', struct.pack('!ii', 1, 2))
                          + message(b'Z', b'I'))
            connection = clients.Postgres(sock=left)
            startup = pending(right)
            self.assertEqual(struct.unpack_from('!ii', startup, 0), (len(startup), 196608))
            self.assertIn(b'user\x00postgres\x00database\x00postgres\x00\x00', startup)
            self.assertEqual(connection.parameters['server_version'], '18.1')
            right.sendall(message(b'1', b'') + message(b'Z', b'I') + message(b'2', b'') + data_row(b'42') + data_row(b'7')
                          + message(b'C', b'SELECT 2\x00') + message(b'Z', b'I'))
            connection.prepare(compare.STATEMENT, compare.QUERY_SQL)
            request = clients.pg_bound(compare.STATEMENT, clients.pg_vector(struct.pack('<2f', 0.5, 0.25)))
            self.assertEqual(compare.PgClient(0).ask(connection, request), [42, 7])
            sent = pending(right)
            self.assertTrue(sent.startswith(b'P'))
            self.assertIn(b'q\x00' + compare.QUERY_SQL.encode() + b'\x00\x00\x00S\x00\x00\x00\x04', sent)
            self.assertTrue(sent.endswith(request))
            right.sendall(message(b'E', b'SERROR\x00C42P01\x00Mrelation "items" does not exist\x00\x00') + message(b'Z', b'I'))
            with self.assertRaises(clients.PgError) as caught:
                connection.simple('SELECT 1 FROM items')
            self.assertIn('42P01', str(caught.exception))
            right.sendall(message(b'N', b'SNOTICE\x00C00000\x00Mhnsw graph no longer fits into maintenance_work_mem\x00\x00')
                          + message(b'C', b'CREATE INDEX\x00') + message(b'Z', b'I'))
            self.assertEqual(connection.simple('CREATE INDEX x ON items'), [])
            self.assertTrue(any('maintenance_work_mem' in notice for notice in connection.notices))
            pending(right)
            right.sendall(message(b'G', struct.pack('!bhhh', 1, 2, 1, 1)) + message(b'C', b'COPY 3\x00') + message(b'Z', b'I'))
            connection.copy_in('COPY items FROM STDIN (FORMAT binary)', [b'abc', b'de'])
            sent = pending(right)
            self.assertTrue(sent.startswith(b'Q'))
            self.assertTrue(sent.endswith(message(b'd', b'abc') + message(b'd', b'de') + message(b'c', b'')))
        finally:
            left.close()
            right.close()

    def test_postgres_refuses_a_password_request(self):
        left, right = socket.socketpair()
        try:
            right.sendall(message(b'R', struct.pack('!i', 10) + b'SCRAM-SHA-256\x00\x00'))
            with self.assertRaises(clients.PgError):
                clients.Postgres(sock=left)
        finally:
            right.close()


class SweepTests(unittest.TestCase):
    def points(self, rows):
        return [dict(ef=ef, connections=1, recall=recall, valid=valid, client_limited=0, throughput=dict(median=rate, spread=0.0, valid=1, planned=1),
                     p50=dict(median=10.0), p99=dict(median=20.0)) for ef, recall, rate, valid in rows]

    def test_the_operating_point_is_the_fastest_setting_that_reaches_the_target(self):
        points = self.points(((16, 0.90, 900.0, 1), (32, 0.951, 700.0, 1), (48, 0.96, 800.0, 1), (64, 0.949, 750.0, 1), (128, 0.99, 300.0, 1),
                              (256, 0.995, 150.0, 1), (512, 0.999, 9000.0, 0)))
        self.assertEqual(compare.operating_point(points, 0.95)['ef'], 48)
        self.assertEqual(compare.operating_point(points, 0.99)['ef'], 128)
        cut = compare.operating_point(points, 0.999)
        self.assertFalse(cut['reached'])
        self.assertFalse(cut['reason'].startswith(compare.UNREACHED))
        self.assertIn('up to ef 256', cut['reason'])
        self.assertIn('largest ef 512', cut['reason'])
        never = compare.operating_point(points[:-1], 0.999)
        self.assertFalse(never['reached'])
        self.assertTrue(never['reason'].startswith(compare.UNREACHED + ' 0.999 in the sweep up to ef 256'))
        self.assertEqual((never['best_recall'], never['best_ef'], never['largest_ef']), (0.995, 256, 256))
        exact = self.points(((16, 1900 / 2000, 100.0, 1), (32, (0.95 + 0.95) / 2, 90.0, 1)))
        self.assertEqual(compare.operating_point(exact, 0.95)['ef'], 16)
        none = compare.operating_point(self.points(((16, 0.99, 100.0, 0),)), 0.95)
        self.assertFalse(none['reached'])
        self.assertFalse(none['reason'].startswith(compare.UNREACHED))

    def test_scoring_counts_recall_errors_short_replies_and_the_window_of_the_workers(self):
        truth = Truth(2, 10, [frozenset({1, 2}), frozenset({3, 4})])
        with tempfile.TemporaryDirectory() as folder:
            paths = [Path(folder) / 'connection-0.json', Path(folder) / 'connection-1.json']
            paths[0].write_text(json.dumps(dict(samples=[[0, 1000, [1, 2], None], [1, 3000, [3], None]], cpu_seconds=0.5, problem=None,
                                                first_ns=10 ** 9, last_ns=10 ** 9 + 4 * 10 ** 8)))
            paths[1].write_text(json.dumps(dict(samples=[[0, 2000, [1, 1], None], [1, 4000, None, 'EOFError: closed']], cpu_seconds=0.5, problem=None,
                                                first_ns=10 ** 9 + 10 ** 8, last_ns=10 ** 9 + 5 * 10 ** 8)))
            point = compare.score(paths, [0, 0], truth, 16, 2, 4, wall=2.0)
        self.assertEqual((point['requests'], point['errors'], point['hits'], point['short_replies']), (4, 2, 3, 1))
        self.assertAlmostEqual(point['recall'], 3 / 8)
        self.assertFalse(point['valid'])
        self.assertAlmostEqual(point['seconds'], 0.5)
        self.assertEqual(point['wall_seconds'], 2.0)
        self.assertAlmostEqual(point['successful_requests_per_s'], 4.0)
        self.assertEqual(point['latency_us']['max'], 4.0)
        self.assertEqual(len(point['error_examples']), 2)
        self.assertTrue(all('distinct' in example['error'] or 'EOFError' in example['error'] for example in point['error_examples']))

    def test_a_short_reply_alone_keeps_the_setting_valid(self):
        truth = Truth(2, 10, [frozenset({1, 2})])
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'connection-0.json'
            path.write_text(json.dumps(dict(samples=[[0, 1000, [1], None], [0, 1000, [2, 1], None]], cpu_seconds=0.1, problem=None,
                                            first_ns=0, last_ns=10 ** 9)))
            point = compare.score([path], [0], truth, 16, 1, 2)
        self.assertTrue(point['valid'])
        self.assertEqual((point['errors'], point['short_replies'], point['hits']), (0, 1, 3))
        self.assertAlmostEqual(point['recall'], 3 / 4)

    def test_timed_runs_every_query_on_every_connection_once_per_pass(self):
        class Fake:
            def connect(self):
                return []

            def session(self, connection, ef):
                connection.append(ef)

            def ask(self, connection, request):
                return [request, request + 1]

            def close(self, connection):
                return None

        truth = Truth(2, 10, [frozenset({0, 1}), frozenset({2, 3}), frozenset({4, 9})])
        with tempfile.TemporaryDirectory() as folder:
            point = compare.timed(Fake(), 16, [0, 2, 4], 2, truth, 2, Path(folder) / 'point')
            files = sorted(path.name for path in (Path(folder) / 'point').iterdir())
            values = [json.loads((Path(folder) / 'point' / name).read_text()) for name in files]
        self.assertEqual(files, ['connection-0.json', 'connection-1.json'])
        self.assertEqual((point['requests'], point['expected_requests'], point['errors']), (6, 6, 0))
        self.assertAlmostEqual(point['recall'], 10 / 12)
        self.assertTrue(point['valid'])
        self.assertAlmostEqual(point['seconds'], (max(value['last_ns'] for value in values) - min(value['first_ns'] for value in values)) / 1e9)
        self.assertGreater(point['wall_seconds'], 0)


class QdrantTests(unittest.TestCase):
    def test_indexing_starts_after_the_upload_inside_the_clock(self):
        calls = []

        class FakeHttp:
            def __init__(self, port=None, timeout=None):
                self.port, self.timeout = port, timeout

            def call(self, method, path, value=None):
                calls.append((method, path, value))
                if method == b'GET':
                    return dict(status='ok', result=dict(status='green', points_count=3, indexed_vectors_count=3, segments_count=2, config=dict(x=1)))
                return dict(status='ok', result=True)

            def send(self, raw):
                calls.append((b'SEND', raw.split(b' ', 2)[1], None))
                return 200, b'{"status":"ok","result":{"status":"completed","operation_id":1}}'

            def close(self):
                return None

        args = types.SimpleNamespace(port=17840, build_timeout=5, images={})
        data = types.SimpleNamespace(count=3, dim=2, stride=8, vector=lambda index: struct.pack('<2f', index, 1.0))
        with tempfile.TemporaryDirectory() as folder, mock.patch.object(compare.clients, 'Http', FakeHttp):
            built = compare.QdrantEngine('qdrant', args, data, folder, None).build()
        methods = [call[0] for call in calls]
        self.assertEqual(methods[:2], [b'PUT', b'SEND'])
        self.assertEqual(calls[0][2]['optimizers_config']['indexing_threshold'], 0)
        switch = methods.index(b'PATCH')
        self.assertTrue(all(method == b'SEND' for method in methods[1:switch]))
        self.assertEqual(calls[switch][2], dict(optimizers_config=dict(indexing_threshold=compare.QDRANT_INDEXING_KB)))
        self.assertEqual(methods[switch + 1:], [b'GET'])
        self.assertEqual(built['detail']['config'], dict(x=1))
        self.assertGreaterEqual(built['index_seconds'], 0)
        self.assertAlmostEqual(built['seconds'], built['load_seconds'] + built['index_seconds'])

    def test_the_build_ends_once_the_counts_reach_the_vectors(self):
        class Counts:
            def call(self, method, path, value=None):
                return dict(status='ok', result=dict(status='green', points_count=4, indexed_vectors_count=4, optimizer_status='ok'))

        _, detail = compare.qdrant_ready(Counts(), 3, 2)
        self.assertEqual(detail['points_count'], 4)
        self.assertTrue(detail['note'].startswith('every vector'))


class MemoryTests(unittest.TestCase):
    def test_resident_is_the_anonymous_and_mapped_pages_of_the_cgroup_and_grows_from_empty_to_served(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            write(base / 'proc/7/cgroup', '0::/system.slice/docker-abc.scope\n')
            group = base / 'sys/fs/cgroup/system.slice/docker-abc.scope'
            write(group / 'memory.current', '5000\n')
            write(group / 'memory.peak', '9000\n')
            write(group / 'memory.max', 'max\n')
            write(group / 'memory.stat', 'anon 3000\nfile 1800\nshmem 100\nfile_mapped 700\nactive_file 600\ninactive_file 500\nkernel 200\n')
            with mock.patch.object(compare, 'Path', lambda text: base / text.lstrip('/')):
                found = compare.cgroup_figures(7)
        self.assertEqual((found['resident'], found['working_set'], found['peak'], found['memory.max']), (3700, 4500, 9000, 'max'))
        row = dict(memory_empty=dict(resident=1000, working_set=1000), memory_built=dict(resident=2000, working_set=900000),
                   memory_served=dict(resident=601000, working_set=950000))
        self.assertEqual(compare.memory_per_vector(row, 100), 6000.0)
        self.assertIsNone(compare.memory_per_vector(dict(row, memory_served=dict(working_set=950000)), 100))


class CellTests(unittest.TestCase):
    def ranked(self, targets, broken=()):
        rows = case_rows(targets, broken=broken)
        result = compare.aggregate(rows, targets, [16, 64], [1, 2], 1000)
        found = compare.cells(result, [1, 2])
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name) / 'run-1'
        write(root / ('%s/rep-01/run/summary.json' % STEP), dict(schema=compare.SCHEMA, exit_code=0, rows=rows, cells=found))
        write(root / 'summary.json', dict(stages={STEP: dict(kind='baseline', area='vector-databases', exit_code=0)}, plan=dict(profile='full')))
        report = improve.rank(improve.Source(root))
        return result, found, {row['case']: row for row in report['comparisons'] if row['step'] == STEP}, report

    def test_every_eski_interface_gets_build_memory_and_recall_matched_rows(self):
        result, found, rows, report = self.ranked(list(compare.TARGETS))
        self.assertEqual(len(found), 2 * (2 + 2 * 2 * 2))
        self.assertEqual(len(rows), len(found))
        self.assertNotIn(STEP, report['timed_steps_without_comparison'])
        fast = rows['search index HNSW, throughput at recall 0.95, 1 connection']
        self.assertEqual((fast['best'], fast['quantity'], fast['unit']), ('qdrant', 'throughput', 'requests/s'))
        self.assertAlmostEqual(fast['ratio'], 1015 / 2030)
        self.assertAlmostEqual(fast['loss'], 2030 / 1015)
        strict = rows['search index HNSW, throughput at recall 0.99, 2 connections']
        self.assertEqual(strict['best'], 'redis-search-ft')
        self.assertAlmostEqual(strict['ratio'], 400 / 450)
        missing = rows['vector set, throughput at recall 0.99, 1 connection']
        self.assertEqual(missing['loss'], float('inf'))
        self.assertTrue(any(note.startswith('Eski: never reached recall 0.99') for note in missing['missing']))
        build = rows['search index HNSW, build until queryable']
        self.assertEqual((build['quantity'], build['higher_is_better'], build['eski_value']), ('seconds', False, 101.5))
        memory = rows['vector set, memory per vector while serving, anonymous plus mapped pages']
        self.assertEqual(memory['eski_value'], 9009.0)
        self.assertEqual(memory['best'], 'qdrant')
        self.assertEqual(result['eski-vset']['built_working_set_per_vector']['median'], 8009.0)
        self.assertEqual(result['qdrant']['operating']['0.99']['1']['best_ef'], 64)

    def test_a_target_only_eski_reaches_is_a_lead_and_one_nobody_reaches_is_level(self):
        targets = [target for target in compare.TARGETS if target != 'redis-search-ft']
        _, _, rows, report = self.ranked(targets)
        lead = rows['search index HNSW, throughput at recall 0.99, 1 connection']
        self.assertEqual((lead['loss'], lead['ratio'], lead['best']), (0.0, None, None))
        self.assertTrue(any(note.endswith('a lead') for note in lead['missing']))
        level = rows['vector set, p99 at the recall 0.99 operating point, 2 connections']
        self.assertEqual(level['loss'], 1.0)
        self.assertIn('no engine reached recall 0.99 in its sweep', level['missing'])
        self.assertEqual(report['comparisons'][-1]['loss'], 0.0)
        json.dumps(improve.portable(report), allow_nan=False)

    def test_a_competitor_without_any_sweep_blocks_a_lead(self):
        targets = [target for target in compare.TARGETS if target != 'redis-search-ft']
        _, _, rows, _ = self.ranked(targets, broken=(('pgvector', 1), ('pgvector', 2)))
        for case in ('search index HNSW, throughput at recall 0.99, 1 connection', 'search index HNSW, p99 at the recall 0.99 operating point, 1 connection'):
            row = rows[case]
            self.assertEqual(row['loss'], float('inf'), case)
            self.assertIsNone(row['best'])
            self.assertFalse(any(note.endswith('a lead') for note in row['missing']), case)
            self.assertTrue(any('pgvector' in note and 'the container exited' in note for note in row['missing']), row['missing'])

    def test_a_failed_repetition_is_left_out_and_named(self):
        result, _, rows, _ = self.ranked(list(compare.TARGETS), broken=(('pgvector', 2), ('eski-vset', 1), ('eski-vset', 2)))
        self.assertEqual((result['pgvector']['build']['valid'], result['pgvector']['build']['planned']), (1, 2))
        self.assertEqual(len(result['eski-vset']['failed']), 2)
        build = rows['vector set, build until queryable']
        self.assertEqual(build['loss'], float('inf'))
        self.assertTrue(any('the container exited' in note for note in build['missing']))


class PlanTests(unittest.TestCase):
    def test_the_step_is_planned_in_every_profile_with_its_images(self):
        for profile in baseline.PROFILES:
            rows = {row['name']: row for row in baseline.steps(context(profile))}
            row = rows[STEP]
            self.assertEqual(row['area'], 'vector-databases')
            self.assertEqual(row['needs'], ['redis-search', 'qdrant', 'pgvector'])
            text = ' '.join(row['command'])
            for key in ('redis-search', 'qdrant', 'pgvector'):
                self.assertIn('%s=%s' % (key, context(profile)['images'][key]), text)
            self.assertIn(baseline.VECTORDB_DRIVER, row['command'])
            self.assertEqual(row['method_version'], baseline.METHOD_VERSIONS[STEP])
            sizes = baseline.profile_sizes(profile, baseline.match_reference() if profile == 'match' else None)
            self.assertEqual(row['command'][row['command'].index('--build-timeout') + 1], str(sizes['vdb_build_timeout']))
            self.assertLess(sizes['vdb_build_timeout'], row['timeout'])
            self.assertLessEqual(max(int(value) for value in sizes['vdb_ef'].split(',')), compare.PG_MAX_EF)
            self.assertEqual(row['estimate_seconds'], int(baseline.vectordb_estimate(sizes, baseline.VECTORDB_ENGINES)))
            self.assertGreaterEqual(row['timeout'], 6 * row['estimate_seconds'])
        full = {row['name']: row for row in baseline.steps(context('full'))}[STEP]['estimate_seconds']
        rehearsal = {row['name']: row for row in baseline.steps(context('rehearsal'))}[STEP]['estimate_seconds']
        self.assertTrue(3600 <= full <= 9000, full)
        self.assertLess(rehearsal, 600)
        self.assertLess(baseline.vectordb_estimate(baseline.SIZES['full'], baseline.VECTORDB_ESKI_ENGINES), full)

    def test_a_reference_that_holds_the_step_leaves_eski_alone_to_measure(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / 'run-ref'
            rows = [dict(target=target, sweep=[sweep_point(16, 1, 0.97, 1000.0)]) for target in compare.TARGETS]
            write(root / ('%s/rep-01/run/summary.json' % STEP), dict(schema=compare.SCHEMA, exit_code=0, rows=rows, vectors=100000))
            write(root / 'summary.json', dict(stages={STEP: dict(kind='baseline', exit_code=0, method_version=baseline.METHOD_VERSIONS[STEP])},
                                              plan=dict(profile='full')))
            holding = reference_run.step_holding(reference_run.opened(root), STEP, baseline.METHOD_VERSIONS[STEP])
            self.assertTrue(holding['usable'], holding)
            planned = {row['name']: row for row in baseline.steps(context('full', reference=str(root)))}[STEP]
            self.assertEqual(planned['competitors']['source'], 'reference')
            self.assertEqual(planned['command'][planned['command'].index('--reference-run') + 1], str(root))
            alone = {row['name']: row for row in baseline.steps(context('full'))}[STEP]
            self.assertLess(planned['estimate_seconds'], alone['estimate_seconds'])
            summary = dict(vectors=100000)
            args = types.SimpleNamespace(reference_run=root, reference_step=STEP)
            self.assertEqual(compare.timed_targets(args, summary, list(compare.TARGETS)), list(compare.ESKI_TARGETS))
            self.assertEqual(summary['competitors_from_reference']['run'], 'run-ref')
            other = dict(vectors=5000)
            self.assertEqual(compare.timed_targets(args, other, list(compare.TARGETS)), list(compare.TARGETS))
            self.assertIn('vectors', other['reference_not_used']['reason'])
            write(root / ('%s/rep-01/run/summary.json' % STEP), dict(schema=compare.SCHEMA, exit_code=0, rows=rows[:-1]))
            holding = reference_run.step_holding(reference_run.opened(root), STEP, baseline.METHOD_VERSIONS[STEP])
            self.assertFalse(holding['usable'])
            self.assertIn('pgvector', holding['reason'])

    def test_the_sweep_stops_at_the_largest_ef_pgvector_accepts(self):
        given = ['--server', 'eski', '--server-cpus', '1', '--port', '17840', '--out', 'never-created']
        self.assertEqual(max(compare.parse(given).ef), compare.PG_MAX_EF)
        self.assertEqual(compare.parse(given + ['--build-timeout', '600']).build_timeout, 600)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            compare.parse(given + ['--ef', '10,%d' % (compare.PG_MAX_EF + 1)])

    def test_preflight_findings_and_images_follow_the_pins(self):
        found = rented.vectordb_findings()
        self.assertTrue(all(set(row) == {'steps', 'finding'} and row['steps'] == [STEP] for row in found))
        self.assertTrue(set(rented.vectordb_images()) <= {'qdrant', 'pgvector'})
        self.assertEqual(set(baseline.IMAGE_KEYS), set(rented.PLAN_IMAGES))


if __name__ == '__main__':
    unittest.main()
