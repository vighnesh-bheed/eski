import csv
import importlib.util
import io
import json
import math
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


improve = load('improve_report', HERE / 'improve_report.py')
FIELDS = ('case', 'name', 'suite', 'target', 'repetition', 'state', 'ops_per_sec', 'p50_ms', 'p99_ms', 'p999_ms', 'max_ms', 'count',
          'server_cgroup_peak_bytes', 'server_cgroup_peak_scope', 'owned_process_sampled_max_rss_bytes', 'sampled_rss_scope', 'aggregation', 'reason')
OPS = {'get64-p1': dict(eski=(100, 110), redis=(200, 200), valkey=(150, 160), dragonfly=(90, 90)),
       'mixed64-p16': dict(eski=(400, 400), redis=(300, 310), valkey=(200, 200), dragonfly=(100, 100))}
P99 = {'get64-p1': dict(eski=0.2, redis=0.1, valkey=0.15, dragonfly=0.3), 'mixed64-p16': dict(eski=0.5, redis=0.5, valkey=0.6, dragonfly=0.9)}


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value if isinstance(value, str) else json.dumps(value))


def make_run(root):
    rows = []
    for case, targets in OPS.items():
        for target, values in targets.items():
            for repetition, ops in enumerate(values, 1):
                rows.append(dict(case=case, name=case.upper(), suite='testbed', target=target, repetition=repetition, state='successful',
                                 ops_per_sec=ops, p99_ms=P99[case][target]))
    rows.append(dict(case='get64-p1', name='GET64-P1', suite='testbed', target='valkey', repetition=3, state='invalid', reason='hot'))
    text = io.StringIO()
    writer = csv.DictWriter(text, fieldnames=FIELDS, lineterminator='\n')
    writer.writeheader()
    writer.writerows(rows)
    write(root / 'stock-exam/benchmark/results/measurements.csv', text.getvalue())
    write(root / 'stock-exam/result.json', dict(phases=dict(benchmark=dict(measurements=[dict(workload='get64-p1', target='redis', annotations=['client_limited'])]))))
    write(root / 'stock-fill/result.json', dict(engines=[dict(target='eski', status='valid', bytes_per_key_rss=120.0, bytes_per_key_used=90.0),
                                                       dict(target='redis', status='valid', bytes_per_key_rss=100.0, bytes_per_key_used=95.0),
                                                       dict(target='valkey', status='failed', bytes_per_key_rss=10.0)]))
    level = lambda rate, p99: dict(connections=1, successful_requests_per_s=rate, by_shape=dict(term=dict(latency_us=dict(p99=p99))))
    write(root / 'search-hash/rep-01/run/summary.json', dict(schema='eski-baseline-search-v1', rows=[
        dict(rep=1, target='eski', variant='index', levels=[level(1000, 50)], bytes_per_document=300),
        dict(rep=1, target='redis-search', variant='index', levels=[level(800, 70)], bytes_per_document=200)]))
    write(root / 'search-json/rep-01/run/summary.json', dict(reference='image', rows=[
        dict(round=0, target='eski', successful_requests_per_s=50, by_command=dict(get=dict(latency_us=dict(p99=9)))),
        dict(round=0, target='redis-search', successful_requests_per_s=100, by_command=dict(get=dict(latency_us=dict(p99=3))))]))
    write(root / 'persistence-engines/rep-01/run/summary.json', dict(schema='eski-baseline-persistence-v1', rows=[
        dict(kind='snapshot', target='eski', save_seconds=2.0, file_bytes=100), dict(kind='snapshot', target='redis', save_seconds=1.0, file_bytes=150),
        dict(kind='snapshot', target='valkey', save_seconds=4.0, file_bytes=90),
        dict(kind='append', target='eski', fsync='always', writes=100, seconds=4.0), dict(kind='append', target='valkey', fsync='always', writes=100, seconds=2.0),
        dict(kind='snapshot', target='eski', timed=False, save_seconds=100.0)]))
    write(root / 'noise-floor/rep-01/result.json', dict(floor=dict(workloads={'get64-p1-r3k': dict(floor=0.02, verdict='ok'),
                                                                            'set64-p1-r3k': dict(floor=0.5, verdict='noisy')})))
    write(root / 'trace-stock/rep-01/trace/report.txt', '# Samples: 10\n    40.00%  eski  eski  [.] core.dispatch\n    20.00%  eski  eski  [.] '
                                                        'table.find\n     5.00%  eski  [kernel.kallsyms]  [k] tcp_sendmsg\n')
    write(root / 'summary.json', dict(qualified=False, rehearsal=True, plan=dict(profile='rehearsal'), settings=dict(revision='a' * 40),
                                      stages={'stock-exam': dict(kind='baseline', area='stock', exit_code=1, state='measured'),
                                              'search-hash': dict(kind='baseline', area='search-hash', exit_code=0),
                                              'aof-append': dict(kind='baseline', area='persistence', exit_code=0),
                                              'stock-fill': dict(kind='baseline', area='memory'), 'json-commands': dict(kind='baseline', area='json'),
                                              'trace-stock': dict(kind='baseline', area='trace')}))


class ReportTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.root = Path(self.folder.name) / 'run-1'
        make_run(self.root)

    def tearDown(self):
        self.folder.cleanup()

    def rows(self, report, step, case, quantity):
        return [row for row in report['comparisons'] if row['step'] == step and row['case'] == case and row['quantity'] == quantity]

    def test_ratios_pick_the_best_competitor_and_rank_worst_first(self):
        report = improve.rank(improve.Source(self.root))
        get = self.rows(report, 'stock-exam', 'get64-p1', 'throughput')[0]
        self.assertEqual(get['best'], 'redis')
        self.assertAlmostEqual(get['ratio'], 105 / 200)
        self.assertAlmostEqual(get['loss'], 200 / 105)
        latency = self.rows(report, 'stock-exam', 'get64-p1', 'p99')[0]
        self.assertEqual(latency['best'], 'redis')
        self.assertAlmostEqual(latency['ratio'], 2.0)
        mixed = self.rows(report, 'stock-exam', 'mixed64-p16', 'throughput')[0]
        self.assertAlmostEqual(mixed['ratio'], 400 / 305)
        losses = [row['loss'] for row in report['comparisons']]
        self.assertEqual(losses, sorted(losses, reverse=True))
        self.assertEqual([row['rank'] for row in report['comparisons']], list(range(1, len(losses) + 1)))
        self.assertEqual(get['client_limited'], 1)
        self.assertEqual(get['best_valid'], 2)

    def test_noise_floor_and_trace_sit_beside_each_ratio(self):
        report = improve.rank(improve.Source(self.root))
        self.assertEqual(report['noise_floor']['floor'], 0.02)
        self.assertEqual(report['noise_floor']['client'], 'memtier')
        self.assertIn('Run noise floor: 0.02 from noise-floor/rep-01/result.json, its fixed-rate rows measured with the memtier client.', improve.markdown(report))
        floor = json.loads((self.root / 'noise-floor/rep-01/result.json').read_text())
        write(self.root / 'noise-floor/rep-01/result.json', dict(floor, fixed_rate_client=dict(tool='paced', binary='/w/paced')))
        self.assertEqual(improve.rank(improve.Source(self.root))['noise_floor']['client'], 'paced')
        write(self.root / 'noise-floor/rep-01/result.json', floor)
        get = self.rows(report, 'stock-exam', 'get64-p1', 'throughput')[0]
        self.assertAlmostEqual(get['noise'], 10 / 105)
        self.assertFalse(get['within_noise'])
        self.assertEqual([item['symbol'] for item in get['trace']], ['core.dispatch', 'table.find', 'tcp_sendmsg'])
        search = self.rows(report, 'search-hash', 'index, 1 connections', 'throughput')[0]
        self.assertEqual(search['trace'], [])
        self.assertAlmostEqual(search['ratio'], 1.25)
        self.assertEqual(report['timed_steps_without_comparison'], ['json-commands'])
        self.assertEqual((get['step_exit_code'], get['step_state']), (1, 'measured'))
        self.assertIn('step measured with exit 1', improve.markdown(report))

    def test_bytes_compare_valid_fill_engines_only(self):
        report = improve.rank(improve.Source(self.root))
        resident = self.rows(report, 'stock-fill', 'fill', 'bytes')
        by_name = {row['name']: row for row in resident}
        self.assertEqual(by_name['bytes_per_key_rss']['best'], 'redis')
        self.assertAlmostEqual(by_name['bytes_per_key_rss']['ratio'], 1.2)
        document = self.rows(report, 'search-hash', 'bytes_per_document, index', 'bytes')[0]
        self.assertAlmostEqual(document['ratio'], 1.5)

    def test_json_and_persistence_comparisons_are_read(self):
        report = improve.rank(improve.Source(self.root))
        get = self.rows(report, 'search-json', 'get, index, 1 connections', 'p99')[0]
        self.assertAlmostEqual(get['ratio'], 3.0)
        self.assertAlmostEqual(self.rows(report, 'search-json', 'index, 1 connections', 'throughput')[0]['ratio'], 0.5)
        save = self.rows(report, 'persistence-engines', 'snapshot save_seconds', 'seconds')[0]
        self.assertEqual((save['best'], save['ratio']), ('redis', 2.0))
        size = self.rows(report, 'persistence-engines', 'snapshot file_bytes', 'bytes')[0]
        self.assertEqual((size['best'], size['ratio']), ('valkey', 100 / 90))
        append = self.rows(report, 'persistence-engines', 'append fsync always', 'throughput')[0]
        self.assertAlmostEqual(append['ratio'], 0.5)

    def test_a_bundle_reads_like_its_directory(self):
        bundle = Path(self.folder.name) / 'run-1.tar.gz'
        with tarfile.open(bundle, 'w:gz') as archive:
            archive.add(self.root, arcname='run-1')
        self.assertEqual(improve.rank(improve.Source(bundle)), improve.rank(improve.Source(self.root)))
        out = Path(self.folder.name) / 'out'
        done = subprocess.run([sys.executable, '-IB', str(HERE / 'improve_report.py'), 'rank', str(bundle), '--out', str(out)], capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn('| 1 |', (out / 'improve.md').read_text())
        self.assertEqual(len(json.loads((out / 'improve.json').read_text())['comparisons']), len(improve.rank(improve.Source(self.root))['comparisons']))

    def test_bundles_with_escaping_or_several_roots_are_refused_or_ignored(self):
        bundle = Path(self.folder.name) / 'odd.tar.gz'
        with tarfile.open(bundle, 'w:gz') as archive:
            archive.add(self.root, arcname='run-1')
            data = b'{}'
            member = tarfile.TarInfo('run-1/../escape.json')
            member.size = len(data)
            archive.addfile(member, io.BytesIO(data))
        self.assertNotIn('../escape.json', improve.Source(bundle).files)
        two = Path(self.folder.name) / 'two.tar.gz'
        with tarfile.open(two, 'w:gz') as archive:
            archive.add(self.root / 'summary.json', arcname='run-1/summary.json')
            archive.add(self.root / 'summary.json', arcname='run-2/summary.json')
        with self.assertRaises(ValueError):
            improve.Source(two)

    def test_the_reference_holds_what_the_match_rule_needs(self):
        value = improve.reference(improve.Source(self.root))
        reference = value['reference']
        self.assertEqual(value['schema'], improve.REFERENCE_SCHEMA)
        self.assertEqual(reference['noise_floor'], 0.02)
        self.assertEqual(reference['noise_floor_client'], 'memtier')
        self.assertAlmostEqual(reference['repetition_spread'], 10 / 105)
        self.assertEqual(reference['calibration'], dict(workload='mixed64-p16', target='redis', ops_per_sec=305, repetitions=2))
        spec = importlib.util.spec_from_file_location('baseline_plan', HERE.parent / 'bench/baseline.py')
        baseline = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(baseline)
        self.assertEqual(baseline.match_repetitions(reference), 4)
        (self.root / 'noise-floor/rep-01/result.json').unlink()
        reference = improve.reference(improve.Source(self.root))['reference']
        self.assertIsNone(reference['noise_floor'])
        self.assertIsNone(reference['noise_floor_client'])
        self.assertEqual(baseline.match_repetitions(reference), 4)
        self.assertEqual(baseline.check_repetitions(reference), 2)
        (self.root / 'stock-exam/benchmark/results/measurements.csv').write_text(','.join(FIELDS) + '\n')
        with self.assertRaises(ValueError):
            improve.reference(improve.Source(self.root))

    def test_steps_that_reused_the_reference_compare_across_runs(self):
        reference = Path(self.folder.name) / 'run-ref'
        make_run(reference)
        write(reference / 'summary.json', dict(preflight=dict(host=dict(cpu=dict(model=['CPU R'], microcode=['1']))), stages={}))
        text = io.StringIO()
        writer = csv.DictWriter(text, fieldnames=FIELDS, lineterminator='\n')
        writer.writeheader()
        for case in OPS:
            for repetition, ops in enumerate((500, 520), 1):
                writer.writerow(dict(case=case, name=case.upper(), suite='testbed', target='eski-docker', repetition=repetition, state='successful',
                                     ops_per_sec=ops, p99_ms=0.1))
        write(self.root / 'stock-exam/benchmark/results/measurements.csv', text.getvalue())
        write(self.root / 'stock-exam/result.json', dict(competitors_from_reference=dict(run='run-ref')))
        stages = {'stock-exam': dict(kind='baseline', area='stock', exit_code=0, competitors=dict(source='reference', run='run-ref')),
                  'search-hash': dict(kind='baseline', area='search-hash', exit_code=0, competitors=dict(source='this run'))}
        write(self.root / 'summary.json', dict(preflight=dict(host=dict(cpu=dict(model=['CPU H'], microcode=['2']))), stages=stages,
                                               plan=dict(profile='match')))
        report = improve.rank(improve.Source(self.root), reference=improve.Source(reference))
        get = self.rows(report, 'stock-exam', 'get64-p1', 'throughput')[0]
        self.assertTrue(get['compared_across_runs'])
        self.assertEqual((get['eski'], get['best'], get['reference_run'], get['run']), ('eski-docker', 'redis', 'run-ref', 'run-1'))
        self.assertEqual((get['cpu_model'], get['reference_cpu_model']), ('CPU H', 'CPU R'))
        self.assertAlmostEqual(get['ratio'], 510 / 200)
        self.assertEqual(report['steps_compared_across_runs'], ['stock-exam'])
        search = self.rows(report, 'search-hash', 'index, 1 connections', 'throughput')[0]
        self.assertFalse(search['compared_across_runs'])
        self.assertIn('Compared across runs: stock-exam', improve.markdown(report))
        self.assertIn('competitors from run-ref', improve.markdown(report))
        alone = improve.rank(improve.Source(self.root))
        self.assertEqual(alone['steps_needing_their_reference'], {'stock-exam': 'run-ref'})
        self.assertTrue(all(row['loss'] == float('inf') for row in alone['comparisons'] if row['step'] == 'stock-exam'))
        other = Path(self.folder.name) / 'run-other'
        make_run(other)
        wrong = improve.rank(improve.Source(self.root), reference=improve.Source(other))
        self.assertEqual(wrong['steps_needing_their_reference'], {'stock-exam': 'run-ref'})
        write(self.root / 'match-calibration/rep-01/result.json', dict(host_differs=True, findings=['the CPU model differs'], reference=dict(run='run-ref')))
        flagged = improve.rank(improve.Source(self.root), reference=improve.Source(reference))
        self.assertTrue(flagged['calibration']['host_differs'])
        self.assertIn('this host differs from the reference run: the CPU model differs', improve.markdown(flagged))

    def test_each_borrowed_step_compares_with_the_run_its_result_names(self):
        first, second = Path(self.folder.name) / 'run-a', Path(self.folder.name) / 'run-b'
        for root, cpu in ((first, 'CPU A'), (second, 'CPU B')):
            make_run(root)
            write(root / 'summary.json', dict(preflight=dict(host=dict(cpu=dict(model=[cpu], microcode=['1']))), stages={}))
        text = io.StringIO()
        writer = csv.DictWriter(text, fieldnames=FIELDS, lineterminator='\n')
        writer.writeheader()
        for case, targets in OPS.items():
            for target, values in targets.items():
                for repetition, ops in enumerate(values, 1):
                    writer.writerow(dict(case=case, name=case.upper(), suite='testbed', target=target, repetition=repetition, state='successful',
                                         ops_per_sec=ops * 3, p99_ms=P99[case][target]))
        write(second / 'stock-exam/benchmark/results/measurements.csv', text.getvalue())
        text = io.StringIO()
        writer = csv.DictWriter(text, fieldnames=FIELDS, lineterminator='\n')
        writer.writeheader()
        for case in OPS:
            for repetition in (1, 2):
                writer.writerow(dict(case=case, name=case.upper(), suite='testbed', target='eski-docker', repetition=repetition, state='successful',
                                     ops_per_sec=1200, p99_ms=0.1))
        write(self.root / 'stock-exam/benchmark/results/measurements.csv', text.getvalue())
        write(self.root / 'stock-exam/result.json', dict(competitors_from_reference=dict(run='run-b')))
        level = dict(connections=1, successful_requests_per_s=1600, by_shape=dict(term=dict(latency_us=dict(p99=35))))
        write(self.root / 'search-hash/rep-01/run/summary.json', dict(schema='eski-baseline-search-v1', competitors_from_reference=dict(run='run-a'),
                                                                     rows=[dict(rep=1, target='eski', variant='index', levels=[level])]))
        write(self.root / 'stock-fill/result.json', dict(reference_not_used=dict(run='run-a', reason='the reference filled other keys'),
                                                         engines=[dict(target='eski', status='valid', bytes_per_key_rss=120.0),
                                                                  dict(target='redis', status='valid', bytes_per_key_rss=100.0)]))
        borrowed = lambda run: dict(source='reference', run=run)
        stages = {'stock-exam': dict(kind='baseline', area='stock', exit_code=0, competitors=borrowed('run-a')),
                  'search-hash': dict(kind='baseline', area='search-hash', exit_code=0, competitors=borrowed('run-a')),
                  'stock-fill': dict(kind='baseline', area='memory', exit_code=0, competitors=borrowed('run-a'))}
        write(self.root / 'summary.json', dict(preflight=dict(host=dict(cpu=dict(model=['CPU H'], microcode=['2']))), stages=stages,
                                               plan=dict(profile='match')))
        for order in ((first, second), (second, first)):
            report = improve.rank(improve.Source(self.root), reference=[improve.Source(path) for path in order])
            get = self.rows(report, 'stock-exam', 'get64-p1', 'throughput')[0]
            self.assertEqual((get['reference_run'], get['reference_cpu_model'], get['cpu_model']), ('run-b', 'CPU B', 'CPU H'))
            self.assertEqual(get['best_value'], 600)
            self.assertAlmostEqual(get['ratio'], 1200 / 600)
            search = self.rows(report, 'search-hash', 'index, 1 connections', 'throughput')[0]
            self.assertTrue(search['compared_across_runs'])
            self.assertEqual((search['reference_run'], search['reference_cpu_model'], search['best']), ('run-a', 'CPU A', 'redis-search'))
            fill = [row for row in report['comparisons'] if row['step'] == 'stock-fill']
            self.assertTrue(fill and not any(row['compared_across_runs'] for row in fill))
            self.assertEqual(report['competitors_by_step'], {'search-hash': 'run-a', 'stock-exam': 'run-b'})
            self.assertEqual(sorted(row['run'] for row in report['references']), ['run-a', 'run-b'])
            self.assertIsNone(report['reference'])
            self.assertEqual(report['steps_needing_their_reference'], {})
            text = improve.markdown(report)
            self.assertIn('Compared across runs: search-hash, Eski from run-1 (CPU CPU H) against the competitors of run-a (CPU CPU A).', text)
            self.assertIn('Compared across runs: stock-exam, Eski from run-1 (CPU CPU H) against the competitors of run-b (CPU CPU B).', text)
        alone = improve.rank(improve.Source(self.root), reference=improve.Source(first))
        self.assertEqual(alone['steps_needing_their_reference'], {'stock-exam': 'run-b'})
        self.assertEqual(alone['reference'], dict(run='run-a', cpu_model='CPU A'))
        out = Path(self.folder.name) / 'ranked'
        done = subprocess.run([sys.executable, '-IB', str(HERE / 'improve_report.py'), 'rank', str(self.root), '--reference', str(first),
                               '--reference', str(second), '--out', str(out)], capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(json.loads((out / 'improve.json').read_text())['competitors_by_step'], {'search-hash': 'run-a', 'stock-exam': 'run-b'})

    def test_a_client_limited_search_level_is_noted(self):
        level = lambda rate, limited: dict(connections=8, successful_requests_per_s=rate, client_limited=limited, by_shape={})
        write(self.root / 'search-hash/rep-01/run/summary.json', dict(schema='eski-baseline-search-v1', rows=[
            dict(target='eski', variant='index', levels=[level(1000, True)]), dict(target='redis-search', variant='index', levels=[level(800, False)])]))
        write(self.root / 'search-hash/rep-02/run/summary.json', dict(schema='eski-baseline-search-v1', rows=[
            dict(target='eski', variant='index', levels=[level(1000, True)]), dict(target='redis-search', variant='index', levels=[level(800, True)])]))
        report = improve.rank(improve.Source(self.root))
        row = self.rows(report, 'search-hash', 'index, 8 connections', 'throughput')[0]
        self.assertEqual(row['client_limited'], 3)
        self.assertIn('client limited in 3 repetitions', improve.markdown(report))

    def test_the_calibration_reads_the_cpu_model_of_a_real_host_record(self):
        rented = load('rented_run_for_cpu', HERE / 'rented_run.py')
        calibration = load('match_calibration_for_cpu', HERE.parent / 'bench/match_calibration.py')
        host = rented.host_fingerprint({0}, self.root)
        write(self.root / 'summary.json', dict(preflight=dict(host=host), qualified=True, settings=dict(revision='r'), plan=dict(profile='full')))
        record = improve.reference(improve.Source(self.root))['reference']
        self.assertIsInstance(record['cpu_model'], str)
        same = calibration.cpu_model()
        self.assertEqual(same, record['cpu_model'])
        findings, verdict = calibration.compare(record, record['calibration']['ops_per_sec'], record['noise_floor'], same)
        self.assertEqual(findings, [])
        cpuinfo = Path(self.folder.name) / 'cpuinfo'
        cpuinfo.write_text('processor\t: 0\nmodel name\t: CPU B\nprocessor\t: 1\nmodel name\t: CPU A\nmodel name\t: CPU B\n')
        self.assertEqual(calibration.cpu_model(cpuinfo), 'CPU A; CPU B')
        findings, _ = calibration.compare(dict(record, cpu_model=dict(model=['CPU B', 'CPU A'], microcode=['0x1'])), record['calibration']['ops_per_sec'],
                                          record['noise_floor'], 'CPU A; CPU B')
        self.assertEqual(findings, [])
        findings, _ = calibration.compare(dict(record, cpu_model='CPU C'), record['calibration']['ops_per_sec'], record['noise_floor'], 'CPU A; CPU B')
        self.assertTrue(any('CPU model' in item for item in findings))
        findings, verdict = calibration.compare(dict(record, noise_floor=None), record['calibration']['ops_per_sec'], 0.03, same)
        self.assertEqual((findings, verdict['width']), ([], 0.03))
        self.assertIn('no A/A noise floor', verdict['note'])

    def test_rows_without_a_valid_eski_or_competitor_measurement_rank_first(self):
        text = io.StringIO()
        writer = csv.DictWriter(text, fieldnames=FIELDS, lineterminator='\n')
        writer.writeheader()
        for case in ('get64-p1', 'set64-p1', 'ping-p1'):
            for target in ('eski', 'redis', 'valkey', 'dragonfly'):
                broken = (case == 'set64-p1' and target == 'eski') or (case == 'ping-p1' and target != 'eski')
                writer.writerow(dict(case=case, name=case, suite='testbed', target=target, repetition=1, state='failed' if broken else 'successful',
                                     ops_per_sec='' if broken else 100, p99_ms='' if broken else 1))
        write(self.root / 'stock-exam/benchmark/results/measurements.csv', text.getvalue())
        level = lambda rate: dict(connections=1, successful_requests_per_s=rate, by_shape={})
        write(self.root / 'search-hash/rep-01/run/summary.json', dict(schema='eski-baseline-search-v1', rows=[
            dict(target='eski', variant='index', levels=[level(0)]), dict(target='redis-search', variant='index', levels=[level(800)])]))
        report = improve.rank(improve.Source(self.root))
        first = [(row['step'], row['case'], row['quantity']) for row in report['comparisons'] if row['loss'] == float('inf')]
        self.assertIn(('stock-exam', 'set64-p1', 'throughput'), first)
        self.assertIn(('stock-exam', 'ping-p1', 'throughput'), first)
        self.assertIn(('search-hash', 'index, 1 connections', 'throughput'), first)
        self.assertEqual([row['rank'] for row in report['comparisons'][:len(first)]], list(range(1, len(first) + 1)))
        self.assertTrue(all(row['loss'] == float('inf') for row in report['comparisons'][:len(first)]))
        broken = self.rows(report, 'stock-exam', 'set64-p1', 'throughput')[0]
        self.assertIn('Eski had no valid measurement', broken['missing'])
        self.assertIsNone(broken['ratio'])
        alone = self.rows(report, 'stock-exam', 'ping-p1', 'throughput')[0]
        self.assertTrue(any(note.startswith('no competitor had a valid measurement') for note in alone['missing']))
        self.assertIn('Eski had no valid measurement', improve.markdown(report))
        portable = improve.portable(report)
        json.dumps(portable, allow_nan=False)
        self.assertTrue(portable['comparisons'][0]['loss_infinite'])

    def test_a_measured_reference_step_names_its_excluded_competitor_cells(self):
        reference = Path(self.folder.name) / 'run-ref'
        make_run(reference)
        write(reference / 'summary.json', dict(preflight=dict(host=dict(cpu=dict(model=['CPU R'], microcode=['1']))), stages={}))
        text = io.StringIO()
        writer = csv.DictWriter(text, fieldnames=FIELDS, lineterminator='\n')
        writer.writeheader()
        excluded = []
        for case, targets in OPS.items():
            for target, values in targets.items():
                for repetition, ops in enumerate(values, 1):
                    bad = target != 'eski' and (case == 'mixed64-p16' or target == 'redis')
                    writer.writerow(dict(case=case, name=case.upper(), suite='testbed', target=target, repetition=repetition,
                                         state='invalid' if bad else 'successful', ops_per_sec='' if bad else ops, p99_ms=P99[case][target]))
                    if bad:
                        excluded.append(dict(workload=case, target=target, repetition=repetition, state='invalid', reasons=['throughput_collapse']))
        write(reference / 'stock-spec/benchmark/results/measurements.csv', text.getvalue())
        write(reference / 'stock-spec/result.json', dict(qualifying=True, measured=dict(excluded=len(excluded), valid=16 - len(excluded), cases=16,
                                                                                         list='phases.benchmark.excluded'),
                                                         phases=dict(benchmark=dict(excluded=excluded))))
        write(reference / 'stock-fill/result.json', dict(engines=[
            dict(target='redis', status='valid', bytes_per_key_rss=100.0, bytes_per_key_peak_rss=110.0),
            dict(target='valkey', status='valid', bytes_per_key_rss=105.0, bytes_per_key_peak_rss=120.0),
            dict(target='dragonfly', status='valid', bytes_per_key_rss=90.0, bytes_per_key_peak_rss=10.0)]))
        mine = io.StringIO()
        writer = csv.DictWriter(mine, fieldnames=FIELDS, lineterminator='\n')
        writer.writeheader()
        for case in OPS:
            for repetition in (1, 2):
                writer.writerow(dict(case=case, name=case.upper(), suite='testbed', target='eski-docker', repetition=repetition, state='successful',
                                     ops_per_sec=500, p99_ms=0.1))
        write(self.root / 'stock-spec/benchmark/results/measurements.csv', mine.getvalue())
        write(self.root / 'stock-spec/result.json', dict(competitors_from_reference=dict(run='run-ref')))
        write(self.root / 'stock-fill/result.json', dict(engines=[dict(target='eski-docker', status='valid', bytes_per_key_rss=95.0,
                                                                      bytes_per_key_peak_rss=130.0)]))
        borrowed = dict(source='reference', run='run-ref')
        stages = {'stock-spec': dict(kind='baseline', area='stock', exit_code=0, competitors=borrowed),
                  'stock-fill': dict(kind='baseline', area='memory', exit_code=0, competitors=borrowed)}
        write(self.root / 'summary.json', dict(preflight=dict(host=dict(cpu=dict(model=['CPU H'], microcode=['2']))), stages=stages))
        report = improve.rank(improve.Source(self.root), reference=improve.Source(reference))
        get = self.rows(report, 'stock-spec', 'get64-p1', 'throughput')[0]
        self.assertEqual(get['best'], 'valkey')
        self.assertIn('redis (throughput_collapse) had no valid measurement in the reference run', get['missing'])
        self.assertEqual(get['not_valid'], {'redis': ['throughput_collapse']})
        mixed = self.rows(report, 'stock-spec', 'mixed64-p16', 'throughput')[0]
        self.assertIsNone(mixed['best'])
        self.assertEqual(mixed['loss'], float('inf'))
        self.assertEqual(mixed['eski_value'], 500)
        self.assertIn('no competitor had a valid measurement in the reference run: dragonfly (throughput_collapse), redis (throughput_collapse), '
                      'valkey (throughput_collapse)', mixed['missing'])
        self.assertTrue(all(row['loss'] == float('inf') for row in report['comparisons'][:2]))
        self.assertIn('mixed64-p16', [row['case'] for row in report['comparisons'][:2]])
        peak = self.rows(report, 'stock-fill', 'fill', 'bytes')
        peak = [row for row in peak if row['name'] == 'bytes_per_key_peak_rss'][0]
        self.assertEqual(peak['best'], 'redis')
        self.assertIn('dragonfly', peak['not_valid'])
        self.assertIn('peak resident per key below', peak['not_valid']['dragonfly'][0])
        markdown = improve.markdown(report)
        self.assertIn('redis (throughput_collapse) had no valid measurement in the reference run', markdown)
        self.assertIn('no competitor had a valid measurement in the reference run: dragonfly (throughput_collapse)', markdown)


    def test_fixed_rate_rows_compare_every_engine_at_the_same_rate(self):
        cell = lambda target, p99, valid=2, reasons=(): dict(workload='get64-p1', target=target, requests_per_s=294400, p99_ms_median=p99,
                                                             p99_ms_values=[p99, p99], valid_repetitions=valid, planned_repetitions=2,
                                                             client_limited=0, reasons=list(reasons))
        result = json.loads((self.root / 'stock-exam/result.json').read_text())
        result['fixed_rate'] = dict(source='the maximum-rate rows of this step', rates={'get64-p1': dict(requests_per_s=294400, per_connection=9200)},
                                    cells=[dict(cell('eski', 0.09), server_cpu_us_per_request_median=3.75), dict(cell('redis', 0.06), server_cpu_us_per_request_median=5.125),
                                           cell('valkey', 0.08), cell('dragonfly', None, 0, ['short_of_its_rate'])])
        write(self.root / 'stock-exam/result.json', result)
        report = improve.rank(improve.Source(self.root))
        row = self.rows(report, 'stock-exam', 'get64-p1, p99 at 294400 requests/s', 'p99')[0]
        self.assertEqual(row['best'], 'redis')
        self.assertAlmostEqual(row['ratio'], 1.5)
        self.assertEqual(row['fixed_rate']['requests_per_s'], 294400)
        self.assertIn('dragonfly (short_of_its_rate) had no valid measurement', '; '.join(row['missing']))
        self.assertIn('p99 at N requests/s', report['rule'])
        self.assertEqual(len(self.rows(report, 'stock-exam', 'get64-p1', 'p99')), 1)
        self.assertIn('server CPU per request in microseconds at this rate', '; '.join(row['missing']))
        self.assertIn('eski 3.75, redis 5.12', '; '.join(row['missing']))
        self.assertEqual(row['fixed_rate']['server_cpu_us_per_request']['redis'], 5.125)

    def test_a_sustained_window_replaces_the_short_p99_and_names_the_slowest_requests(self):
        slow = lambda shape, share: dict(requests=10, by_shape={shape: dict(requests=10)},
                                         examples_by_shape={shape: [dict(shape=shape, latency_us=900.0 * share, at_ms=512.5, cycle=0, request='JSON.SET k $ {}')]})
        level = lambda p99, valid=True, sustained=False, shape='set-document', share=1: dict(
            connections=8, successful_requests_per_s=100, by_shape={shape: dict(latency_us=dict(p99=p99))}, slowest=slow(shape, share),
            **(dict(window_seconds=40, window_valid=valid) if sustained else {}))
        write(self.root / 'json-commands/rep-01/run/summary.json', dict(schema='eski-baseline-search-v1', sustained_seconds=40, rows=[
            dict(target='eski', variant='index', levels=[level(50)], sustained=[level(400, sustained=True, share=2)]),
            dict(target='redis-search', variant='index', levels=[level(60)], sustained=[level(100, sustained=True)])]))
        write(self.root / 'json-commands/rep-02/run/summary.json', dict(schema='eski-baseline-search-v1', sustained_seconds=40, rows=[
            dict(target='eski', variant='index', levels=[level(50)], sustained=[level(300, sustained=True)]),
            dict(target='redis-search', variant='index', levels=[level(60)], sustained=[level(5, valid=False, sustained=True)])]))
        report = improve.rank(improve.Source(self.root))
        self.assertEqual(self.rows(report, 'json-commands', 'set-document, index, 8 connections', 'p99'), [])
        row = self.rows(report, 'json-commands', 'set-document, index, 8 connections, sustained', 'p99')[0]
        self.assertEqual((row['eski_value'], row['best_value'], row['best_valid'], row['best_planned']), (350, 100, 1, 2))
        self.assertIn('sustained window', '; '.join(row['missing']))
        eski = row['slowest_one_percent']['eski']
        self.assertEqual(eski['requests'], 20)
        self.assertEqual(eski['shapes'], [dict(shape='set-document', share=1.0)])
        self.assertEqual(eski['examples'][0]['latency_us'], 1800.0)
        markdown = improve.markdown(report)
        self.assertIn("Eski's slowest 1% of all requests at this level (20 over the repetitions), by shape: set-document 100%", markdown)
        self.assertIn('JSON.SET k $ {}', markdown)
        throughput = self.rows(report, 'json-commands', 'index, 8 connections, sustained', 'throughput')[0]
        self.assertEqual(throughput['best_valid'], 1)
        self.assertEqual(len(self.rows(report, 'json-commands', 'index, 8 connections', 'throughput')), 1)

    def sustained_run(self, eski, competitor):
        level = lambda p99, why=None, sustained=False: dict(connections=8, successful_requests_per_s=100, by_shape={'merge': dict(latency_us=dict(p99=p99))},
                                                           **(dict(window_seconds=60, window_valid=why is None) if sustained else {}),
                                                           **(dict(window_invalid=why) if why else {}))
        write(self.root / 'json-commands/rep-01/run/summary.json', dict(
            schema='eski-baseline-search-v1', sustained_seconds=60, eski_container=dict(native=True, reason='no --eski-image-result was given'), rows=[
                dict(target='eski', variant='index', levels=[level(50)], sustained=[level(300, eski, True)]),
                dict(target='redis-search', variant='index', levels=[level(60)], sustained=[level(5, competitor, True)])]))
        return improve.rank(improve.Source(self.root))

    def test_a_sustained_row_without_a_valid_competitor_window_is_not_ranked_as_a_loss(self):
        report = self.sustained_run(None, 'the competitor reported no index collections')
        sustained = [row for row in report['comparisons'] if row['case'].endswith(', sustained')]
        self.assertEqual(sorted((row['case'], row['quantity']) for row in sustained),
                         [('index, 8 connections, sustained', 'throughput'), ('merge, index, 8 connections, sustained', 'p99')])
        for row in sustained:
            self.assertIsNone(row['loss'], row['case'])
            self.assertIsNone(row['ratio'], row['case'])
            self.assertFalse(row['comparable'], row['case'])
            self.assertEqual(row['not_valid'], {'redis-search': ['1 sustained window not valid: the competitor reported no index collections']})
            self.assertIn('not compared and not ranked', '; '.join(row['missing']))
            self.assertIn('the competitor reported no index collections', '; '.join(row['missing']))
            self.assertNotIn('held no index collection', '; '.join(row['missing']))
        self.assertFalse([row['case'] for row in report['comparisons'] if row['loss'] is not None and math.isinf(row['loss'])])
        self.assertEqual({row['case'] for row in report['comparisons'][-2:]}, {row['case'] for row in sustained})
        self.assertTrue(all(row.get('comparable') is not False for row in report['comparisons'][:-2]))
        short = self.rows(report, 'json-commands', 'merge, index, 8 connections', 'p99')[0]
        self.assertAlmostEqual(short['ratio'], 50 / 60)
        self.assertIn('no --eski-image-result was given', '; '.join(short['missing']))
        count = self.rows(report, 'json-commands', 'index, 8 connections', 'throughput')[0]
        self.assertAlmostEqual(count['ratio'], 1.0)
        self.assertFalse(any(row['loss_infinite'] for row in improve.portable(report)['comparisons']))
        text = improve.markdown(report)
        self.assertIn('| merge, index, 8 connections, sustained |', text)
        self.assertIn('| index, 8 connections, sustained |', text)

    def test_a_window_that_is_not_valid_is_named_with_its_own_reason(self):
        exhausted = '2 connections reached the end of the window\'s plan of 9000000 requests before the window ended'
        report = self.sustained_run(exhausted, None)
        for case, quantity in (('index, 8 connections, sustained', 'throughput'), ('merge, index, 8 connections, sustained', 'p99')):
            row = self.rows(report, 'json-commands', case, quantity)[0]
            self.assertTrue(math.isinf(row['loss']), case)
            self.assertEqual(row['best'], 'redis-search')
            self.assertIn('Eski had no valid measurement', row['missing'])
            self.assertIn('Eski: 1 sustained window not valid: ' + exhausted, row['missing'])
        self.assertIn(exhausted, improve.markdown(report))
        unexplained = self.sustained_run(None, None)
        level = dict(connections=8, successful_requests_per_s=100, by_shape={}, window_seconds=60, window_valid=False)
        summary = json.loads((self.root / 'json-commands/rep-01/run/summary.json').read_text())
        summary['rows'][1]['sustained'] = [level, level]
        write(self.root / 'json-commands/rep-01/run/summary.json', summary)
        report = improve.rank(improve.Source(self.root))
        row = self.rows(report, 'json-commands', 'index, 8 connections, sustained', 'throughput')[0]
        self.assertEqual(row['not_valid'], {'redis-search': ['2 sustained windows not valid: the window is marked not valid without a reason']})
        self.assertTrue(all(row['loss'] is not None for row in unexplained['comparisons']))

    def test_the_native_note_sits_on_the_persistence_rows(self):
        report = improve.rank(improve.Source(self.root))
        persistence = [row for row in report['comparisons'] if row['step'] == 'persistence-engines']
        self.assertGreater(len(persistence), 2)
        for row in persistence:
            self.assertIn('the persistence comparison starts Eski natively', '; '.join(row['missing']), row['case'])
            self.assertIn('Eski ran as a native process and the competitors in containers', '; '.join(row['missing']), row['case'])
        others = [row for row in report['comparisons'] if row['step'] != 'persistence-engines']
        self.assertTrue(others)
        self.assertFalse([row['case'] for row in others if 'Eski ran as a native process' in '; '.join(row['missing'])])


if __name__ == '__main__':
    unittest.main()
