import argparse
import contextlib
import io
import itertools
import json
import os
import shutil
import socket
import socketserver
import statistics
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.dont_write_bytecode = True
import ab_floor_run
import baseline
import baseline_run
import guard
import harness
import match_calibration
import search_bench
import stock_exam
import stock_image
import exam_metrics as metrics
import plans
import reference_run

VERSIONS = stock_exam.baseline.METHOD_VERSIONS
SETTINGS = dict(client='paced', fractions=[0.5, 0.25], step_per_connection=100, reached=0.98, repetitions=2, test_seconds=20, warmup_seconds=5,
                workloads=None, late_limit_us=100, late_share=0.001, max_outstanding=4096)
NOVEMBER = {'stock-exam': 1, 'stock-multicore-2': 2, 'stock-multicore-4': 2, 'stock-spec': 1, 'stock-fill': 1, 'search-hash': 2, 'search-json-fields': 2,
            'full-text': 2, 'vector-search': 2, 'hybrid': 2, 'aggregate': 2, 'json-commands': 2, 'search-by-design': 2, 'search-json': 1,
            'vector-sets': 2, 'vector-databases': 1, 'persistence-engines': 1, 'access-tenants': 1}


def host_model():
    return next((line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name')), None)


def host_summary(stages):
    return dict(stages=stages, preflight=dict(host=dict(cpu_model=host_model())))


def with_rates(result, cases, connections=32):
    points = [dict(fraction=0.5, per_connection=200, requests_per_s=200 * connections), dict(fraction=0.25, per_connection=100, requests_per_s=100 * connections)]
    return dict(result, fixed_rate=dict(rates={case: dict(per_connection=200, requests_per_s=200 * connections, points=points) for case in cases}))


def paced_row(target, achieved, p99, state='successful', reasons=(), invalid=(), second=None):
    phase = lambda rate, value: dict(ops_per_sec=rate, invalid_reasons=list(invalid), from_schedule_ms={'p50.00': 0.02, 'p90.00': 0.03, 'p99.00': value,
                                                                                                           'p99.90': 0.2, 'p100.00': 1.0},
                                     from_send_ms={'p50.00': 0.01, 'p99.00': value / 2, 'p99.90': 0.1}, client_cpu_cores=0.5, lateness_us={'p99': 6.0})
    phases = [phase(achieved, p99), phase(second if second is not None else achieved / 2, p99 / 2)] if state == 'successful' else []
    return dict(workload='get64-p1-fixed', target=target, state=state, reasons=list(reasons), annotations=[], paced=phases)


class FixedRateTests(unittest.TestCase):
    def test_the_rates_are_half_and_a_quarter_of_the_slowest_engine_rounded_down_per_connection(self):
        cells = [dict(workload='get64-p1', target='eski', ops_per_sec_median=665657.0), dict(workload='get64-p1', target='redis', ops_per_sec_median=595168.0),
                 dict(workload='get64-p1', target='valkey', ops_per_sec_median=None), dict(workload='sismember16-p1', target='redis', ops_per_sec_median=0),
                 dict(workload='set64-p1', target='redis', ops_per_sec_median=3000.0)]
        rates = stock_exam.fixed_rates(cells, ['get64-p1', 'sismember16-p1', 'set64-p1'], 32, SETTINGS)
        self.assertEqual([(point['per_connection'], point['requests_per_s']) for point in rates['get64-p1']['points']], [(9200, 294400), (4600, 147200)])
        self.assertEqual((rates['get64-p1']['per_connection'], rates['get64-p1']['requests_per_s']), (9200, 294400))
        self.assertEqual(rates['get64-p1']['slowest'], 'redis')
        self.assertEqual(rates['get64-p1']['maximum_rates'], dict(eski=665657.0, redis=595168.0))
        self.assertIsNone(rates['sismember16-p1']['requests_per_s'])
        self.assertIn('no engine', rates['sismember16-p1']['reason'])
        self.assertEqual([point['per_connection'] for point in rates['set64-p1']['points']], [46, 23])

    def test_the_settings_are_half_and_a_quarter_and_ninety_eight_percent(self):
        args = argparse.Namespace(mode='exam', profile='full')
        settings = stock_exam.fixed_rate_settings(args)
        self.assertEqual((settings['fractions'], settings['reached'], settings['client']), ([0.5, 0.25], 0.98, 'paced'))
        self.assertEqual((settings['test_seconds'], settings['warmup_seconds'], settings['repetitions']), (20, 5, 2))
        self.assertIsNone(stock_exam.fixed_rate_settings(argparse.Namespace(mode='spec', profile='full')))
        self.assertIsNone(stock_exam.fixed_rate_settings(argparse.Namespace(mode='exam', profile='full', fixed_rate_repetitions=0)))

    def test_a_rate_is_valid_from_exactly_ninety_eight_percent_and_only_when_the_client_kept_its_schedule(self):
        rates = {'get64-p1': dict(points=[dict(fraction=0.5, per_connection=1000, requests_per_s=100000),
                                          dict(fraction=0.25, per_connection=500, requests_per_s=50000)])}
        summary = dict(measurements=[paced_row('eski', 98000.0, 0.08, second=50000.0), paced_row('eski', 97990.0, 0.5, second=50000.0), paced_row('redis', 100000.0, 0.07),
                                     paced_row('redis', None, None, 'invalid', ['thermal_throttling']),
                                     paced_row('valkey', 100000.0, 0.09, invalid=['client_behind_schedule'])])
        cells = {(cell['target'], cell['requests_per_s']): cell for cell in stock_exam.fixed_rate_summary(summary, rates, stock_exam.fixed_rate_settings(
            argparse.Namespace(mode='exam', profile='full')))}
        self.assertEqual(cells[('eski', 100000)]['valid_repetitions'], 1)
        self.assertEqual(cells[('eski', 100000)]['planned_repetitions'], 2)
        self.assertEqual(cells[('eski', 100000)]['p99_ms_median'], 0.08)
        self.assertEqual(cells[('eski', 100000)]['send_p99_ms_median'], 0.04)
        self.assertEqual(cells[('eski', 100000)]['reasons'], ['short_of_its_rate'])
        self.assertEqual(cells[('eski', 50000)]['valid_repetitions'], 2)
        self.assertEqual(cells[('redis', 100000)]['reasons'], ['thermal_throttling'])
        self.assertEqual(cells[('valkey', 100000)]['reasons'], ['client_behind_schedule'])
        self.assertEqual(cells[('valkey', 100000)]['valid_repetitions'], 0)
        self.assertEqual([cell['requests_per_s'] for cell in stock_exam.fixed_rate_summary(summary, rates, SETTINGS)][:2], [100000, 50000])

    def test_the_fixed_rate_plan_paces_every_connection_with_the_workload_of_the_plan(self):
        design = plans.load(HERE / 'testbed/design.json')
        design.update(benchmark_workloads=['get64-p1', 'sismember16-p1', 'mixed64-p16'], fixed_rate=SETTINGS)
        points = [dict(fraction=0.5, per_connection=9200, requests_per_s=294400), dict(fraction=0.25, per_connection=4600, requests_per_s=147200)]
        rates = {'get64-p1': dict(points=points), 'sismember16-p1': dict(requests_per_s=None), 'mixed64-p16': dict(points=points)}
        plan = stock_exam.fixed_rate_plan(design, rates, {'redis': ['--io-threads', '2']}, dict(binary='/w/bin/paced', source_sha256='ab'))
        self.assertEqual([item['key'] for item in plan['items']], ['get64-p1-fixed', 'mixed64-p16-fixed'])
        item = plan['items'][0]
        self.assertEqual(item['name'], 'GET 64 B, pipeline 1, at 294400 and 147200 requests/s')
        argv = item['clients'][0]['argv']
        option = lambda name, values=argv: values[values.index(name) + 1]
        self.assertEqual(argv[0], '/w/bin/paced')
        self.assertEqual((item['clients'][0]['tool'], item['warmup']['tool'], item['preload']['tool']), ('paced', 'paced', 'memtier_benchmark'))
        self.assertEqual((option('--rates'), option('--seconds'), option('--ratio'), option('--key-prefix'), option('--key-maximum')),
                         ('9200,4600', '20', '0:1', design['dataset']['key_prefix'], str(design['dataset']['keys'])))
        self.assertEqual((option('--threads'), option('--connections'), option('--pipeline'), option('--data-size')),
                         (str(design['client']['threads']), str(design['client']['connections_per_thread']), '1', '64'))
        self.assertEqual((option('--rates', item['warmup']['argv']), option('--seconds', item['warmup']['argv'])), ('9200', '5'))
        self.assertEqual(option('--pipeline', plan['items'][1]['clients'][0]['argv']), '16')
        self.assertEqual(item['server_args'], {'redis': ['--io-threads', '2']})
        self.assertEqual(item['check'], plans.checks(design, design['workloads'][0]))
        self.assertNotIn('--rate-limiting', ' '.join(argv))
        hset = plans.paced_argv(design, next(row for row in design['workloads'] if row['key'] == 'hget16-p1'), 3, [10])
        self.assertEqual(hset[hset.index('--command') + 1], 'HGET __key__ field:8')

    def test_a_reference_without_the_same_fixed_rates_is_refused(self):
        point = lambda per_connection, total: dict(per_connection=per_connection, requests_per_s=total)
        held = dict(fixed_rate=dict(rates={'get64-p1': dict(points=[point(100, 3200), point(50, 1600)]), 'set64-p1': dict(points=[point(100, 1600)]),
                                           'hget16-p1': dict(per_connection=100, requests_per_s=3200)}))
        rates, missing = stock_exam.reference_fixed_rates(held, ['get64-p1', 'set64-p1', 'hget16-p1', 'zscore16-p1'], 32)
        self.assertEqual(list(rates), ['get64-p1'])
        self.assertEqual(missing, ['set64-p1', 'hget16-p1', 'zscore16-p1'])
        self.assertEqual(stock_exam.reference_fixed_rates({}, ['get64-p1'], 32)[1], ['get64-p1'])

    def test_a_reference_with_other_competitor_images_or_fixed_rates_is_refused(self):
        design = plans.load(HERE / 'testbed/design.json')
        mine = dict(design, fixed_rate=SETTINGS)
        self.assertIsNone(reference_run.stock_cover(dict(design=mine), mine, ['get64-p1']))
        older = [dict(row, image=row['image'].replace('@sha256:', '-old@sha256:')) if row['target'] == 'redis' else row for row in design['engines']]
        self.assertIn('competitor_images', reference_run.stock_cover(dict(design=dict(mine, engines=older)), mine, ['get64-p1']))
        self.assertIn('fixed_rate', reference_run.stock_cover(dict(design=design), mine, ['get64-p1']))
        memtier = dict(SETTINGS, client=None, fraction=0.5)
        self.assertIn('fixed_rate', reference_run.stock_cover(dict(design=dict(design, fixed_rate=memtier)), mine, ['get64-p1']))

    def test_each_rate_carries_the_server_cpu_of_its_own_window(self):
        with tempfile.TemporaryDirectory() as folder:
            owned = lambda cores: [dict(role='server', cpu_cores=cores / 2), dict(role='server', cpu_cores=cores / 2), dict(role='client', cpu_cores=0.9)]
            lines = [dict(monotonic=float(at), owned_processes=owned(cores)) for at, cores in ((9, 1.0), (10, 0.5), (11, 0.4), (12, 0.4), (13, 0.2), (14, 0.2), (15, 0.9))]
            lines.insert(4, dict(monotonic=12.5, owned_processes=[dict(role='client', cpu_cores=0.9)]))
            (Path(folder) / 'metrics.jsonl').write_text(''.join(json.dumps(line) + '\n' for line in lines))
            phases = [dict(start_monotonic_ns=10 * 10 ** 9, end_monotonic_ns=12 * 10 ** 9), dict(start_monotonic_ns=12 * 10 ** 9, end_monotonic_ns=14 * 10 ** 9),
                      dict(ops_per_sec=1.0)]
            stock_exam.server_cpu(folder, phases)
            self.assertEqual((phases[0]['server_cpu_cores'], phases[0]['server_cpu_samples']), (0.4, 2))
            self.assertEqual((phases[1]['server_cpu_cores'], phases[1]['server_cpu_samples']), (0.2, 2))
            self.assertNotIn('server_cpu_cores', phases[2])
            group = lambda usec, status='running': dict(role='server', container='bench-redis', status=status, cgroup=dict(path='/c', **{'cpu.stat': 'usage_usec %d\nuser_usec 1' % usec}))
            lines = [dict(monotonic=float(at), owned_processes=[dict(role='server', cpu_cores=0.0)], owned_cgroups=[group(usec), group(5, 'disappeared-or-reused')])
                     for at, usec in ((10, 1000000), (11, 1300000), (12, 1600000), (13, 1700000))]
            (Path(folder) / 'metrics.jsonl').write_text(''.join(json.dumps(line) + '\n' for line in lines))
            phases = [dict(start_monotonic_ns=10 * 10 ** 9, end_monotonic_ns=12 * 10 ** 9), dict(start_monotonic_ns=12 * 10 ** 9, end_monotonic_ns=13 * 10 ** 9)]
            stock_exam.server_cpu(folder, phases)
            self.assertAlmostEqual(phases[0]['server_cpu_cores'], 0.3)
            self.assertAlmostEqual(phases[1]['server_cpu_cores'], 0.1)
            read = lambda at, usec: dict(role='server', container='bench-valkey', status='running',
                                         cgroup={'path': '/v', 'cpu.stat': 'usage_usec %d' % usec, 'cpu.stat_monotonic': at})
            unread = dict(role='server', container='bench-valkey', status='running', cgroup=None)
            init = [dict(role='server', cpu_cores=0.0)]
            lines = [dict(monotonic=float(at), owned_processes=init, owned_cgroups=[group])
                     for at, group in ((20, read(20.4, 1000000)), (21, read(21.4, 1500000)), (22, unread), (23, read(23.2, 2400000)), (24, read(24.4, 3000000)))]
            (Path(folder) / 'metrics.jsonl').write_text(''.join(json.dumps(line) + '\n' for line in lines))
            phases = [dict(start_monotonic_ns=202 * 10 ** 8, end_monotonic_ns=25 * 10 ** 9), dict(start_monotonic_ns=205 * 10 ** 8, end_monotonic_ns=25 * 10 ** 9),
                      dict(start_monotonic_ns=215 * 10 ** 8, end_monotonic_ns=23 * 10 ** 9)]
            stock_exam.server_cpu(folder, phases)
            self.assertAlmostEqual(phases[0]['server_cpu_cores'], 0.5)
            self.assertEqual(phases[0]['server_cpu_samples'], 2)
            self.assertAlmostEqual(phases[1]['server_cpu_cores'], 0.5)
            self.assertEqual(phases[1]['server_cpu_samples'], 1)
            self.assertEqual((phases[2]['server_cpu_cores'], phases[2]['server_cpu_samples']), (None, 0))
            root = Path(folder) / 'root'
            (root / 'proc/123').mkdir(parents=True)
            (root / 'proc/123/cgroup').write_text('0::/owned')
            (root / 'sys/fs/cgroup/owned').mkdir(parents=True)
            (root / 'sys/fs/cgroup/owned/cpu.stat').write_text('usage_usec 5\n')
            before = time.monotonic()
            snapshot = metrics.cgroup_snapshot(123, root / 'proc', root / 'sys')
            self.assertEqual(snapshot['cpu.stat'], 'usage_usec 5')
            self.assertTrue(before <= snapshot['cpu.stat_monotonic'] <= time.monotonic())
        rates = {'get64-p1': dict(points=[dict(fraction=0.5, per_connection=1000, requests_per_s=100000)])}
        row = paced_row('eski', 100000.0, 0.08)
        row['paced'][0].update(server_cpu_cores=0.5)
        cells = stock_exam.fixed_rate_summary(dict(measurements=[row]), rates, SETTINGS)
        self.assertEqual(cells[0]['server_cpu_cores_median'], 0.5)
        self.assertEqual(cells[0]['server_cpu_us_per_request_median'], 5.0)

    def test_a_reference_timed_with_another_paced_client_is_refused(self):
        mine = dict(source_sha256=stock_exam.sha(stock_exam.PACED_SOURCE), flags=list(stock_exam.PACED_FLAGS))
        self.assertIsNone(stock_exam.paced_client_differs(mine))
        self.assertIn('another instrument', stock_exam.paced_client_differs(dict(mine, source_sha256='0' * 64)))
        self.assertIn('another instrument', stock_exam.paced_client_differs(None))
        self.assertIn('flags', stock_exam.paced_client_differs(dict(mine, flags=['-O0', '-pthread'])))

    def test_every_step_measured_by_the_november_methods_is_refused(self):
        self.assertEqual(set(NOVEMBER), set(stock_exam.baseline.REUSABLE))
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / 'run-november'
            root.mkdir()
            (root / 'summary.json').write_text(json.dumps(dict(stages={name: dict(kind='baseline', exit_code=0, method_version=version)
                                                                       for name, version in NOVEMBER.items()})))
            source = reference_run.opened(root)
            for name in stock_exam.baseline.REUSABLE:
                holding = reference_run.step_holding(source, name, VERSIONS[name])
                self.assertFalse(holding['usable'], name)
                self.assertIn('method version %d' % NOVEMBER[name], holding['reason'], name)

    def test_a_reference_on_another_cpu_model_gives_no_fixed_rates(self):
        cpus = sorted(os.sched_getaffinity(0))
        if len(cpus) < 6:
            self.skipTest('needs six permitted CPUs')
        helper = ReferenceExamTests()
        with tempfile.TemporaryDirectory() as folder:
            first = helper.exam(folder, 'first')
            cases = [row['key'] for row in first['design']['workloads']]
            root = helper.reference(folder, first, cases)
            summary = json.loads((root / 'summary.json').read_text())
            summary['preflight']['host']['cpu_model'] = 'Another CPU @ 1.00GHz'
            (root / 'summary.json').write_text(json.dumps(summary))
            again = helper.exam(folder, 'again', '--reference-run', str(root), '--reference-step', 'stock-exam')
            self.assertIn('another relative load', again['reference_not_used']['reason'])
            self.assertIn('redis', again['targets'])

    def test_a_workload_subset_measures_only_those_workloads(self):
        cpus = sorted(os.sched_getaffinity(0))
        if len(cpus) < 6:
            self.skipTest('needs six permitted CPUs')
        helper = ReferenceExamTests()
        with tempfile.TemporaryDirectory() as folder:
            result = helper.exam(folder, 'subset', '--workloads', 'get64-p1,sismember16-p1')
            self.assertEqual(result['design']['benchmark_workloads'], ['get64-p1', 'sismember16-p1'])
            self.assertEqual(result['selected_workloads'], ['get64-p1', 'sismember16-p1'])
            plan = json.loads((Path(folder) / 'subset/workspace/plans/benchmark/plan.json').read_text())
            self.assertEqual([item['key'] for item in plan['items']], ['get64-p1', 'sismember16-p1'])
            fixed = json.loads((Path(folder) / 'subset/workspace/plans/fixedrate/plan.json').read_text())
            self.assertEqual([item['key'] for item in fixed['items']], ['get64-p1-fixed', 'sismember16-p1-fixed'])
            self.assertEqual(result['inspect']['fixedrate']['exit'], 0)
            self.assertEqual(result['paced_client']['source_sha256'], stock_exam.sha(HERE / 'paced_client.c'))
            self.assertTrue(os.access(result['paced_client']['binary'], os.X_OK))
            calibration = json.loads((Path(folder) / 'subset/workspace/plans/calibration/plan.json').read_text())
            self.assertEqual([item['key'] for item in calibration['items']], ['get64-p1'])
            full = helper.exam(folder, 'whole')
            self.assertNotIn('selected_workloads', full)
            self.assertIn('bench/paced_client.c', full['design']['methodology']['fixed_rate'])
            done = subprocess.run([sys.executable, '-IB', str(HERE / 'stock_exam.py'), 'exam', '--inspect-only', '--profile', 'rehearsal',
                                   '--out', str(Path(folder) / 'unknown'), '--eski', str(Path(folder) / 'eski'), '--server-cpus', str(cpus[0]),
                                   '--client-cpus', ','.join(map(str, cpus[1:5])), '--control-cpus', str(cpus[5]), '--ports', '17900-17909',
                                   '--image', 'redis=sha256:' + '1' * 64, '--image', 'valkey=sha256:' + '2' * 64, '--image', 'dragonfly=sha256:' + '3' * 64,
                                   '--image', 'memtier=sha256:' + '4' * 64, '--workloads', 'get64-p1,nothing'], capture_output=True, text=True)
            self.assertEqual(done.returncode, 1)
            self.assertIn('no workload nothing', json.loads((Path(folder) / 'unknown/result.json').read_text())['error'])


def resp_commands(buffer):
    found = []
    while buffer.startswith(b'*'):
        end = buffer.find(b'\r\n')
        if end < 0:
            break
        position, argv = end + 2, []
        for _ in range(int(buffer[1:end])):
            end = buffer.find(b'\r\n', position)
            if end < 0:
                return found, buffer
            size = int(buffer[position + 1:end])
            if len(buffer) < end + 2 + size + 2:
                return found, buffer
            argv.append(buffer[end + 2:end + 2 + size])
            position = end + 2 + size + 2
        found.append(argv)
        buffer = buffer[position:]
    return found, buffer


def resp_answer(argv):
    name = argv[0].upper()
    if name == b'GET':
        return b'$64\r\n' + b'v' * 64 + b'\r\n' if int(argv[1].rsplit(b':', 1)[1]) % 2 == 0 else b'$-1\r\n'
    if name == b'SET':
        return b'+OK\r\n'
    if name == b'INCR':
        return b':1\r\n'
    return b'-ERR unknown command\r\n'


class RespHandler(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        pending, held, seen = b'', b'', 0
        while True:
            chunk = self.request.recv(65536)
            if not chunk:
                return
            now = time.monotonic_ns()
            found, pending = resp_commands(pending + chunk)
            if found:
                self.server.log.extend((id(self), now, len(found), argv) for argv in found)
                seen += len(found)
                held += b''.join(resp_answer(argv) for argv in found)
                if seen > self.server.hold:
                    self.request.sendall(held)
                    held = b''


class RespServer(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, hold=0):
        super().__init__(('127.0.0.1', 0), RespHandler)
        self.log = []
        self.hold = hold


class NilHandler(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        seen, answered, last = 0, 0, b''
        try:
            while True:
                chunk = self.request.recv(1 << 20)
                if not chunk:
                    return
                seen += (last + chunk).count(b'\r\n')
                last = chunk[-1:]
                if seen // 5 > answered:
                    self.request.sendall(b'$-1\r\n' * (seen // 5 - answered))
                    answered = seen // 5
        except OSError:
            return


class NilServer(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self):
        super().__init__(('127.0.0.1', 0), NilHandler)


class PacedClientTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        clang = shutil.which('clang')
        if clang is None:
            raise unittest.SkipTest('needs clang to build bench/paced_client.c')
        cls.folder = tempfile.TemporaryDirectory()
        cls.binary = Path(cls.folder.name) / 'paced'
        subprocess.run([clang, *stock_exam.PACED_FLAGS, '-Wall', '-Wextra', '-Werror', '-o', str(cls.binary), str(stock_exam.PACED_SOURCE)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.folder.cleanup()

    def run_client(self, *argv, connections=2, rate=500, seconds=1, pipeline=1, hold=0):
        server = RespServer(hold)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        out = Path(self.folder.name) / 'out.json'
        try:
            done = subprocess.run([str(self.binary), '--port', str(server.server_address[1]), '--threads', '1', '--connections', str(connections),
                                   '--rates', str(rate), '--seconds', str(seconds), '--pipeline', str(pipeline), '--key-prefix', 'k:',
                                   '--key-minimum', '1', '--key-maximum', '100000', '--late-limit-us', '20000', '--limit', '30', '--out', str(out), *argv],
                                  capture_output=True, text=True, timeout=60)
        finally:
            server.shutdown()
            server.server_close()
        self.assertEqual(done.returncode, 0, done.stderr)
        return json.loads(out.read_text()), list(server.log)

    def test_the_client_keeps_its_schedule_and_counts_every_reply_kind(self):
        found, log = self.run_client('--ratio', '1:1')
        phase = found['PACED']['phases'][0]
        self.assertTrue(phase['valid'], phase['invalid_reasons'])
        self.assertEqual(phase['errors'], 0)
        self.assertEqual(phase['completed'], phase['sent'])
        self.assertGreater(phase['hits'], 50)
        self.assertGreater(phase['misses'], 50)
        self.assertEqual({argv[0] for _, _, _, argv in log}, {b'SET', b'GET'})
        self.assertLess(abs(phase['sent'] - 1000), 20)
        for connection in {item[0] for item in log}:
            times = [at for owner, at, _, _ in log if owner == connection]
            gaps = [(later - earlier) / 1e6 for earlier, later in zip(times, times[1:])]
            self.assertLess(abs((times[-1] - times[0]) / 1e6 / (len(times) - 1) - 2.0), 0.1, gaps[:20])
            self.assertLess(abs(statistics.median(gaps) - 2.0), 0.5, gaps[:20])
        self.assertEqual(phase['end_monotonic_ns'] - phase['start_monotonic_ns'], 10 ** 9)
        self.assertLess(abs(phase['start_monotonic_ns'] / 1e9 - time.monotonic()), 60)
        self.assertLessEqual(phase['from_send_ms']['p50.00'], phase['from_schedule_ms']['p50.00'])
        self.assertGreater(phase['from_send_ms']['p50.00'], 0)
        integers, _ = self.run_client('--command', 'INCR __key__', connections=1, rate=200)
        self.assertTrue(integers['PACED']['phases'][0]['valid'], integers['PACED']['phases'][0]['invalid_reasons'])
        self.assertEqual(integers['PACED']['phases'][0]['completed'], integers['PACED']['phases'][0]['sent'])

    def test_an_error_reply_invalidates_the_rate(self):
        found, _ = self.run_client('--command', 'NOSUCH __key__', connections=1, rate=200)
        phase = found['PACED']['phases'][0]
        self.assertFalse(phase['valid'])
        self.assertIn('error_replies', phase['invalid_reasons'])
        self.assertEqual(phase['errors'], phase['completed'])

    def test_a_pipeline_of_sixteen_goes_out_as_one_batch_per_interval(self):
        found, log = self.run_client('--ratio', '0:1', '--repetition', '2', connections=1, rate=1600, pipeline=16)
        phase = found['PACED']['phases'][0]
        self.assertTrue(phase['valid'], phase['invalid_reasons'])
        self.assertEqual(phase['sent'] % 16, 0)
        self.assertEqual(phase['completed'], phase['sent'])
        self.assertLess(abs(phase['sent'] - 1600), 64)
        batches = sorted({at for _, at, _, _ in log})
        self.assertGreaterEqual(statistics.median([count for _, _, count, _ in log]), 16)
        gaps = [(later - earlier) / 1e6 for earlier, later in zip(batches, batches[1:])]
        self.assertLess(abs((batches[-1] - batches[0]) / 1e6 / (len(batches) - 1) - 10.0), 0.5)
        self.assertLess(abs(statistics.median(gaps) - 10.0), 2.0)
        self.assertEqual(found['configuration']['repetition'], 2)

    def test_a_client_behind_its_schedule_invalidates_the_rate(self):
        found, _ = self.run_client('--ratio', '0:1', '--late-limit-us', '0', connections=1, rate=200)
        phase = found['PACED']['phases'][0]
        self.assertFalse(phase['valid'])
        self.assertIn('client_behind_schedule', phase['invalid_reasons'])
        self.assertEqual(phase['completed'], phase['sent'])

    def test_a_reply_to_a_request_of_the_rate_before_is_not_counted_in_the_next_rate(self):
        found, _ = self.run_client('--ratio', '0:1', connections=1, rate='200,200', hold=200)
        first, second = found['PACED']['phases']
        self.assertGreater(first['sent'], 150)
        self.assertEqual((first['completed'], first['unanswered']), (0, first['sent']))
        self.assertIn('unanswered', first['invalid_reasons'])
        self.assertGreater(second['sent'], 150)
        self.assertEqual(second['completed'], second['sent'])
        self.assertLess(second['from_schedule_ms']['p100.00'], 1500)
        self.assertEqual(second.get('carried_over'), first['sent'])
        self.assertEqual(first.get('carried_over'), 0)
        self.assertFalse(second['valid'])
        self.assertIn('carried_over', second['invalid_reasons'])
        self.assertNotIn('unanswered', second['invalid_reasons'])

    def test_the_seed_and_the_repetition_choose_the_keys(self):
        first = [argv[1] for _, _, _, argv in self.run_client('--ratio', '0:1', '--seed', '5', connections=1, rate=200)[1]]
        again = [argv[1] for _, _, _, argv in self.run_client('--ratio', '0:1', '--seed', '5', connections=1, rate=200)[1]]
        other = [argv[1] for _, _, _, argv in self.run_client('--ratio', '0:1', '--seed', '5', '--repetition', '2', connections=1, rate=200)[1]]
        count = min(len(first), len(again), len(other))
        self.assertGreater(count, 150)
        self.assertEqual(first[:count], again[:count])
        self.assertNotEqual(first[:count], other[:count])

    def test_a_key_prefix_longer_than_the_key_buffer_is_refused(self):
        done = subprocess.run([str(self.binary), '--port', '1', '--rates', '10', '--seconds', '1', '--out', os.devnull, '--key-prefix', 'p' * 240],
                              capture_output=True, text=True, timeout=30)
        self.assertEqual(done.returncode, 2)
        self.assertIn('key prefix is too long', done.stderr)

    def limited(self, rate, seconds, name):
        server = NilServer()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            return subprocess.run(['sh', '-c', 'ulimit -S -s 8192 && exec "$@"', 'sh', str(self.binary), '--port', str(server.server_address[1]),
                                   '--threads', '1', '--connections', '4', '--rates', str(rate), '--seconds', str(seconds), '--pipeline', '16',
                                   '--ratio', '0:1', '--key-prefix', 'k:', '--key-maximum', '100000', '--memory-limit', '24m', '--limit', '60',
                                   '--out', str(Path(self.folder.name) / name)], capture_output=True, text=True, timeout=120)
        finally:
            server.shutdown()
            server.server_close()

    def test_the_memory_limit_stops_a_client_whose_samples_outgrow_it(self):
        within = self.limited(1600, 1, 'within.json')
        self.assertEqual(within.returncode, 0, within.stderr)
        found = json.loads((Path(self.folder.name) / 'within.json').read_text())
        self.assertEqual(found['configuration']['memory_limit_bytes'], 24 << 20)
        self.assertGreater(found['PACED']['phases'][0]['completed'], 3000)
        beyond = self.limited(75000, 8, 'beyond.json')
        self.assertEqual(beyond.returncode, 2, beyond.stderr)
        self.assertIn('out of memory', beyond.stderr)
        self.assertNotIn('thread', beyond.stderr)


class PinTests(unittest.TestCase):
    def test_every_design_pins_the_same_competitors_by_digest(self):
        designs = [plans.load(HERE / 'testbed/design.json')] + [plans.load(path) for path in sorted((HERE / 'testbed/designs').glob('*.json'))]
        first = designs[0]
        for design in designs:
            self.assertEqual([(row['target'], row['label'], row.get('version'), row['image']) for row in design['engines']],
                             [(row['target'], row['label'], row.get('version'), row['image']) for row in first['engines']])
            self.assertEqual(design['cli_image'], first['cli_image'])
            self.assertEqual(design['load_generator'], first['load_generator'])
            self.assertEqual(design['search_engine'], first['search_engine'])
        for row in first['engines'] + [first['search_engine']]:
            if row['target'] == 'eski-docker':
                continue
            name, _, digest = row['image'].partition('@sha256:')
            self.assertEqual(len(digest), 64)
            self.assertEqual(name.rsplit(':', 1)[1].lstrip('v'), row['version'])
            self.assertIn(row['version'], row['label'])
        redis = next(row['image'] for row in first['engines'] if row['target'] == 'redis')
        self.assertEqual(first['cli_image'], redis)
        self.assertEqual(first['search_engine']['image'], redis)

    def test_the_docs_name_the_pinned_versions(self):
        text = (HERE.parent / 'docs/baseline.md').read_text()
        design = plans.load(HERE / 'testbed/design.json')
        for row in design['engines'] + [design['search_engine']]:
            if row['target'] != 'eski-docker':
                self.assertIn(row['label'], text)
        table = text.split('## Coverage', 1)[1].split('## Method', 1)[0]
        for old in ('Redis 7.4.12', 'Valkey 8.1.11', 'Dragonfly 2.0.2', 'Redis 8.10.3'):
            self.assertNotIn(old, table)


class SlowestTests(unittest.TestCase):
    def test_the_slowest_requests_are_named_by_shape_argument_and_time(self):
        shares = [[('get', (('GET', 'k%d' % i),)) for i in range(4)] + [('set', (('SET', 'k9', 'x' * 100),))]]
        ns = [1000] * 199 + [9000000]
        starts = [index * 10000000 for index in range(200)]
        found = search_bench.slowest(shares, [(0, ns, starts)])
        self.assertEqual(found['requests'], 200)
        self.assertEqual(found['threshold_us'], 1.0)
        top = found['examples'][0]
        self.assertEqual(top['shape'], 'set')
        self.assertEqual(top['latency_us'], 9000.0)
        self.assertEqual(top['number'], 199)
        self.assertEqual(top['cycle'], 39)
        self.assertEqual(top['at_ms'], 1990.0)
        self.assertTrue(top['request'].startswith('SET k9 xxxx'))
        self.assertIn('...', top['request'])
        self.assertEqual(found['examples_by_shape']['set'][0]['number'], 199)
        ns = list(range(1, 201))
        found = search_bench.slowest(shares, [(0, ns, starts)])
        self.assertEqual(found['requests'], 3)
        self.assertEqual(found['threshold_us'], 0.198)
        self.assertEqual(found['by_shape']['set']['requests'], 1)
        self.assertEqual(found['by_shape']['get']['requests'], 2)
        self.assertAlmostEqual(found['by_shape']['get']['share'], 2 / 3)
        self.assertEqual(found['by_second'], {'1': 3})
        self.assertEqual([example['number'] for example in found['examples_by_shape']['get']], [198, 197, 196])
        self.assertEqual(search_bench.slowest(shares, [(0, [], [])]), {})

    def test_a_sustained_window_never_sends_a_request_twice(self):
        class Barrier:
            def wait(self, timeout=None):
                return 0
        sent = []

        def execute(conn, request):
            sent.append(request)
            return [['ok']]
        with tempfile.TemporaryDirectory() as folder, mock.patch.object(search_bench, 'Conn', mock.MagicMock()), \
                mock.patch.object(search_bench, 'execute', execute):
            requests = [('shape', (('Q', str(i)),)) for i in range(3)]
            table = {search_bench.key_of(request): [['ok']] for _, request in requests}
            path = Path(folder) / 'connection-0.json'
            search_bench.worker(0, requests, table, path, Barrier(), {}, None, False, None, 1, 0.2)
            data = json.loads(path.read_text())
            self.assertEqual(len(sent), len(set(sent)))
            self.assertEqual(len(data['ns']), 3)
            self.assertTrue(data['exhausted'])
            self.assertEqual(data['plan_length'], 3)
            self.assertEqual(data['errors'], [])
            sent.clear()
            search_bench.worker(0, requests, table, path, Barrier(), {}, None, False, None, 1)
            data = json.loads(path.read_text())
            self.assertEqual(len(data['ns']), 3)
            self.assertFalse(data['exhausted'])
            sent.clear()
            plan = search_bench.sustained_plan('json', search_bench.Corpus(64, 5), search_bench.shapes('json', search_bench.Corpus(64, 5)), 20000, 1,
                                               search_bench.sustained_seed(5, 1))
            share = search_bench.plan_shares(plan, {shape for shape, _ in search_bench.plan_items(plan)})[0]
            table = {search_bench.key_of(request): [['ok']] for _, request in search_bench.plan_items(plan)}
            for step, window in ((100000, 0.3), (1000000, 0.2)):
                sent.clear()
                ticks = itertools.count(0, step)
                with mock.patch.object(search_bench.time, 'perf_counter_ns', lambda: next(ticks)):
                    search_bench.worker(0, share, table, path, Barrier(), {}, None, False, None, 1, window)
                data = json.loads(path.read_text())
                self.assertFalse(data['exhausted'])
                self.assertGreater(len(sent), 60)
                self.assertEqual(len(data['ns']), len(sent))
                self.assertLess(len(data['ns']), len(share))
                self.assertLess(max(data['starts']), window * 1e9)
                self.assertEqual(sent, [share[number][1] for number in range(len(sent))])
            self.assertGreater(len(sent), 90)

    def test_a_window_whose_plan_runs_out_ends_early_and_says_so(self):
        with tempfile.TemporaryDirectory() as folder, mock.patch.object(search_bench, 'Conn', mock.MagicMock()), \
                mock.patch.object(search_bench, 'execute', lambda conn, request: [['ok']]):
            requests = [('shape', (('Q', str(i)),)) for i in range(4)]
            table = {search_bench.key_of(request): [['ok']] for _, request in requests}
            found = search_bench.timed(0, None, table, 2, Path(folder), duration=5, shares=[requests[:2], requests[2:]])
            self.assertEqual(found['requests'], 4)
            self.assertEqual(found['plan_requests'], 4)
            self.assertEqual(found['plan_exhausted_connections'], 2)
            self.assertEqual(found.get('plan_used_share_max'), 1.0)
            self.assertLess(found['seconds'], 5)

    def test_a_window_records_the_largest_share_of_a_plan_a_connection_used(self):
        ticks = itertools.count(0, 1000000)
        with tempfile.TemporaryDirectory() as folder, mock.patch.object(search_bench, 'Conn', mock.MagicMock()), \
                mock.patch.object(search_bench, 'execute', lambda conn, request: [['ok']]), \
                mock.patch.object(search_bench.time, 'perf_counter_ns', lambda: next(ticks)):
            requests = [('shape', (('Q', str(i)),)) for i in range(1200)]
            table = {search_bench.key_of(request): [['ok']] for _, request in requests}
            found = search_bench.timed(0, None, table, 2, Path(folder), duration=0.2, shares=[requests[:400], requests[400:]])
            self.assertEqual(found['plan_exhausted_connections'], 0)
            self.assertEqual(found['plan_requests'], 1200)
            sent = [len(json.loads((Path(folder) / name).read_text())['ns']) for name in found['raw']]
            self.assertTrue(all(60 < count < 400 for count in sent), sent)
            self.assertEqual(found.get('plan_used_share_max'), max(sent[0] / 400, sent[1] / 800))
            self.assertEqual(found['requests'], sum(sent))

    def test_the_sustained_plan_is_long_enough_and_the_same_for_every_engine(self):
        self.assertEqual(search_bench.sustained_length(60, 150000, 1), 4500000)
        self.assertEqual(search_bench.sustained_length(60, 150000, 8), 9000000)
        self.assertEqual(search_bench.sustained_length(2, 1000, 8), 2000)
        corpus = search_bench.Corpus(200, 3)
        shape_list = search_bench.shapes('json', corpus)
        first = search_bench.sustained_plan('json', corpus, shape_list, 5000, 4, search_bench.sustained_seed(3, 4))
        second = search_bench.sustained_plan('json', corpus, shape_list, 5000, 4, search_bench.sustained_seed(3, 4))
        self.assertEqual(first['tables'], second['tables'])
        self.assertEqual([list(indices) for indices in first['indices']], [list(indices) for indices in second['indices']])
        self.assertEqual(sum(len(indices) for indices in first['indices']), 5000)
        self.assertEqual(first['distinct'], len(list(search_bench.plan_items(first))))
        self.assertEqual(first['distinct'], len(set(search_bench.plan_items(first))))
        drawn = search_bench.plan_requests('json', corpus, shape_list, 5000, 4, search_bench.sustained_seed(3, 4))
        shares = search_bench.plan_shares(first, {shape['name'] for shape in shape_list})
        for owner in range(4):
            mine = [(item['shape'], item['request']) for item in drawn if item['owner'] == owner]
            self.assertEqual([shares[owner][number] for number in range(len(shares[owner]))], mine)
            self.assertTrue(all(int(request[0][1][len(search_bench.JSON_PREFIX):]) % 4 == owner for _, request in mine))
        narrow = search_bench.plan_shares(first, {'get-path'})
        self.assertTrue(all(narrow[0][number][0] == 'get-path' for number in range(len(narrow[0]))))
        self.assertGreater(len(narrow[0]), 0)

    def test_verification_pipelines_plain_requests_in_order(self):
        class Fake:
            def __init__(self):
                self.frames = []

            def pipeline(self, frames, window=2000):
                replies = []
                for frame in frames:
                    self.frames.append(frame)
                    replies.append(search_bench.ServerError('bad') if b'ERR' in frame else b'r%d' % len(self.frames))
                return replies
        fake = Fake()
        requests = [(('JSON.GET', 'a'),), (('JSON.NUMINCRBY', 'a', '$', '1'), ('JSON.NUMINCRBY', 'a', '$', '-1')), (('ERR',),)]
        found = search_bench.execute_all(fake, requests, True, batch_size=2)
        self.assertEqual(found, [['r1'], ['r2', 'r3'], [['error', 'bad']]])
        self.assertEqual(fake.frames, [search_bench.encode(argv) for request in requests for argv in request])
        with mock.patch.object(search_bench, 'execute', lambda conn, request: ['sequential']):
            self.assertEqual(search_bench.execute_all(fake, requests[:1], False), [['sequential']])
            self.assertEqual(search_bench.execute_all(fake, [(('FT.SEARCH', 'i', '*'),)], True), [['sequential']])

    def test_a_window_without_a_collection_is_invalid_where_the_engine_reports_them(self):
        before = {'j-fields': dict(total_cycles=3.0)}
        self.assertTrue(search_bench.window_check(before, {'j-fields': dict(total_cycles=4.0)})['window_valid'])
        dry = search_bench.window_check(before, {'j-fields': dict(total_cycles=3.0)})
        self.assertFalse(dry['window_valid'])
        self.assertIn('none ran', dry['window_invalid'])
        self.assertTrue(search_bench.window_check({'j-fields': dict(error='x')}, {'j-fields': dict(error='x')})['window_valid'])
        self.assertEqual(search_bench.fields_of([b'gc_stats', [b'total_cycles', b'2']])['gc_stats'], [b'total_cycles', b'2'])
        self.assertEqual(search_bench.figure(b'2'), 2.0)
        self.assertIsNone(search_bench.figure('nan'))


class JsonSearchTests(unittest.TestCase):
    def test_the_container_path_checks_eskis_exit_status(self):
        import search_json
        for code, message in ((0, None), (137, 'Eski exit status 137$'), (None, 'Eski exit status unknown$')):
            container = mock.MagicMock()
            container.terminate.return_value = code
            with mock.patch.object(search_json, 'Container', return_value=container):
                if message:
                    with self.assertRaisesRegex(RuntimeError, message):
                        with search_json.eski_container_server('image', 7400, Path('/nonexistent'), '1'):
                            pass
                else:
                    with search_json.eski_container_server('image', 7400, Path('/nonexistent'), '1'):
                        pass
            container.stop.assert_called_once()
        container = mock.MagicMock()
        container.terminate.side_effect = subprocess.TimeoutExpired('docker stop', 90)
        with mock.patch.object(search_json, 'Container', return_value=container):
            with self.assertRaises(subprocess.TimeoutExpired):
                with search_json.eski_container_server('image', 7400, Path('/nonexistent'), '1'):
                    pass
        container.stop.assert_called_once()


class NormalizationTests(unittest.TestCase):
    def test_ties_keep_scores_and_complete_groups(self):
        first = [('a', '3'), ('c', '2'), ('b', '2'), ('d', '1'), ('e', '1')]
        second = [('a', '3'), ('b', '2'), ('c', '2'), ('f', '1'), ('d', '1')]
        self.assertEqual(search_bench.tie_view(first), search_bench.tie_view(second))
        self.assertNotEqual(search_bench.tie_view(first), search_bench.tie_view([('a', '3'), ('b', '2'), ('x', '2'), ('d', '1'), ('e', '1')]))
        self.assertNotEqual(search_bench.tie_view(first), search_bench.tie_view([('a', '3.1'), ('c', '2'), ('b', '2'), ('d', '1'), ('e', '1')]))

    def test_scored_reply(self):
        reply = [5, 'k1', '0.5', 'k2', '0.25']
        self.assertEqual(search_bench.scored_view(reply), [5, 'score-ties', [['0.5', ['k1']], ['0.25', 1]]])
        self.assertEqual(search_bench.scored_view(['error', 'x']), ['error', 'x'])

    def test_projection_ignores_field_order_only(self):
        a = [2, 'k1', ['title', 'x', 'num', '1'], 'k2', ['title', 'y', 'num', '2']]
        b = [2, 'k1', ['num', '1', 'title', 'x'], 'k2', ['num', '2', 'title', 'y']]
        c = [2, 'k2', ['num', '2', 'title', 'y'], 'k1', ['num', '1', 'title', 'x']]
        self.assertEqual(search_bench.projection_view(a), search_bench.projection_view(b))
        self.assertNotEqual(search_bench.projection_view(a), search_bench.projection_view(c))

    def test_named_differences_stay_narrow(self):
        ties_a = [[5, 'k1', '0.5', 'k2', '0.25', 'k3', '0.25']]
        ties_b = [[5, 'k1', '0.5', 'k3', '0.25', 'k4', '0.25']]
        scored = [[5, 'k1', '0.6', 'k2', '0.25', 'k3', '0.25']]
        self.assertTrue(search_bench.within_difference('score-ties', ties_a, ties_b))
        self.assertFalse(search_bench.within_difference('score-ties', ties_a, scored))
        self.assertTrue(search_bench.within_difference('number-array-format', ['[-0.2451171875,0.5]'], ['[-0.2451,0.5]']))
        self.assertFalse(search_bench.within_difference('number-array-format', ['[-0.2451171875,0.5]'], ['[-0.2451,0.6]']))
        self.assertFalse(search_bench.within_difference(None, ['a'], ['b']))

    def test_approximate_neighbours_stay_narrow(self):
        eski = [[10, 'k1', [['d', '1.2']], 'k2', [['d', '1.9']], 'k3', [['d', '2.4']]]]
        other = [[10, 'k1', [['d', '1.2']], 'k4', [['d', '1.8']], 'k3', [['d', '2.4']]]]
        self.assertTrue(search_bench.within_difference('hnsw', eski, other))
        self.assertFalse(search_bench.within_difference('hnsw', eski, [[10, 'k1', [['d', '1.3']], 'k4', [['d', '1.8']], 'k3', [['d', '2.4']]]]))
        self.assertFalse(search_bench.within_difference('hnsw', eski, [[10, 'k1', [['d', '1.2']], 'k3', [['d', '2.4']]]]))
        self.assertFalse(search_bench.within_difference('hnsw', eski, [[9, 'k1', [['d', '1.2']], 'k4', [['d', '1.8']], 'k3', [['d', '2.4']]]]))
        self.assertFalse(search_bench.within_difference('hnsw', eski, [['exception', 'ERR broken']]))
        vsim = [['e1', '0.9', 'e2', '0.8']]
        self.assertTrue(search_bench.within_difference('hnsw', vsim, [['e1', '0.9', 'e7', '0.85']]))
        self.assertFalse(search_bench.within_difference('hnsw', vsim, [['e1', '0.91', 'e7', '0.85']]))
        self.assertFalse(search_bench.within_difference('hnsw', vsim, [['e1', '0.9', 'e1', '0.9']]))

    def test_hybrid_drops_execution_time(self):
        reply = ['total_results', 2, 'results', [['__key', 'a', '__score', '0.5'], ['__key', 'b', '__score', '0.5']], 'warnings', [], 'execution_time', '0.1']
        other = ['total_results', 2, 'results', [['__key', 'b', '__score', '0.5'], ['__key', 'a', '__score', '0.5']], 'warnings', [], 'execution_time', '9']
        self.assertEqual(search_bench.hybrid_view(reply), search_bench.hybrid_view(other))
        self.assertNotIn('execution_time', str(search_bench.hybrid_view(reply)))


class ByDesignTests(unittest.TestCase):
    def test_profile_replies_must_carry_the_same_search_reply(self):
        mine = [[[3, 'k1', 'k2'], ['Shards', [['Total profile time', '0.1']]]]]
        theirs = [[[3, 'k1', 'k2'], ['Shards', [['Total profile time', '0.4', 'Parsing time', '0.1']]]]]
        self.assertTrue(search_bench.within_difference('profile-steps', mine, theirs))
        self.assertFalse(search_bench.within_difference('profile-steps', mine, [[[3, 'k2', 'k1'], ['Shards', []]]]))
        self.assertFalse(search_bench.within_difference('profile-steps', mine, [[[4, 'k1', 'k2'], ['Shards', []]]]))
        self.assertFalse(search_bench.within_difference('profile-steps', mine, [['error', 'unknown command']]))

    def test_excerpts_keep_keys_order_and_field_names(self):
        mine = [[2, 'k1', [['body', 'a <b>b</b>...']], 'k2', [['body', 'c...']]]]
        theirs = [[2, 'k1', [['body', 'x a <b>b</b> c']], 'k2', [['body', 'd c...']]]]
        self.assertTrue(search_bench.within_difference('excerpts', mine, theirs))
        self.assertFalse(search_bench.within_difference('excerpts', mine, [[2, 'k2', [['body', 'c']], 'k1', [['body', 'a']]]]))
        self.assertFalse(search_bench.within_difference('excerpts', mine, [[3, 'k1', [['body', 'a']], 'k2', [['body', 'c']]]]))
        self.assertFalse(search_bench.within_difference('excerpts', mine, [[2, 'k1', [['title', 'a']], 'k2', [['body', 'c']]]]))

    def test_dialect4_pages_must_be_the_corpus_page(self):
        truth = ['k1', 'k2', 'k3']
        self.assertTrue(search_bench.within_difference('dialect4-counts', [[3, 'k1', 'k2', 'k3']], [[2, 'k1', 'k2']], truth))
        self.assertTrue(search_bench.within_difference('dialect4-counts', [[3, 'k1', 'k2', 'k3']], [[3, 'k1', 'k2', 'k3']], truth))
        self.assertFalse(search_bench.within_difference('dialect4-counts', [[2, 'k1', 'k2']], [[2, 'k1', 'k2']], truth))
        self.assertFalse(search_bench.within_difference('dialect4-counts', [[3, 'k1', 'k2', 'k3']], [[2, 'k2', 'k1']], truth))
        self.assertFalse(search_bench.within_difference('dialect4-counts', [[3, 'k1', 'k2', 'k3']], [[1, 'k9']], truth))
        self.assertFalse(search_bench.within_difference('dialect4-counts', [[3, 'k1', 'k2', 'k3']], [[2, 'k1', 'k2']], None))

    def test_the_corpus_page_follows_the_numeric_order(self):
        corpus = search_bench.Corpus(64, 5)
        argv = ('FT.SEARCH', 'h-design', '@tag:{t3}', 'SORTBY', 'num', 'ASC', 'NOCONTENT', 'LIMIT', '1', '2', 'DIALECT', '4')
        page = search_bench.tag_page(corpus, argv)
        members = sorted((corpus.docs[i]['num'], i) for i in range(64) if corpus.docs[i]['tag'] == 't3')
        self.assertEqual(page, ['%s%d' % (search_bench.HASH, i) for _, i in members[1:3]])

    def test_every_by_design_shape_names_a_documented_difference(self):
        shapes = search_bench.shapes('by-design', search_bench.Corpus(64, 5))
        self.assertEqual([shape['name'] for shape in shapes], ['profile-search', 'highlight', 'summarize', 'dialect4-sorted-page'])
        for shape in shapes:
            self.assertIn(shape['difference'], search_bench.KNOWN_DIFFERENCES)
        self.assertEqual(search_bench.KNOWN_UNEQUAL, {})


def hybrid_reply(rows, total):
    return ['total_results', total, 'results', [['__key', key, '__score', repr(score)] for key, score in rows], 'warnings', []]


class FusionTests(unittest.TestCase):
    RRF = ('FT.HYBRID', 'h', 'SEARCH', 'w', 'VSIM', '@vec', '$q', 'KNN', '2', 'K', '2', 'COMBINE', 'RRF', '2', 'CONSTANT', '60', 'LIMIT', '0', '10',
           'PARAMS', '2', 'q', b'v')
    LINEAR = ('FT.HYBRID', 'h', 'SEARCH', 'w', 'VSIM', '@vec', '$q', 'KNN', '2', 'K', '2', 'COMBINE', 'LINEAR', '4', 'ALPHA', '0.5', 'BETA', '0.5',
              'LIMIT', '0', '10', 'PARAMS', '2', 'q', b'v')
    KNN = [2, 'b', ['d', '0.1'], 'x', ['d', '0.2']]

    def rrf(self, text):
        scores = {}
        for keys in (text[1::2], self.KNN[1::2]):
            for rank, key in enumerate(keys, 1):
                scores[key] = scores.get(key, 0) + 1 / (60 + rank)
        return hybrid_reply(sorted(scores.items(), key=lambda item: -item[1]), len(scores))

    def check(self, argv, mine, theirs):
        return search_bench.within_difference('fusion-ties', [['viewed']], [['other']], dict(request=argv, eski=mine, reference=theirs))

    def test_tie_order_alone_is_within(self):
        text_a, text_b = [3, 'a', '0.5', 'b', '0.4', 'c', '0.4'], [3, 'a', '0.5', 'c', '0.4', 'b', '0.4']
        self.assertTrue(self.check(self.RRF, [self.rrf(text_a), text_a, self.KNN], [self.rrf(text_b), text_b, self.KNN]))

    def test_wrong_fusion_or_lists_are_beyond(self):
        text_a, text_b = [3, 'a', '0.5', 'b', '0.4', 'c', '0.4'], [3, 'a', '0.5', 'c', '0.4', 'b', '0.4']
        good = [self.rrf(text_a), text_a, self.KNN]
        wrong = self.rrf(text_b)
        wrong[3][0][3] = repr(float(wrong[3][0][3]) + 0.001)
        self.assertFalse(self.check(self.RRF, good, [wrong, text_b, self.KNN]))
        short = self.rrf(text_b)
        short[1] = 5
        self.assertFalse(self.check(self.RRF, good, [short, text_b, self.KNN]))
        self.assertFalse(self.check(self.RRF, good, [self.rrf(text_b), text_b, [2, 'b', ['d', '0.1'], 'y', ['d', '0.3']]]))
        other = [3, 'a', '0.5', 'b', '0.4', 'c', '0.3']
        self.assertFalse(self.check(self.RRF, good, [self.rrf(other), other, self.KNN]))
        self.assertFalse(search_bench.within_difference('fusion-ties', [['viewed']], [['other'], 'extra'], dict(request=self.RRF, eski=good, reference=good)))
        self.assertFalse(search_bench.within_difference('fusion-ties', [['viewed']], [['other']], None))

    def test_linear_keys_with_the_same_window_keep_their_score(self):
        text_a, text_b = [3, 'a', '0.5', 'b', '0.4', 'c', '0.4'], [3, 'a', '0.5', 'c', '0.4', 'b', '0.4']
        mine = [hybrid_reply([('a', 0.9), ('b', 0.8), ('c', 0.3), ('x', 0.2)], 4), text_a, self.KNN]
        theirs = [hybrid_reply([('a', 0.9), ('b', 0.8), ('c', 0.3), ('x', 0.2)], 4), text_b, self.KNN]
        self.assertTrue(self.check(self.LINEAR, mine, theirs))
        changed = [hybrid_reply([('a', 0.9), ('b', 0.7), ('c', 0.3), ('x', 0.2)], 4), text_b, self.KNN]
        self.assertFalse(self.check(self.LINEAR, mine, changed))
        unsorted = [hybrid_reply([('a', 0.9), ('c', 0.3), ('b', 0.8), ('x', 0.2)], 4), text_b, self.KNN]
        self.assertFalse(self.check(self.LINEAR, mine, unsorted))

    def test_the_support_requests_come_from_the_hybrid_request(self):
        raw, text, knn = search_bench.hybrid_support((self.RRF,))
        self.assertEqual(raw, self.RRF)
        self.assertEqual(text, ('FT.SEARCH', 'h', 'w', 'WITHSCORES', 'NOCONTENT', 'LIMIT', '0', str(search_bench.HYBRID_WINDOW), 'DIALECT', '2'))
        self.assertEqual(knn[2], '*=>[KNN 2 @vec $v AS d]')
        self.assertEqual(knn[knn.index('v') + 1], b'v')


class MulticoreTests(unittest.TestCase):
    def test_every_engine_runs_the_same_number_of_server_threads(self):
        args = stock_exam.thread_args(4)
        self.assertEqual(args['eski'], ['--keyspace-threads', '3'])
        self.assertEqual(args['eski-docker'], ['--keyspace-threads', '3'])
        self.assertEqual(args['redis'][:2], ['--io-threads', '4'])
        self.assertEqual(args['valkey'], ['--io-threads', '4'])
        self.assertNotIn('dragonfly', args)
        self.assertEqual(stock_exam.thread_args(2)['eski'], ['--keyspace-threads', '1'])

    def test_a_spare_cpu_fills_the_client_role_of_a_level(self):
        roles, _ = stock_exam.baseline.multicore_roles('1', '2-5', 2, '7')
        self.assertEqual(roles, dict(server=[1, 2], client=[3, 4, 5, 7]))
        self.assertIsNone(stock_exam.baseline.multicore_roles('1', '2-5', 4, '7')[0])

    def test_the_container_row_is_the_eski_row_of_multicore(self):
        cpus = sorted(os.sched_getaffinity(0))
        if len(cpus) < 7:
            self.skipTest('needs seven permitted CPUs')
        images = ['--image', 'redis=sha256:' + '1' * 64, '--image', 'valkey=sha256:' + '2' * 64, '--image', 'dragonfly=sha256:' + '3' * 64,
                  '--image', 'memtier=sha256:' + '4' * 64]
        with tempfile.TemporaryDirectory() as folder:
            binary = Path(folder) / 'eski'
            binary.write_text('#!/bin/sh\n')
            image = Path(folder) / 'image.json'
            image.write_text(json.dumps(dict(exit_code=0, image_id='sha256:' + '5' * 64, same_binary=True, native_sha256=stock_exam.sha(binary))))
            out = Path(folder) / 'exam'
            done = subprocess.run([sys.executable, '-IB', str(HERE / 'stock_exam.py'), 'multicore', '--threads', '2', '--inspect-only', '--profile',
                                   'rehearsal', '--out', str(out), '--eski', str(binary), '--server-cpus', str(cpus[0]),
                                   '--client-cpus', ','.join(map(str, cpus[1:4])), '--control-cpus', str(cpus[5]), '--spare-cpus', str(cpus[6]),
                                   '--ports', '17900-17909', *images, '--eski-rows', 'container', '--eski-image-result', str(image),
                                   '--server-memory', '1g', '--client-memory', '1g', '--maxmemory', '100000000'], capture_output=True, text=True)
            result = json.loads((out / 'result.json').read_text())
            self.assertEqual(done.returncode, 0, result.get('error'))
            self.assertEqual(result['targets'], ['eski-docker', 'redis', 'valkey', 'dragonfly'])
            self.assertEqual(result['roles']['client'], cpus[2:4] + [cpus[6]])
            plan = json.loads((out / 'workspace/plans/benchmark/plan.json').read_text())
            self.assertTrue(all(item['server_args']['eski-docker'] == ['--keyspace-threads', '1'] for item in plan['items']))
            self.assertIn('main thread included', result['design']['methodology']['engines'])
            self.assertIn('eski-docker row runs the qualified native release binary', json.loads((out / 'design.json').read_text())['methodology']['engines'])

    def test_the_inspect_path_validates_the_plan_without_servers(self):
        cpus = sorted(os.sched_getaffinity(0))
        if len(cpus) < 6:
            self.skipTest('needs six permitted CPUs')
        images = ['--image', 'redis=sha256:' + '1' * 64, '--image', 'valkey=sha256:' + '2' * 64, '--image', 'dragonfly=sha256:' + '3' * 64,
                  '--image', 'memtier=sha256:' + '4' * 64]
        with tempfile.TemporaryDirectory() as folder:
            binary = Path(folder) / 'eski'
            binary.write_text('#!/bin/sh\n')
            out = Path(folder) / 'exam'
            done = subprocess.run([sys.executable, '-IB', str(HERE / 'stock_exam.py'), 'multicore', '--threads', '2', '--inspect-only', '--profile',
                                   'rehearsal', '--out', str(out), '--eski', str(binary), '--server-cpus', str(cpus[0]),
                                   '--client-cpus', ','.join(map(str, cpus[1:5])), '--control-cpus', str(cpus[5]), '--ports', '17900-17909', *images,
                                   '--server-memory', '1g', '--client-memory', '1g', '--maxmemory', '100000000'], capture_output=True, text=True)
            result = json.loads((out / 'result.json').read_text())
            self.assertEqual(done.returncode, 0, result.get('error'))
            self.assertEqual(result['roles']['server'], cpus[:2])
            self.assertEqual(result['roles']['client'], cpus[2:5])
            for phase in ('calibration', 'benchmark'):
                self.assertEqual(result['inspect'][phase]['exit'], 0)
                self.assertEqual(result['inspect'][phase]['config']['dragonfly_threads'], 2)
            plan = json.loads((out / 'workspace/plans/benchmark/plan.json').read_text())
            self.assertTrue(all(item['server_args'] == stock_exam.thread_args(2) for item in plan['items']))
            self.assertTrue(all(item['clients'][0]['requested_cpus'] == 3 for item in plan['items']))
            self.assertFalse((out / 'benchmark').exists())


class CalibrationTests(unittest.TestCase):
    def reference(self):
        return dict(noise_floor=0.02, cpu_model='CPU A', calibration=dict(workload='mixed64-p16', target='redis', ops_per_sec=1000.0))

    def test_a_host_within_the_floor_passes(self):
        findings, verdict = match_calibration.compare(self.reference(), 1015.0, 0.018, 'CPU A')
        self.assertEqual(findings, [])
        self.assertAlmostEqual(verdict['ratio'], 1.015)
        self.assertEqual(verdict['width'], 0.02)

    def test_a_host_that_differs_is_flagged(self):
        findings, verdict = match_calibration.compare(self.reference(), 1100.0, 0.018, 'CPU A')
        self.assertEqual(len(findings), 1)
        self.assertIn('beyond the noise floor', findings[0])
        findings, _ = match_calibration.compare(self.reference(), 1000.0, 0.05, 'CPU B')
        self.assertEqual(len(findings), 2)
        self.assertTrue(any('more than twice' in item for item in findings))
        self.assertTrue(any('CPU model' in item for item in findings))
        findings, _ = match_calibration.compare(self.reference(), 1040.0, 0.05, 'CPU A')
        self.assertTrue(any('more than twice' in item for item in findings))
        self.assertFalse(any('beyond' in item for item in findings))

    def test_a_reference_on_another_redis_image_is_not_compared(self):
        image = 'docker.io/library/redis:8.12.0@sha256:' + 'a' * 64
        findings, verdict = match_calibration.compare(self.reference(), 1000.0, 0.02, 'CPU A', image)
        self.assertIsNone(verdict)
        self.assertIn('not comparable', findings[0])
        findings, verdict = match_calibration.compare(dict(self.reference(), redis_image=image.replace('8.12.0', '7.4.12')), 1000.0, 0.02, 'CPU A', image)
        self.assertIn('redis:7.4.12', findings[0])
        findings, verdict = match_calibration.compare(dict(self.reference(), redis_image=image), 1000.0, 0.02, 'CPU A', image)
        self.assertEqual(findings, [])
        self.assertEqual(match_calibration.redis_image(dict(design=dict(engines=[dict(target='redis', image=image)]))), image)

    def test_a_reference_floor_measured_with_another_client_is_not_used(self):
        findings, verdict = match_calibration.compare(self.reference(), 1040.0, 0.05, 'CPU A', client='paced')
        self.assertEqual(findings, [])
        self.assertEqual((verdict['width'], verdict['reference_floor']), (0.05, None))
        self.assertIn('memtier', verdict['note'])
        self.assertIn('paced', verdict['note'])
        paced = dict(self.reference(), noise_floor_client='paced')
        findings, verdict = match_calibration.compare(paced, 1040.0, 0.05, 'CPU A', client='paced')
        self.assertTrue(any('more than twice' in item for item in findings))
        self.assertEqual((verdict['reference_floor'], verdict['note']), (0.02, None))
        findings, verdict = match_calibration.compare(paced, 1040.0, 0.05, 'CPU A', client='memtier')
        self.assertEqual(findings, [])
        self.assertIsNone(verdict['reference_floor'])
        findings, verdict = match_calibration.compare(self.reference(), 1040.0, 0.05, 'CPU A', client='memtier')
        self.assertTrue(any('more than twice' in item for item in findings))

        class Run:
            def __init__(self, result):
                self.result = result

            def json(self, name):
                return self.result if name == 'noise-floor/rep-01/result.json' else None
        floor = dict(floor=dict(workloads={'get64-p1-r3k': dict(floor=0.02, verdict='ok')}))
        self.assertEqual(reference_run.noise_floor(Run(dict(floor, fixed_rate_client=dict(tool='paced', binary='/w/paced'))))['client'], 'paced')
        self.assertEqual(reference_run.noise_floor(Run(dict(floor, fixed_rate_client=dict(tool='memtier', reason='clang is not on PATH'))))['client'], 'memtier')
        self.assertEqual(reference_run.noise_floor(Run(floor))['client'], 'memtier')

    def test_missing_parts_fail_closed(self):
        self.assertTrue(match_calibration.compare(None, 1000.0, 0.02, 'CPU A')[0])
        self.assertTrue(match_calibration.compare(self.reference(), None, 0.02, 'CPU A')[0])
        self.assertTrue(match_calibration.compare(self.reference(), 1000.0, None, 'CPU A')[0])
        self.assertTrue(match_calibration.compare(dict(self.reference(), noise_floor=0), 1000.0, 0.02, 'CPU A')[0])

    def test_an_image_result_is_used_only_when_it_passed(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'result.json'
            self.assertIsNone(stock_image.usable(path)[0])
            path.write_text(json.dumps(dict(exit_code=0, image_id='sha256:' + 'a' * 64)))
            self.assertIn('qualified native binary', stock_image.usable(path)[1])
            path.write_text(json.dumps(dict(exit_code=0, image_id='sha256:' + 'a' * 64, same_binary=True)))
            self.assertEqual(stock_image.usable(path)[0]['image_id'], 'sha256:' + 'a' * 64)
            path.write_text(json.dumps(dict(exit_code=1, image_id='sha256:' + 'a' * 64, error='build failed')))
            self.assertIn('build failed', stock_image.usable(path)[1])
            path.write_text(json.dumps(dict(exit_code=0, image_id='eski:local')))
            self.assertIsNone(stock_image.usable(path)[0])

    def candidate(self, folder, **changes):
        root = Path(folder)
        for name in ('packages', 'image'):
            (root / name).mkdir(parents=True)
        value = dict(dict(image='sha256:' + 'a' * 64, config='b' * 64, binary='c' * 64, source='d' * 64, commit='e' * 40, release_binary='c' * 64), **changes)
        with tarfile.open(root / 'image/eski.tar', 'w') as archive:
            for name, body in (('index.json', dict(manifests=[dict(digest=value['image'])])),
                               ('manifest.json', [dict(Config='blobs/sha256/' + value['config'])])):
                data = json.dumps(body).encode()
                entry = tarfile.TarInfo(name)
                entry.size = len(data)
                archive.addfile(entry, io.BytesIO(data))
        (root / 'image/image.json').write_text(json.dumps(dict(
            image_id=value.get('named', value['image']), source_sha256=value['source'], source_revision=value['commit'], build={}, image_size_bytes=1,
            binary=dict(sha256=value['binary'], version='v'), archive=dict(path='/elsewhere/eski.tar', sha256=stock_image.sha(root / 'image/eski.tar')))))
        (root / 'packages/candidate.json').write_text(json.dumps(dict(revision=value['commit'], engine=dict(
            image_id=value.get('named', value['image']), binary_sha256=value['release_binary'], source_sha256=value['source']))))
        (root / 'packages/SHA256SUMS').write_text('%s  candidate.json\n' % stock_image.sha(root / 'packages/candidate.json'))
        return root

    def test_a_candidate_is_used_only_when_all_its_records_agree(self):
        with tempfile.TemporaryDirectory() as folder, mock.patch.object(stock_image, 'source_digest', lambda: 'd' * 64):
            base = Path(folder)
            record = stock_image.candidate(self.candidate(base / 'good'))
            self.assertEqual(record['image_ids'], ['sha256:' + 'a' * 64, 'sha256:' + 'b' * 64])
            self.assertEqual((record['binary_sha256'], record['revision']), ('c' * 64, 'e' * 40))
            for name, changes, message in (('binary', dict(release_binary='f' * 64), 'two values for its binary'),
                                           ('image', dict(named='sha256:' + 'f' * 64), 'another image'),
                                           ('source', dict(source='f' * 64), 'engine sources of this checkout')):
                with self.subTest(name), self.assertRaisesRegex(ValueError, message):
                    stock_image.candidate(self.candidate(base / name, **changes))
            changed = self.candidate(base / 'changed')
            with (changed / 'image/eski.tar').open('ab') as out:
                out.write(b'x')
            with self.assertRaisesRegex(ValueError, 'differs from the hash'):
                stock_image.candidate(changed)
            (base / 'good/packages/candidate.json').write_text('{}')
            with self.assertRaisesRegex(ValueError, 'differs from the checksums'):
                stock_image.candidate(base / 'good')

    def test_an_earlier_engine_is_checked_against_its_own_record_and_not_against_this_checkout(self):
        with tempfile.TemporaryDirectory() as folder, mock.patch.object(stock_image, 'source_digest', lambda: 'd' * 64):
            base = Path(folder)
            record = stock_image.exported(self.candidate(base / 'good', source='f' * 64))
            self.assertEqual((record['source_sha256'], record['binary_sha256']), ('f' * 64, 'c' * 64))
            with self.assertRaisesRegex(ValueError, 'another image'):
                stock_image.exported(self.candidate(base / 'image', named='sha256:' + 'f' * 64))
            changed = self.candidate(base / 'changed')
            with (changed / 'image/eski.tar').open('ab') as out:
                out.write(b'x')
            with self.assertRaisesRegex(ValueError, 'differs from the hash'):
                stock_image.exported(changed)

            def extract(record, target):
                Path(target).write_bytes(b'earlier')
            with mock.patch.object(stock_image, 'extract', extract), mock.patch.object(stock_image, 'loaded', lambda record: record['image_id']), \
                    mock.patch.object(stock_image, 'finish', lambda result, out, version: 0), \
                    mock.patch.object(stock_image.subprocess, 'run', lambda *args, **options: argparse.Namespace(returncode=0, stdout='v', stderr='')), \
                    mock.patch.object(sys, 'argv', ['stock_image.py', '--earlier', str(base / 'good'), '--profile', 'full', '--out', str(base / 'out')]):
                self.assertEqual(stock_image.main(), 0)
            result = json.loads((base / 'out/result.json').read_text())
            self.assertEqual((result['image_id'], result['earlier']['revision']), ('sha256:' + 'a' * 64, 'e' * 40))
            self.assertEqual(result['native_sha256'], stock_image.sha(base / 'out/eski'))
            with mock.patch.object(sys, 'argv', ['stock_image.py', '--profile', 'full', '--out', str(base / 'neither')]), \
                    contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                stock_image.main()

    def test_a_measured_server_starts_only_from_an_image_that_holds_its_binary(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            (base / 'eski').write_bytes(b'one')
            (base / 'other').write_bytes(b'two')
            for name, binary in (('first', 'eski'), ('second', 'other')):
                (base / name).write_text(json.dumps(dict(exit_code=0, same_binary=True, native_sha256=stock_image.sha(base / binary), image_id='sha256:' + name)))
            both = os.pathsep.join([str(base / 'first'), str(base / 'second')])
            with mock.patch.dict(os.environ, {harness.SERVER_IMAGES: both}):
                self.assertEqual([harness.server_image(base / name) for name in ('eski', 'other')], ['sha256:first', 'sha256:second'])
            with mock.patch.dict(os.environ, {harness.SERVER_IMAGES: str(base / 'first')}), self.assertRaisesRegex(SystemExit, 'holds the binary'):
                harness.server_image(base / 'other')
            with mock.patch.dict(os.environ, {harness.SERVER_IMAGES: str(base / 'absent')}), self.assertRaisesRegex(SystemExit, 'not readable'):
                harness.server_image(base / 'eski')
            with mock.patch.dict(os.environ):
                os.environ.pop(harness.SERVER_IMAGES, None)
                self.assertIsNone(harness.server_image(base / 'eski'))

    def test_a_missing_container_is_refused_where_every_server_must_run_in_one(self):
        with tempfile.TemporaryDirectory() as folder:
            binary = Path(folder) / 'eski'
            binary.write_bytes(b'one')
            image = Path(folder) / 'result.json'
            image.write_text(json.dumps(dict(exit_code=0, same_binary=True, native_sha256='0' * 64, image_id='sha256:' + 'a' * 64)))
            args = argparse.Namespace(eski_rows='container', eski_image_result=image, eski=binary)
            with mock.patch.dict(os.environ, {harness.SERVER_IMAGES: str(image)}), self.assertRaisesRegex(stock_exam.Refused, 'holds the binary'):
                stock_exam.eski_docker(args, {})
            with mock.patch.dict(os.environ):
                os.environ.pop(harness.SERVER_IMAGES, None)
                result = {}
                self.assertEqual(stock_exam.eski_docker(args, result), ['eski'])
                self.assertIn('native_instead', result['eski_docker'])

    def test_a_server_container_gets_the_limits_the_user_and_every_path_it_is_given(self):
        with tempfile.TemporaryDirectory() as folder, mock.patch.dict(os.environ, {harness.SERVER_MEMORY: '8g'}):
            base = Path(folder)
            (base / 'key').write_text('k')
            (base / 'data').mkdir()
            command = harness.container_command('n', 'sha256:x', base / 'data', ['--dir', str(base / 'data'), '--file', str(base / 'key'),
                                                                                '--log', str(base / 'absent/later')], '2', dict(os.environ, LANG='x'))
            self.assertEqual(command[-7:], ['sha256:x', '--dir', str(base / 'data'), '--file', str(base / 'key'), '--log', str(base / 'absent/later')])
            text = ' '.join(command)
            for part in ('--name n', '--network host', '--cpuset-cpus 2', '--memory 8g --memory-swap 8g', '--user %d:%d' % (os.getuid(), os.getgid()), '-e LANG=x'):
                self.assertIn(part, text)
            mounts = [part.split(':')[0] for flag, part in itertools.pairwise(command) if flag == '-v']
            self.assertEqual(mounts, sorted([str(base / 'data'), str(base / 'key'), str(base / 'absent')]))
            self.assertEqual((baseline.SERVER_IMAGES, baseline.SERVER_MEMORY), (harness.SERVER_IMAGES, harness.SERVER_MEMORY))

    def test_a_setting_reaches_the_container_even_when_the_caller_already_holds_it(self):
        for outside in ('on', 'off', None):
            with tempfile.TemporaryDirectory() as folder, mock.patch.dict(os.environ):
                os.environ.pop('ESKI_AVX512', None)
                if outside:
                    os.environ['ESKI_AVX512'] = outside
                command = harness.container_command('n', 'sha256:x', Path(folder), [], None, None, {'ESKI_AVX512': 'off'})
                self.assertEqual([part for flag, part in itertools.pairwise(command) if flag == '-e'], ['ESKI_AVX512=off'])

    def test_the_settings_a_server_holds_are_read_from_docker_or_from_its_start(self):
        server = harness.Server.__new__(harness.Server)
        server.image, server.name = 'sha256:x', 'n'
        with mock.patch.object(harness, 'docker', return_value=mock.Mock(stdout='["PATH=/bin","ESKI_AVX512=off"]\n')) as docker:
            self.assertEqual([server.received(name) for name in ('ESKI_AVX512', 'ESKI_AVX')], ['off', None])
            self.assertEqual(docker.call_args[0][0::3], ('inspect', 'n'))
        with mock.patch.object(harness, 'docker', return_value=mock.Mock(stdout='')):
            self.assertIsNone(server.received('ESKI_AVX512'))
        server.image, server.started_with = None, {'ESKI_AVX512': 'on'}
        self.assertEqual([server.received(name) for name in ('ESKI_AVX512', 'PATH')], ['on', None])


class ReferenceExamTests(unittest.TestCase):
    def exam(self, folder, name, *extra):
        cpus = sorted(os.sched_getaffinity(0))
        images = ['--image', 'redis=sha256:' + '1' * 64, '--image', 'valkey=sha256:' + '2' * 64, '--image', 'dragonfly=sha256:' + '3' * 64,
                  '--image', 'memtier=sha256:' + '4' * 64]
        binary = Path(folder) / 'eski'
        if not binary.exists():
            binary.write_text('#!/bin/sh\n')
        out = Path(folder) / name
        done = subprocess.run([sys.executable, '-IB', str(HERE / 'stock_exam.py'), 'exam', '--inspect-only', '--profile', 'rehearsal', '--out', str(out),
                               '--eski', str(binary), '--server-cpus', str(cpus[0]), '--client-cpus', ','.join(map(str, cpus[1:5])),
                               '--control-cpus', str(cpus[5]), '--ports', '17900-17909', *images, '--server-memory', '1g', '--client-memory', '1g',
                               '--maxmemory', '100000000', *extra], capture_output=True, text=True)
        result = json.loads((out / 'result.json').read_text())
        self.assertEqual(done.returncode, 0, result.get('error'))
        return result

    def reference(self, folder, result, cases):
        root = Path(folder) / 'run-ref'
        (root / 'stock-exam/benchmark/results').mkdir(parents=True)
        (root / 'stock-exam/result.json').write_text(json.dumps(with_rates(result, cases)))
        lines = ['case,target,state,ops_per_sec'] + ['%s,%s,successful,100' % (case, target) for case in cases for target in ('redis', 'valkey', 'dragonfly')]
        (root / 'stock-exam/benchmark/results/measurements.csv').write_text('\n'.join(lines) + '\n')
        (root / 'summary.json').write_text(json.dumps(host_summary({'stock-exam': dict(kind='baseline', exit_code=0, method_version=VERSIONS['stock-exam'])})))
        return root

    def test_a_covering_reference_leaves_only_eski_to_measure(self):
        if len(os.sched_getaffinity(0)) < 6:
            self.skipTest('needs six permitted CPUs')
        with tempfile.TemporaryDirectory() as folder:
            first = self.exam(folder, 'first')
            self.assertEqual(first['targets'], ['eski', 'redis', 'valkey', 'dragonfly'])
            cases = [row['key'] for row in first['design']['workloads']]
            root = self.reference(folder, first, cases)
            again = self.exam(folder, 'again', '--reference-run', str(root), '--reference-step', 'stock-exam')
            self.assertEqual(again['targets'], ['eski'])
            self.assertEqual(again['competitors_from_reference']['run'], 'run-ref')
            self.assertEqual(again['competitors_from_reference']['cases'], sorted(cases))
            self.assertTrue(all(row['exit'] == 0 for row in again['inspect'].values()))
            short = Path(folder) / 'short'
            (short / 'stock-exam/benchmark/results').mkdir(parents=True)
            for name in ('summary.json', 'stock-exam/result.json'):
                (short / name).write_text((root / name).read_text())
            (short / 'stock-exam/benchmark/results/measurements.csv').write_text('\n'.join(
                (root / 'stock-exam/benchmark/results/measurements.csv').read_text().splitlines()[:-1]) + '\n')
            partial = self.exam(folder, 'partial', '--reference-run', str(short), '--reference-step', 'stock-exam')
            self.assertEqual(partial['targets'], ['eski', 'redis', 'valkey', 'dragonfly'])
            self.assertIn('lack a valid measurement', partial['reference_not_used']['reason'])
            changed = dict(first, design=dict(first['design'], client=dict(first['design']['client'], test_seconds=99)))
            other = self.reference(Path(folder) / 'other', changed, cases) if (Path(folder) / 'other').mkdir() is None else None
            differs = self.exam(folder, 'differs', '--reference-run', str(other), '--reference-step', 'stock-exam')
            self.assertIn('client', differs['reference_not_used']['reason'])
            self.assertIn('redis', differs['targets'])


class FillTests(unittest.TestCase):
    def fill(self, folder, reference=None):
        import argparse
        cpus = sorted(os.sched_getaffinity(0))
        binary = Path(folder) / 'eski'
        binary.write_text('#!/bin/sh\n')
        image = Path(folder) / 'image.json'
        image.write_text(json.dumps(dict(exit_code=0, image_id='sha256:' + '5' * 64, same_binary=True, native_sha256=stock_exam.sha(binary))))
        root = Path(folder) / ('fill-%d' % len(list(Path(folder).iterdir())))
        root.mkdir()
        args = argparse.Namespace(profile='rehearsal', eski=binary, server_cpus=str(cpus[0]), client_cpus=','.join(map(str, cpus[1:5])),
                                  control_cpus=str(cpus[5]), ports='17900-17909', image=[('redis', 'r'), ('valkey', 'v'), ('dragonfly', 'd'), ('memtier', 'm')],
                                  server_memory='1g', client_memory='1g', maxmemory=100000000, fill_keys=20000, eski_rows='container',
                                  eski_image_result=image, reference_run=reference, reference_step='stock-fill' if reference else None,
                                  inspect_only=True, mode='fill', threads=None, spare_cpus=None)
        calls = []

        def run(argv, cwd=None, env=None, **kwargs):
            calls.append((argv[argv.index('--targets') + 1], env))
            return subprocess.CompletedProcess(argv, 0)
        result = {}
        with mock.patch.dict(os.environ, {stock_exam.GUARD_DIR: folder}), mock.patch.object(stock_exam.subprocess, 'run', run), \
                mock.patch.object(stock_exam, 'cooling', lambda *a: ('advisory', None)):
            stock_exam.fill(args, root, result)
        return result, calls

    def test_the_fill_runs_the_container_row_and_skips_covered_competitors(self):
        if len(os.sched_getaffinity(0)) < 6:
            self.skipTest('needs six permitted CPUs')
        with tempfile.TemporaryDirectory() as folder:
            result, calls = self.fill(folder)
            self.assertEqual([target for target, _ in calls], ['eski-docker', 'redis', 'valkey', 'dragonfly'])
            env = calls[0][1]
            self.assertEqual(env['BENCH_ESKI_IMAGE'], 'sha256:' + '5' * 64)
            self.assertEqual(env['BENCH_PORT_ESKI_DOCKER'], '17904')
            self.assertFalse(any('-' in key for key in env if key.startswith('BENCH_')))
            self.assertEqual(result['engines'][0]['image_id'], 'sha256:' + '5' * 64)
            reference = Path(folder) / 'run-ref'
            (reference / 'stock-fill').mkdir(parents=True)
            (reference / 'stock-fill/result.json').write_text(json.dumps(dict(result, fill_keys=20000, engines=[
                dict(target=target, status='valid') for target in ('eski', 'redis', 'valkey', 'dragonfly')])))
            (reference / 'summary.json').write_text(json.dumps(dict(stages={'stock-fill': dict(kind='baseline', exit_code=0, method_version=VERSIONS['stock-fill'])})))
            again, calls = self.fill(folder, reference)
            self.assertEqual([target for target, _ in calls], ['eski-docker'])
            self.assertEqual(again['competitors_from_reference']['run'], 'run-ref')


class CellReuseTests(unittest.TestCase):
    def test_a_measured_exam_reference_is_reused_cell_by_cell(self):
        if len(os.sched_getaffinity(0)) < 6:
            self.skipTest('needs six permitted CPUs')
        helper = ReferenceExamTests()
        with tempfile.TemporaryDirectory() as folder:
            first = helper.exam(folder, 'first')
            cases = sorted(row['key'] for row in first['design']['workloads'])
            root = Path(folder) / 'run-ref'
            (root / 'stock-exam/benchmark/results').mkdir(parents=True)
            lines = ['case,target,state,ops_per_sec']
            excluded = []
            for case in cases:
                for target in ('redis', 'valkey', 'dragonfly'):
                    bad = case == cases[0] and target == 'dragonfly'
                    lines.append('%s,%s,%s,%s' % (case, target, 'invalid' if bad else 'successful', '' if bad else 100))
                    if bad:
                        excluded.append(dict(workload=case, target=target, repetition=1, state='invalid', reasons=['throughput_collapse']))
            (root / 'stock-exam/benchmark/results/measurements.csv').write_text('\n'.join(lines) + '\n')
            total = 3 * len(cases)
            (root / 'stock-exam/result.json').write_text(json.dumps(dict(with_rates(first, cases), qualifying=True, phases=dict(benchmark=dict(excluded=excluded)),
                                                                         measured=dict(excluded=1, valid=total - 1, cases=total, list='phases.benchmark.excluded'))))
            (root / 'summary.json').write_text(json.dumps(host_summary({'stock-exam': dict(kind='baseline', exit_code=1, state='measured', method_version=VERSIONS['stock-exam'])})))
            again = helper.exam(folder, 'again', '--reference-run', str(root), '--reference-step', 'stock-exam')
            self.assertEqual(again['targets'], ['eski'])
            held = again['competitors_from_reference']
            self.assertEqual(held['reference_state'], 'measured')
            self.assertEqual(held['not_valid_in_reference'], [dict(case=cases[0], target='dragonfly', reasons=['throughput_collapse'])])
            (root / 'stock-exam/result.json').write_text(json.dumps(dict(with_rates(first, cases), qualifying=True, phases=dict(benchmark=dict(excluded=[])),
                                                                         measured=dict(excluded=1, valid=total - 1, cases=total, list='phases.benchmark.excluded'))))
            unnamed = helper.exam(folder, 'unnamed', '--reference-run', str(root), '--reference-step', 'stock-exam')
            self.assertIn('no exclusion naming it', unnamed['reference_not_used']['reason'])
            self.assertIn('dragonfly', unnamed['targets'])

    def test_the_spec_step_takes_the_reference_case_list(self):
        item = lambda key, seconds, cpus=1: dict(key=key, name=key.upper(), clients=[dict(requested_cpus=cpus)],
                                                 info=dict(tested_groups=['g-' + key], test_time_s=seconds))
        plan = dict(items=[item('a', 60), item('b', 30), item('c', 60, cpus=9), item('e', 60)])
        held = [dict(key='a', test_time_s=60), dict(key='b', test_time_s=60), dict(key='c', test_time_s=60), dict(key='d', test_time_s=60)]
        chosen, groups, left = stock_exam.spec_from_reference(plan, held, 4)
        self.assertEqual([row['key'] for row in chosen['items']], ['a'])
        self.assertEqual(groups, ['g-a'])
        self.assertEqual([row['key'] for row in left], ['b', 'c', 'd'])
        self.assertIn('test time of 30 s and the reference measured 60 s', left[0]['reason'])
        self.assertIn('client CPUs', left[1]['reason'])
        self.assertIn('no such case', left[2]['reason'])
        import argparse
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / 'run-ref'
            (root / 'stock-spec/benchmark/results').mkdir(parents=True)
            (root / 'stock-spec/benchmark/results/measurements.csv').write_text(
                'case,target,state,ops_per_sec\n' + ''.join('a,%s,successful,1\n' % target for target in ('redis', 'valkey', 'dragonfly')))
            (root / 'stock-spec/result.json').write_text(json.dumps(dict(spec=dict(chosen=held))))
            (root / 'summary.json').write_text(json.dumps(dict(stages={'stock-spec': dict(kind='baseline', exit_code=0, method_version=VERSIONS['stock-spec'])})))
            args = argparse.Namespace(reference_run=root, reference_step='stock-spec')
            self.assertEqual(stock_exam.reference_spec_cases(args), held)
            (root / 'summary.json').write_text(json.dumps(dict(stages={'stock-spec': dict(kind='baseline', exit_code=130)})))
            self.assertIsNone(stock_exam.reference_spec_cases(args))
            self.assertIsNone(stock_exam.reference_spec_cases(argparse.Namespace(reference_run=None, reference_step=None)))

    def test_the_fill_reads_the_container_server_peak_and_drops_an_impossible_one(self):
        if len(os.sched_getaffinity(0)) < 6:
            self.skipTest('needs six permitted CPUs')
        calls = []

        def run(argv, cwd=None, env=None, **kwargs):
            target = argv[argv.index('--targets') + 1]
            calls.append(target)
            out = Path(env['BENCH_OUTPUT_DIR'])
            out.mkdir(parents=True, exist_ok=True)
            (out / 'records.jsonl').write_text(json.dumps(dict(scenario='fill10m', dbsize=20000, bytes_per_key_rss=100.0, used_memory_rss=2000000)) + '\n')
            members = [dict(pid=7, comm='sh', VmHWM=1000, VmRSS=1000), dict(pid=8, comm='server', VmHWM=3000000, VmRSS=2500000)]
            event = dict(event='before-stop', role='server', container='c-' + target, pid=7, status=dict(VmHWM=1000, VmRSS=1000),
                         cgroup={'memory.peak': 4000000}, cgroup_processes=members if target != 'dragonfly' else members[:1])
            Path(env['BENCH_OWNER_EVENTS']).write_text(json.dumps(event) + '\n')
            return subprocess.CompletedProcess(argv, 0)
        import argparse
        cpus = sorted(os.sched_getaffinity(0))
        with tempfile.TemporaryDirectory() as folder:
            binary = Path(folder) / 'eski'
            binary.write_text('#!/bin/sh\n')
            root = Path(folder) / 'fill'
            root.mkdir()
            args = argparse.Namespace(profile='rehearsal', eski=binary, server_cpus=str(cpus[0]), client_cpus=','.join(map(str, cpus[1:5])),
                                      control_cpus=str(cpus[5]), ports='17900-17909', image=[('redis', 'r'), ('valkey', 'v'), ('dragonfly', 'd'), ('memtier', 'm')],
                                      server_memory='1g', client_memory='1g', maxmemory=100000000, fill_keys=20000, eski_rows='native',
                                      eski_image_result=None, reference_run=None, reference_step=None, inspect_only=True, mode='fill', threads=None,
                                      spare_cpus=None)
            result = {}
            with mock.patch.dict(os.environ, {stock_exam.GUARD_DIR: folder}), mock.patch.object(stock_exam.subprocess, 'run', run), \
                    mock.patch.object(stock_exam, 'cooling', lambda *a: ('advisory', None)):
                stock_exam.fill(args, root, result)
        engines = {row['target']: row for row in result['engines']}
        self.assertEqual(engines['redis']['peak_rss_bytes'], 3000000)
        self.assertIn('pid 8 (server)', engines['redis']['server_memory_before_stop'][0]['peak_rss_source'])
        self.assertEqual(engines['redis']['bytes_per_key_peak_rss'], 150.0)
        self.assertNotIn('invalid_fields', engines['redis'])
        self.assertIsNone(engines['dragonfly']['bytes_per_key_peak_rss'])
        self.assertIn('peak resident per key below', engines['dragonfly']['invalid_fields']['bytes_per_key_peak_rss'])
        self.assertEqual(engines['dragonfly']['status'], 'valid')

    def test_owner_events_list_the_processes_of_the_container_cgroup(self):
        with tempfile.TemporaryDirectory() as folder:
            proc, sys_root = Path(folder) / 'proc', Path(folder) / 'sys'
            for pid, comm, peak in ((7, 'sh', 4), (8, 'server', 9)):
                (proc / str(pid)).mkdir(parents=True)
                (proc / str(pid) / 'cgroup').write_text('0::/system.slice/c.scope\n')
                (proc / str(pid) / 'status').write_text('VmHWM:\t%d kB\nVmRSS:\t%d kB\n' % (peak, peak - 1))
                (proc / str(pid) / 'stat').write_text('%d (%s) S 1 1 1 0 0 0 0 0 0 0 0 0 0 0 0 0 1 0 0 0 5 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n' % (pid, comm))
            (sys_root / 'fs/cgroup/system.slice/c.scope').mkdir(parents=True)
            (sys_root / 'fs/cgroup/system.slice/c.scope/cgroup.procs').write_text('7\n8\n')
            rows = metrics.cgroup_processes(7, proc, sys_root)
        self.assertEqual([(row['pid'], row['comm'], row['VmHWM']) for row in rows], [(7, 'sh', 4096), (8, 'server', 9216)])


class ReuseTargetTests(unittest.TestCase):
    def test_a_setting_missing_from_an_older_summary_is_read_from_its_rows(self):
        import reference_run
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / 'run-ref'
            (root / 'search-json/rep-01/run').mkdir(parents=True)
            rows = [dict(target=target, requests=10000, warmup=500) for target in ('eski', 'redis-search')]
            (root / 'search-json/rep-01/run/summary.json').write_text(json.dumps(dict(documents=16000, seed=8042, exit_code=0, rows=rows)))
            mine = dict(documents=16000, seed=8042, requests=10000, warmup=500)
            self.assertEqual(reference_run.reuse_targets(root, 'search-json', mine, ('redis-search', 'eski'), 'eski', reference_run.JSON_SETTINGS), ['eski'])
            rows[1]['requests'] = 9000
            (root / 'search-json/rep-01/run/summary.json').write_text(json.dumps(dict(documents=16000, seed=8042, exit_code=0, rows=rows)))
            os.utime(root / 'search-json/rep-01/run/summary.json')
            other = dict(documents=16000, seed=8042, requests=10000, warmup=500)
            reference_run._OPENED.clear()
            self.assertEqual(reference_run.reuse_targets(root, 'search-json', other, ('redis-search', 'eski'), 'eski', reference_run.JSON_SETTINGS),
                             ['redis-search', 'eski'])
            self.assertIn('requests', other['reference_not_used']['reason'])

    def test_each_driver_reads_the_reference_it_is_given_while_the_others_stay_open(self):
        import reference_run
        with tempfile.TemporaryDirectory() as folder:
            runs = {}
            for name, writes in (('run-new', 200), ('run-old', 300)):
                root = Path(folder) / name
                (root / 'persistence-engines/rep-01/run').mkdir(parents=True)
                (root / 'persistence-engines/rep-01/run/summary.json').write_text(json.dumps(dict(keys=1000, writes=writes, pipeline=100,
                                                                                                 fsync=['always'], exit_code=0)))
                runs[name] = root
            first = reference_run.opened(runs['run-new'])
            self.assertIsNot(reference_run.opened(runs['run-old']), first)
            self.assertIs(reference_run.opened(runs['run-new']), first)
            for name, writes in (('run-new', 200), ('run-old', 300)):
                mine = dict(keys=1000, writes=writes, pipeline=100, fsync=['always'])
                self.assertEqual(reference_run.reuse_targets(runs[name], 'persistence-engines', mine, ('eski', 'redis', 'valkey'), 'eski',
                                                             reference_run.PERSISTENCE_SETTINGS), ['eski'], name)
                self.assertEqual((mine['competitors_from_reference']['run'], mine['competitors_from_reference']['path']), (name, str(runs[name])))
            reference_run._OPENED.clear()

    def test_a_driver_measures_eski_only_when_the_reference_used_its_settings(self):
        import reference_run
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / 'run-ref'
            (root / 'persistence-engines/rep-01/run').mkdir(parents=True)
            theirs = dict(keys=1000, writes=200, pipeline=100, fsync=['always'], exit_code=0)
            (root / 'persistence-engines/rep-01/run/summary.json').write_text(json.dumps(theirs))
            mine = dict(theirs)
            self.assertEqual(reference_run.reuse_targets(root, 'persistence-engines', mine, ('eski', 'redis', 'valkey'), 'eski',
                                                         reference_run.PERSISTENCE_SETTINGS), ['eski'])
            self.assertEqual(mine['competitors_from_reference']['run'], 'run-ref')
            other = dict(theirs, writes=300)
            self.assertEqual(reference_run.reuse_targets(root, 'persistence-engines', other, ('eski', 'redis', 'valkey'), 'eski',
                                                         reference_run.PERSISTENCE_SETTINGS), ['eski', 'redis', 'valkey'])
            self.assertIn('writes', other['reference_not_used']['reason'])
            self.assertEqual(reference_run.reuse_targets(None, 'x', {}, ('eski', 'redis'), 'eski'), ['eski', 'redis'])
            lost = {}
            self.assertEqual(reference_run.reuse_targets(Path(folder) / 'absent', 'x', lost, ('eski', 'redis'), 'eski'), ['eski', 'redis'])
            self.assertIn('cannot be read', lost['reference_not_used']['reason'])


class ImageTests(unittest.TestCase):
    def test_the_image_holds_the_native_binary_and_its_libraries_only(self):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder)
            rows = stock_image.context(out, Path(sys.executable).resolve(), 'v')
            root = out / 'context/rootfs'
            self.assertEqual(stock_image.sha(root / 'usr/local/bin/eski'), stock_image.sha(Path(sys.executable).resolve()))
            dockerfile = (out / 'context/Dockerfile').read_text()
            self.assertTrue(dockerfile.startswith('FROM scratch\n'))
            self.assertNotIn('RUN', dockerfile)
            self.assertIn('loader', [row['name'] for row in rows])
            for row in rows:
                placed = root / stock_image.LIBRARY_DIR.lstrip('/') / row['name'] if row['name'] != 'loader' else root / row['host_path'].lstrip('/')
                self.assertEqual(stock_image.sha(placed), row['sha256'])
            info = (root / 'usr/share/doc/eski/build-info.txt').read_text()
            self.assertIn('binary_sha256=' + stock_image.sha(Path(sys.executable).resolve()), info)


class TimedReplyTests(unittest.TestCase):
    def run_worker(self, difference, replies, expected, requests=None, races=None, connections=1):
        class Barrier:
            def wait(self, timeout=None):
                return 0
        answers = iter(replies)
        with tempfile.TemporaryDirectory() as folder, mock.patch.object(search_bench, 'Conn', mock.MagicMock()), \
                mock.patch.object(search_bench, 'execute', lambda conn, request: next(answers)):
            path = Path(folder) / 'connection-0.json'
            requests = requests or [('shape', (('Q', str(i)),)) for i in range(len(replies))]
            table = {search_bench.key_of(request): expected for _, request in requests}
            search_bench.worker(0, requests, table, path, Barrier(), {'shape': difference}, None, False, races, connections)
            return json.loads(path.read_text())

    def test_a_rebuilt_hnsw_graph_is_within_its_difference(self):
        expected = [[2, 'k1', ['d', '0.5'], 'k2', ['d', '0.7']]]
        other = [[2, 'k1', ['d', '0.5'], 'k3', ['d', '0.8']]]
        wrong = [[2, 'k1', ['d', '0.6'], 'k3', ['d', '0.8']]]
        data = self.run_worker('hnsw', [expected, other, wrong], expected)
        self.assertEqual(data['errors'], [dict(request=2, shape='shape', sent=repr((('Q', '2'),)), expected=repr(expected), got=repr(wrong))])
        self.assertEqual(data['within'], ['shape'])
        self.assertEqual(data['raced'], [])
        self.assertIsInstance(data['cpu_seconds'], float)
        data = self.run_worker(None, [expected, other], expected)
        self.assertEqual(len(data['errors']), 1)

    def test_profile_timings_do_not_count_as_errors(self):
        expected = [[[1, 'k1'], ['Total profile time', '0.1']]]
        later = [[[1, 'k1'], ['Total profile time', '0.2']]]
        wrong = [[[1, 'k2'], ['Total profile time', '0.2']]]
        data = self.run_worker('profile-steps', [later, later, wrong], expected)
        self.assertEqual([error['request'] for error in data['errors']], [2])
        self.assertEqual(data['within'], ['shape', 'shape'])

    def test_a_dialect4_page_keeps_its_keys(self):
        expected = [[7, 'a', 'b']]
        self.assertEqual(search_bench.judged('dialect4-counts', [[9, 'a', 'b']], expected), 'within')
        self.assertEqual(search_bench.judged('dialect4-counts', [[7, 'b', 'a']], expected), 'error')
        truth = ['a', 'b', 'c', 'd']
        full = [[4, 'a', 'b', 'c', 'd']]
        for verified in (expected, full):
            for page in ([[3, 'a', 'b', 'c']], [[1, 'a']], [[0]], [[4, 'a', 'b', 'c', 'd']]):
                if page != verified:
                    self.assertEqual(search_bench.judged('dialect4-counts', page, verified, truth, True), 'within')
                    self.assertEqual(search_bench.judged('dialect4-counts', page, verified, truth), 'error')
            for page in ([[3, 'a', 'c']], [[2, 'b', 'a']], [[5, 'a', 'b', 'c', 'd', 'e']]):
                self.assertEqual(search_bench.judged('dialect4-counts', page, verified, truth, True), 'error')
        self.assertEqual(search_bench.judged('dialect4-counts', [[3, 'a']], expected, None, True), 'error')
        self.assertEqual(search_bench.judged('dialect4-counts', [[3, 'a', 'b']], expected, None, True), 'within')
        self.assertEqual(search_bench.judged('fusion-ties', [['x']], [['y']]), 'error')

    def test_a_rebuilt_fusion_keeps_its_shape(self):
        def fused(total, groups):
            return [[['total_results', total], ['results', ['score-ties', groups]]]]
        expected = fused(28, [['0.03', ['a']], ['0.02', ['b', 'c']], ['0.01', 7]])
        self.assertEqual(search_bench.judged('fusion-ties', fused(27, [['0.03', ['a']], ['0.025', ['d']], ['0.02', ['b']], ['0.01', 7]]), expected), 'within')
        self.assertEqual(search_bench.judged('fusion-ties', fused(27, [['0.02', ['a']], ['0.03', ['d']], ['0.01', 8]]), expected), 'error')
        self.assertEqual(search_bench.judged('fusion-ties', fused(27, [['0.03', ['a']], ['0.01', 5]]), expected), 'error')
        self.assertEqual(search_bench.judged('fusion-ties', fused(3, [['0.03', ['a', 'b', 'c']]]), fused(4, [['0.03', ['a', 'b', 'c', 'd']]])), 'within')

    def test_errors_and_differences_are_tallied_per_engine_and_shape(self):
        level = dict(by_shape=dict(a=dict(errors=1, within_named_difference=2), b=dict(errors=0, within_named_difference=0)))
        rows = [dict(target='eski', levels=[level], warmup=dict(errors_by_shape=dict(b=1))), dict(target='redis-search', levels=[level])]
        errors, within = search_bench.tally(rows)
        self.assertEqual(errors, {'eski': {'a': 1, 'b': 1}, 'redis-search': {'a': 1}})
        self.assertEqual(within, {'eski': {'a': 2}, 'redis-search': {'a': 2}})

    def test_a_concurrent_increment_is_a_race_only_on_another_connections_key(self):
        prefix = search_bench.JSON_PREFIX
        request = (('JSON.MGET', prefix + '1', prefix + '6', '$.num'),)
        expected = [['[11]', '[42]']]
        race = 'concurrent-increment'
        raced = [['[11]', '[45]']]
        self.assertEqual(search_bench.judged(None, raced, expected, race=race, request=request, connections=4), 'raced')
        self.assertEqual(search_bench.judged(None, expected, expected, race=race, request=request, connections=4), 'equal')
        self.assertEqual(search_bench.judged(None, raced, expected, race=race, request=request, connections=1), 'error')
        self.assertEqual(search_bench.judged(None, raced, expected, request=request, connections=4), 'error')
        self.assertEqual(search_bench.judged(None, raced, expected, race='other', request=request, connections=4), 'error')
        for wrong in ([['[11]', '[39]']], [['[14]', '[42]']], [['[14]', '[45]']], [['[11]', '[48]']], [['[11]', '[45.0]']], [['[11]', '[ 45]']],
                      [['[11]']], [['[11]', '[45]', '[1]']], [['[11]', '[45]'], ['[1]']], ['exception', 'connection reset']):
            self.assertEqual(search_bench.judged(None, wrong, expected, race=race, request=request, connections=4), 'error')
        same_owner = (('JSON.MGET', prefix + '1', prefix + '9', '$.num'),)
        self.assertEqual(search_bench.judged(None, raced, expected, race=race, request=same_owner, connections=4), 'error')
        same_key = (('JSON.MGET', prefix + '1', prefix + '1', '$.num'),)
        self.assertEqual(search_bench.judged(None, [['[11]', '[14]']], [['[11]', '[11]']], race=race, request=same_key, connections=4), 'error')
        self.assertEqual(search_bench.judged(None, [['[11]', '[3]']], [['[11]', None]], race=race, request=request, connections=4), 'error')
        self.assertEqual(search_bench.judged(None, [['[11]', '[45.5]']], [['[11]', '[42.5]']], race=race, request=request, connections=4), 'error')

    def test_the_worker_counts_races_apart_and_details_its_errors(self):
        prefix = search_bench.JSON_PREFIX
        request = (('JSON.MGET', prefix + '1', prefix + '6', '$.num'),)
        expected = [['[11]', '[42]']]
        wrong = [['[11]', '[46]']]
        requests = [('mget', request)] * 3
        data = self.run_worker(None, [expected, [['[11]', '[45]']], wrong], expected, requests, {'mget': 'concurrent-increment'}, 4)
        self.assertEqual(data['raced'], ['mget'])
        self.assertEqual(data['within'], [])
        self.assertEqual(data['errors'], [dict(request=2, shape='mget', sent=repr(request), expected=repr(expected), got=repr(wrong))])
        data = self.run_worker(None, [expected, [['[11]', '[45]']], wrong], expected, requests, None, 4)
        self.assertEqual(data['raced'], [])
        self.assertEqual([error['request'] for error in data['errors']], [1, 2])

    def test_error_details_are_bounded(self):
        record = search_bench.error_record(3, 'mget', (('Q', 'x' * 5000),), ['got'], ['want'])
        self.assertEqual((record['request'], record['shape'], record['expected'], record['got']), (3, 'mget', "['want']", "['got']"))
        self.assertLess(len(record['sent']), search_bench.EXCERPT + 40)
        self.assertTrue(record['sent'].endswith('characters)'))
        self.assertEqual(search_bench.error_record(3, 'mget', (), [], [], False), dict(request=3, shape='mget'))
        count = search_bench.ERROR_DETAILS + 2
        data = self.run_worker(None, [['x']] * count, ['y'])
        self.assertEqual(len(data['errors']), count)
        self.assertEqual(sum('got' in error for error in data['errors']), search_bench.ERROR_DETAILS)

    def test_concurrent_writes_are_tallied_per_engine_and_shape(self):
        level = dict(by_shape=dict(mget=dict(errors=0, within_named_difference=0, within_concurrent_write=3), b=dict(errors=0, within_named_difference=0)))
        rows = [dict(target='eski', levels=[level, level]), dict(target='redis-search', levels=[level]), dict(target='eski')]
        self.assertEqual(search_bench.concurrent_writes(rows), {'eski': {'mget': 6}, 'redis-search': {'mget': 3}})

    def test_only_the_json_mget_shape_may_race(self):
        corpus = search_bench.Corpus(64, 1)
        for area in ('search-hash', 'search-json', 'full-text', 'vector-search', 'hybrid', 'aggregate', 'by-design', 'json'):
            races = {shape['name']: shape['race'] for shape in search_bench.shapes(area, corpus) if shape['race']}
            self.assertEqual(races, {'mget': 'concurrent-increment'} if area == 'json' else {})
        self.assertEqual(set(search_bench.CONCURRENT_WRITES), {'concurrent-increment'})


class PlanningTests(unittest.TestCase):
    def test_json_requests_touch_only_their_connections_keys(self):
        corpus = search_bench.Corpus(64, 1)
        shapes = search_bench.shapes('json', corpus)
        plan = search_bench.plan_requests('json', corpus, shapes, 200, 4, 7)
        self.assertEqual(plan, search_bench.plan_requests('json', corpus, shapes, 200, 4, 7))
        for item in plan:
            key = item['request'][0][1]
            self.assertEqual(int(key[len(search_bench.JSON_PREFIX):]) % 4, item['owner'])
        self.assertEqual({item['shape'] for item in plan}, {shape['name'] for shape in shapes})

    def test_every_area_has_shapes_and_indexes(self):
        corpus = search_bench.Corpus(32, 2)
        for area in ('search-hash', 'search-json', 'full-text', 'vector-search', 'hybrid', 'aggregate', 'json'):
            self.assertTrue(search_bench.shapes(area, corpus))
            self.assertTrue(search_bench.index_specs(area))

    def test_spec_selection_one_case_per_group(self):
        def item(key, groups, keys, priority=1, cpus=1):
            return dict(key=key, info=dict(tested_groups=groups, priority=priority), preload=dict(argv=['--key-maximum=%d' % keys]),
                        clients=[dict(requested_cpus=cpus)])
        plan = dict(items=[item('a', ['string'], 1000), item('b', ['string'], 10), item('c', ['hash'], 100000), item('d', ['list'], 5, 2)])
        chosen, groups = stock_exam.spec_select(plan, 1, True)
        self.assertEqual([i['key'] for i in chosen['items']], ['c', 'd', 'b'])
        self.assertEqual(groups, ['hash', 'list', 'string'])
        chosen, groups = stock_exam.spec_select(plan, 1, True, 2)
        self.assertEqual(groups, ['list', 'string'])
        chosen, _ = stock_exam.spec_select(plan, 1, False)
        self.assertEqual([i['key'] for i in chosen['items']], ['c', 'd', 'b'])
        plan['items'].append(item('e', ['stream'], 1, cpus=8))
        chosen, groups = stock_exam.spec_select(plan, 1, False, 0, 4)
        self.assertNotIn('stream', groups)
        self.assertIn('stream', stock_exam.spec_select(plan, 1, False, 0, 8)[1])

    def test_timed_clients_keep_the_full_histogram(self):
        plan = dict(items=[dict(clients=[dict(argv=['--hide-histogram', '--print-percentiles=50,99', '--ratio=1:1'])])])
        argv = stock_exam.full_histogram(plan)['items'][0]['clients'][0]['argv']
        self.assertNotIn('--hide-histogram', argv)
        self.assertEqual(argv[-1], '--print-percentiles=' + stock_exam.PERCENTILES)

    def test_exam_verdict(self):
        noisy = dict(calibration=dict(counts=dict(invalid=4)), benchmark=dict(state='finished-with-nonsuccess', planned=8, counts=dict(invalid=8)))
        broken = dict(calibration=dict(counts=dict(failed=4)), benchmark=dict(state='finished-with-nonsuccess', planned=8, counts=dict(failed=4, invalid=4)))
        clean = dict(calibration=dict(counts=dict(successful=4)), benchmark=dict(state='finished', planned=8, counts=dict(successful=8)))
        self.assertEqual(stock_exam.verdict(noisy, True), 0)
        self.assertEqual(stock_exam.verdict(broken, True), 1)
        self.assertEqual(stock_exam.verdict(noisy, False), 1)
        self.assertEqual(stock_exam.verdict(clean, False), 0)

    def test_noise_floor_roles(self):
        with mock.patch.object(os, 'sched_getaffinity', return_value=set(range(12))):
            concurrent = ab_floor_run.measurement_roles('2,3', '4-7', '9')
            sequential = ab_floor_run.measurement_roles('2', '4-7', '8,10')
            for control in ('3', '6', '12'):
                with self.assertRaises(SystemExit, msg=control):
                    ab_floor_run.measurement_roles('2,3', '4-7', control)
        self.assertEqual(concurrent['mode'], 'concurrent')
        self.assertEqual((concurrent['server'], concurrent['server_b'], concurrent['client_b']), ('2', '3', '6,7'))
        self.assertEqual(sequential['mode'], 'sequential')
        self.assertEqual((concurrent['control'], sequential['control']), ('9', '8,10'))

    def test_the_noise_floor_builds_the_same_paced_client_as_the_exam(self):
        self.assertEqual(ab_floor_run.PACED_FLAGS, stock_exam.PACED_FLAGS)
        self.assertEqual(ab_floor_run.PACED_SOURCE, stock_exam.PACED_SOURCE)
        with tempfile.TemporaryDirectory() as folder:
            with mock.patch.object(ab_floor_run.shutil, 'which', return_value=None):
                missing = ab_floor_run.build_paced(Path(folder) / 'none')
            self.assertEqual(missing['tool'], 'memtier')
            self.assertIn('clang', missing['reason'])
            if shutil.which('clang') is None:
                self.skipTest('needs clang')
            built = ab_floor_run.build_paced(Path(folder) / 'session')
            self.assertEqual(built['tool'], 'paced')
            self.assertTrue(os.access(built['binary'], os.X_OK))
            self.assertEqual(built['source_sha256'], stock_exam.sha(stock_exam.PACED_SOURCE))

    def test_stock_roles_take_the_given_controller(self):
        args = mock.Mock(server_cpus='2', client_cpus='4-7', control_cpus='9')
        with mock.patch.object(os, 'sched_getaffinity', return_value=set(range(12))):
            self.assertEqual(stock_exam.roles(args, 2), dict(server=[2], client=[4, 5], control=[9]))
            for control in ('2', '5', '13'):
                args.control_cpus = control
                with self.assertRaises(stock_exam.Refused, msg=control):
                    stock_exam.roles(args, 2)

    def test_excluded_cases_are_a_measurement_only_at_full_size(self):
        def phases(states, state='finished-with-nonsuccess'):
            rows = [dict(id='c%d' % i, workload='get64-p1', target='eski', repetition=i, state=s, reasons=['gate'] if s != 'successful' else [])
                    for i, s in enumerate(states)]
            return dict(benchmark=dict(state=state, planned=len(rows), counts={}, measurements=rows))
        result = dict(phases=phases(['successful', 'invalid', 'successful', 'skipped']))
        self.assertEqual(stock_exam.measured_verdict(result, False), 1)
        self.assertEqual(result['measured'], dict(excluded=2, valid=2, cases=4, list='phases.benchmark.excluded'))
        self.assertEqual([row['id'] for row in result['phases']['benchmark']['excluded']], ['c1', 'c3'])
        for states, state, advisory in ((['invalid', 'failed'], 'finished-with-nonsuccess', False),
                                        (['successful', 'invalid'], 'finished-with-nonsuccess', True),
                                        (['successful', 'successful'], 'finished', False),
                                        (['successful', 'pending'], 'paused', False)):
            result = dict(phases=phases(states, state))
            stock_exam.measured_verdict(result, advisory)
            self.assertNotIn('measured', result, (states, state, advisory))
        self.assertEqual(stock_exam.ADVISORY_PROFILES, ('rehearsal',))

    def test_the_specification_archive_comes_from_the_cache(self):
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder)
            archive = folder / 'spec.tar.gz'
            archive.write_bytes(b'not the archive')
            with mock.patch.object(stock_exam, 'SPEC_SHA256', stock_exam.sha(archive)):
                staged = stock_exam.stage_spec_archive(archive, folder / 'cache')
            self.assertEqual(staged['source'], 'cached')
            self.assertEqual((folder / 'cache/redis-benchmarks-specification-0.3.46.tar.gz').read_bytes(), b'not the archive')
            with self.assertRaisesRegex(stock_exam.Refused, 'does not match'):
                stock_exam.stage_spec_archive(archive, folder / 'cache-2')
            refused = mock.Mock(returncode=6, stdout='', stderr='curl: (6) Could not resolve host')
            with mock.patch.object(stock_exam.subprocess, 'run', return_value=refused):
                with self.assertRaisesRegex(stock_exam.Refused, 'neither cached .* nor reachable .*Could not resolve host'):
                    stock_exam.stage_spec_archive(folder / 'missing.tar.gz', folder / 'cache-3')
            reachable = mock.Mock(returncode=0, stdout='200', stderr='')
            with mock.patch.object(stock_exam.subprocess, 'run', return_value=reachable):
                self.assertEqual(stock_exam.stage_spec_archive(None, folder / 'cache-4')['source'], 'downloaded by the step')

    def test_a_full_size_step_is_stamped_qualifying(self):
        with tempfile.TemporaryDirectory() as folder:
            for profile, qualifying in (('full', True), ('rehearsal', False)):
                out = Path(folder) / profile
                args = mock.Mock(name='step', area='internal', profile=profile, out=out, artifact='step/result.json', repeat=1, keep_going=False,
                                 collect=[], server_cpus=None, client_cpus=None, sample_seconds=0, rep_timeout=60, eski=None, eski_port=None,
                                 eski_arg=[], guard_container=[], command=[sys.executable, '-c', 'pass'])
                args.name = 'step'
                (out / 'step').mkdir(parents=True)
                self.assertEqual(baseline_run.run(args, out / 'step'), 0)
                result = json.loads((out / 'step/result.json').read_text())
                self.assertEqual(result['qualifying'], qualifying)
                self.assertEqual(result['note'] is None, qualifying)

    def test_placeholders(self):
        self.assertEqual(baseline_run.substitute(['--out', '{dir}/run', 'x'], dict(dir='/d')), ['--out', '/d/run', 'x'])


class GuardTests(unittest.TestCase):
    def test_guard_stops_a_registered_process_and_skips_a_reused_pid(self):
        child = subprocess.Popen([sys.executable, '-c', 'import sys; sys.stdin.read()'], stdin=subprocess.PIPE)
        other = subprocess.Popen([sys.executable, '-c', 'import sys; sys.stdin.read()'], stdin=subprocess.PIPE)
        try:
            with tempfile.TemporaryDirectory() as folder:
                Path(folder, 'server-%d' % child.pid).write_text('%d %s\n' % (child.pid, guard.start_ticks(child.pid)))
                Path(folder, 'server-%d' % other.pid).write_text('%d %s\n' % (other.pid, guard.start_ticks(other.pid) + 1))
                actions = guard.clean(folder)
                self.assertEqual(sorted(a['result'] for a in actions), ['gone', 'stopped'])
                self.assertEqual(os.listdir(folder), [])
            self.assertIsNotNone(child.wait(timeout=30))
            self.assertIsNone(other.poll())
        finally:
            for process in (child, other):
                if process.poll() is None:
                    process.kill()
                process.wait()


if __name__ == '__main__':
    unittest.main()
