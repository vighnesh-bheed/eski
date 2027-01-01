import builtins
import csv
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
spec = importlib.util.spec_from_file_location('baseline_plan', HERE / 'baseline.py')
baseline = importlib.util.module_from_spec(spec)
spec.loader.exec_module(baseline)
PLACEHOLDER = re.compile(r'\{([a-z]+)\}')
KNOWN = {'dir', 'new', 'rep', 'json', 'port', 'odd', 'pid'}
MOVED = ('stock-exam', 'aof-append', 'change-log-append', 'graph-load', 'search-json', 'simulation-rate')


def context(profile='rehearsal', out=None):
    return dict(profile=profile, out=out or '/srv/run/run-1',
                binaries={key: '/srv/run/bin/' + key for key in baseline.BINARY_KEYS},
                server_cpus='2', client_cpus='4-7', control_cpus='3', ports=[17840, 17879],
                images={key: 'sha256:' + '%064x' % index for index, key in enumerate(baseline.IMAGE_KEYS, 1)},
                limits=dict(server_memory='8g', client_memory='2g', maxmemory=6442450944), python=[sys.executable, '-IB'],
                seeds=dict(first=8, count=256, steps=128))


def scripts(command):
    found = []
    for part in command:
        if re.fullmatch(r'(bench|test|tools)/[A-Za-z0-9_/.-]+\.(py|sh)', part):
            found.append(part)
    return found


WORKLOADS = ('get64-p1', 'mixed64-p16')


def reference_run(root, stages=None, cases=WORKLOADS, broken=(), cpu='CPU A', floor=None):
    root.mkdir(parents=True)
    text = io.StringIO()
    writer = csv.DictWriter(text, fieldnames=('case', 'name', 'target', 'repetition', 'state', 'ops_per_sec', 'p99_ms'), lineterminator='\n')
    writer.writeheader()
    for step in ('stock-exam', 'stock-multicore-2', 'stock-spec'):
        for case in cases:
            for target in ('eski', 'redis', 'valkey', 'dragonfly'):
                for repetition in (1, 2):
                    bad = (case, target) in broken
                    writer.writerow(dict(case=case, name=case, target=target, repetition=repetition, state='failed' if bad else 'successful',
                                         ops_per_sec='' if bad else 100 + repetition, p99_ms=1))
        (root / step / 'benchmark/results').mkdir(parents=True)
        (root / step / 'benchmark/results/measurements.csv').write_text(text.getvalue())
    (root / 'stock-fill').mkdir()
    (root / 'stock-fill/result.json').write_text(json.dumps(dict(fill_keys=20000, engines=[dict(target=target, status='valid') for target in
                                                                                          ('eski', 'redis', 'valkey', 'dragonfly')])))
    (root / 'search-hash/rep-01/run').mkdir(parents=True)
    (root / 'search-hash/rep-01/run/summary.json').write_text(json.dumps(dict(schema='eski-baseline-search-v1', exit_code=0, rows=[
        dict(target='eski', variant='index', levels=[dict(connections=1)]), dict(target='redis-search', variant='index', levels=[dict(connections=1)])])))
    (root / 'search-json/rep-01/run').mkdir(parents=True)
    (root / 'search-json/rep-01/run/summary.json').write_text(json.dumps(dict(exit_code=0, rows=[
        dict(target='eski', successful_requests_per_s=1), dict(target='redis-search', successful_requests_per_s=1)])))
    (root / 'persistence-engines/rep-01/run').mkdir(parents=True)
    (root / 'persistence-engines/rep-01/run/summary.json').write_text(json.dumps(dict(schema='eski-baseline-persistence-v1', exit_code=0, rows=[
        dict(target='valkey', kind='snapshot')])))
    if floor is not None:
        (root / 'noise-floor/rep-01').mkdir(parents=True)
        (root / 'noise-floor/rep-01/result.json').write_text(json.dumps(dict(floor=dict(workloads=dict(w=dict(floor=floor, verdict='ok'))))))
    rows = {name: dict(kind='baseline', exit_code=0, method_version=baseline.METHOD_VERSIONS[name])
            for name in ('stock-exam', 'stock-spec', 'stock-fill', 'search-hash', 'search-json', 'persistence-engines')}
    rows['stock-multicore-2'] = dict(kind='baseline', exit_code=0)
    rows.update(stages or {})
    (root / 'summary.json').write_text(json.dumps(dict(stages=rows, preflight=dict(host=dict(cpu=dict(model=[cpu], microcode=['0x1']))),
                                                       settings=dict(revision='r'), plan=dict(profile='full'), qualified=True)))
    return str(root)


class ReferenceTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.base = Path(self.folder.name)

    def tearDown(self):
        self.folder.cleanup()

    def plan(self, profile='full', **options):
        reference = reference_run(self.base / 'run-ref', **options)
        given = dict(context(profile), reference=reference, server_cpus='1', client_cpus='2-5', control_cpus='6', spare_cpus='7')
        return {row['name']: row for row in baseline.steps(given)}, reference, given

    def test_without_a_reference_every_step_measures_its_competitors(self):
        rows = {row['name']: row for row in baseline.steps(context('full'))}
        for name in baseline.METHOD_VERSIONS:
            if name in rows:
                self.assertEqual(rows[name]['competitors']['source'], 'this run', name)
                self.assertNotIn('--reference-run', rows[name]['command'], name)
        self.assertNotIn(baseline.CALIBRATION_STEP, rows)

    def test_a_complete_reference_step_is_reused_and_a_missing_one_is_measured(self):
        rows, reference, _ = self.plan()
        names = list(rows)
        self.assertEqual(names[0], baseline.CALIBRATION_STEP)
        calibration = rows[baseline.CALIBRATION_STEP]['command']
        self.assertEqual(calibration[calibration.index('--reference-run') + 1], reference)
        for name in ('stock-exam', 'stock-spec', 'stock-fill', 'search-hash'):
            command = rows[name]['command']
            self.assertEqual(rows[name]['competitors']['source'], 'reference', name)
            self.assertEqual(rows[name]['competitors']['run'], 'run-ref')
            self.assertEqual(command[command.index('--reference-run') + 1], reference, name)
            self.assertEqual(command[command.index('--reference-step') + 1], name, name)
        for name in ('vector-search', 'vector-sets', 'hybrid'):
            self.assertEqual(rows[name]['competitors']['source'], 'this run', name)
            self.assertIn('no timed step', rows[name]['competitors']['reason'])
        self.assertEqual(rows['search-json']['competitors']['source'], 'reference')
        self.assertIn('--reference-run', rows['search-json']['command'])
        self.assertEqual(rows['persistence-engines']['competitors']['source'], 'this run')
        self.assertIn('no measurement of redis', rows['persistence-engines']['competitors']['reason'])
        full = {row['name']: row for row in baseline.steps(dict(context('full'), server_cpus='1', client_cpus='2-5', control_cpus='6'))}
        self.assertLess(rows['stock-exam']['estimate_seconds'], full['stock-exam']['estimate_seconds'])
        self.assertEqual(rows['stock-exam']['command'][rows['stock-exam']['command'].index('--eski-rows') + 1], 'container')

    def test_a_partial_or_older_step_counts_as_missing(self):
        rows, _, _ = self.plan(stages={'stock-fill': dict(kind='baseline', exit_code=130, state='interrupted'),
                                       'stock-spec': dict(kind='baseline', exit_code=0, method_version=7)})
        self.assertIn('did not finish', rows['stock-fill']['competitors']['reason'])
        self.assertIn('method version 7', rows['stock-spec']['competitors']['reason'])
        self.assertIn('method version 1', rows['stock-multicore-2']['competitors']['reason'])
        self.assertNotIn('--reference-run', rows['stock-fill']['command'])
        self.assertEqual(rows['stock-exam']['competitors']['source'], 'reference')

    def measured_spec(self, reference, bad, named=None, qualifying=True):
        root = Path(reference)
        text = io.StringIO()
        writer = csv.DictWriter(text, fieldnames=('case', 'name', 'target', 'repetition', 'state', 'ops_per_sec', 'p99_ms'), lineterminator='\n')
        writer.writeheader()
        excluded = []
        for case in WORKLOADS:
            for target in ('eski', 'redis', 'valkey', 'dragonfly'):
                for repetition in (1, 2):
                    broken = (case, target) in bad
                    writer.writerow(dict(case=case, name=case, target=target, repetition=repetition, state='invalid' if broken else 'successful',
                                         ops_per_sec='' if broken else 100, p99_ms=1))
                    if broken and (case, target) in (bad if named is None else named):
                        excluded.append(dict(id='%s-%s-%d' % (case, target, repetition), workload=case, target=target, repetition=repetition,
                                             state='invalid', reasons=['throughput_collapse']))
        (root / 'stock-spec/benchmark/results/measurements.csv').write_text(text.getvalue())
        count = 2 * len(bad)
        (root / 'stock-spec/result.json').write_text(json.dumps(dict(qualifying=qualifying, exit_code=1, measured=dict(
            excluded=count, valid=16 - count, cases=16, list='phases.benchmark.excluded'), phases=dict(benchmark=dict(excluded=excluded)))))
        summary = json.loads((root / 'summary.json').read_text())
        summary['stages']['stock-spec'] = dict(kind='baseline', exit_code=1, state='measured', method_version=baseline.METHOD_VERSIONS['stock-spec'],
                                               measured=dict(excluded=count, valid=16 - count, cases=16))
        (root / 'summary.json').write_text(json.dumps(summary))

    def test_a_measured_step_is_reused_cell_by_cell(self):
        reference = reference_run(self.base / 'run-ref')
        bad = (('get64-p1', 'dragonfly'), ('mixed64-p16', 'redis'), ('mixed64-p16', 'valkey'), ('mixed64-p16', 'dragonfly'))
        self.measured_spec(reference, bad)
        given = dict(context('full'), reference=reference, server_cpus='1', client_cpus='2-5', control_cpus='6', spare_cpus='7')
        rows = {row['name']: row for row in baseline.steps(given)}
        competitors = rows['stock-spec']['competitors']
        self.assertEqual(competitors['source'], 'reference')
        self.assertEqual(competitors['reference_state'], 'measured')
        self.assertEqual(competitors['cases'], sorted(WORKLOADS))
        self.assertEqual(competitors['not_valid_in_reference'], [dict(case=case, target=target, reasons=['throughput_collapse'])
                                                                 for case, target in sorted(bad)])
        self.assertIn('--reference-run', rows['stock-spec']['command'])
        found = [row['finding'] for row in baseline.findings(given) if row['steps'] == ['stock-spec']][0]
        self.assertIn('not measured again: dragonfly on get64-p1 (throughput_collapse); dragonfly on mixed64-p16', found)

    def test_a_measured_step_without_named_exclusions_or_qualification_counts_as_missing(self):
        reference = reference_run(self.base / 'run-ref')
        self.measured_spec(reference, (('get64-p1', 'dragonfly'), ('get64-p1', 'redis')), named=(('get64-p1', 'dragonfly'),))
        given = dict(context('full'), reference=reference, server_cpus='1', client_cpus='2-5', control_cpus='6')
        competitors = {row['name']: row for row in baseline.steps(given)}['stock-spec']['competitors']
        self.assertEqual(competitors['source'], 'this run')
        self.assertIn('redis on get64-p1 with no valid result and no exclusion', competitors['reason'])
        self.measured_spec(reference, (('get64-p1', 'dragonfly'),), qualifying=False)
        competitors = {row['name']: row for row in baseline.steps(given)}['stock-spec']['competitors']
        self.assertEqual(competitors['source'], 'this run')
        self.assertIn('did not finish (exit 1, state measured)', competitors['reason'])

    def test_a_fill_peak_below_its_resident_figure_is_an_invalid_cell(self):
        reference = reference_run(self.base / 'run-ref')
        engines = [dict(target=target, status='valid', bytes_per_key_rss=100.0, bytes_per_key_peak_rss=120.0) for target in ('eski', 'redis', 'valkey')]
        engines.append(dict(target='dragonfly', status='valid', bytes_per_key_rss=100.0, bytes_per_key_peak_rss=12.0))
        (Path(reference) / 'stock-fill/result.json').write_text(json.dumps(dict(fill_keys=20000, engines=engines)))
        given = dict(context('full'), reference=reference, server_cpus='1', client_cpus='2-5', control_cpus='6')
        competitors = {row['name']: row for row in baseline.steps(given)}['stock-fill']['competitors']
        self.assertEqual(competitors['source'], 'reference')
        cell = competitors['not_valid_in_reference']
        self.assertEqual([(row['case'], row['target'], row['field']) for row in cell], [('fill', 'dragonfly', 'bytes_per_key_peak_rss')])
        self.assertIn('peak resident per key below', cell[0]['reasons'][0])

    def test_a_step_with_a_case_missing_a_competitor_is_measured(self):
        rows, _, _ = self.plan(broken=(('mixed64-p16', 'valkey'),))
        self.assertEqual(rows['stock-exam']['competitors']['source'], 'this run')
        self.assertIn('mixed64-p16', rows['stock-exam']['competitors']['reason'])

    def test_a_reference_from_another_cpu_model_is_used_and_named(self):
        rows, _, given = self.plan(cpu='CPU Z')
        self.assertEqual(rows['stock-exam']['competitors']['cpu_model'], 'CPU Z')
        found = baseline.findings(given)
        self.assertTrue(any('reference run run-ref' in row['finding'] for row in found))

    def test_a_check_run_repeats_the_stock_steps_by_the_reference_floor(self):
        rows, _, _ = self.plan()
        for name in ('stock-exam', 'stock-multicore-2'):
            command = rows[name]['command']
            self.assertEqual(command[command.index('--repetitions') + 1], str(baseline.CHECK_STOCK_REPETITIONS), name)
        command = rows['search-hash']['command']
        self.assertEqual(command[command.index('--repetitions') + 1], '4')
        self.assertEqual(baseline.check_repetitions(dict(noise_floor=0.02, repetition_spread=0.03)), 3)
        self.assertEqual(baseline.check_repetitions(dict(noise_floor=None, repetition_spread=0.03)), 2)

    def test_the_match_profile_with_a_reference_keeps_its_steps(self):
        rows, _, given = self.plan('match')
        names = list(rows)
        self.assertEqual(names[0], baseline.CALIBRATION_STEP)
        self.assertTrue(set(names[1:]) <= set(baseline.MATCH_STEPS))
        self.assertEqual(rows['stock-exam']['competitors']['source'], 'reference')
        found = baseline.findings(given)
        self.assertTrue(any('no A/A noise floor' in row['finding'] for row in found))

    def two_runs(self, folder='first', older_stages=None):
        borrowed = {name: dict(kind='baseline', exit_code=0, method_version=baseline.METHOD_VERSIONS[name], competitors=dict(source='reference', run='run-old'))
                    for name in ('stock-exam', 'stock-spec', 'stock-fill', 'search-json')}
        newer = reference_run(self.base / folder / 'run-new', stages=dict(borrowed, **{'stock-multicore-2': dict(
            kind='baseline', exit_code=0, method_version=baseline.METHOD_VERSIONS['stock-multicore-2'])}))
        older = reference_run(self.base / folder / 'run-old', stages=dict({'search-hash': dict(kind='baseline', exit_code=0, method_version=1)},
                                                                 **(older_stages or {})))
        return newer, older

    def several(self, paths):
        given = dict(context('full'), reference=list(paths), server_cpus='1', client_cpus='2-5', control_cpus='6', spare_cpus='7')
        return {row['name']: row for row in baseline.steps(given)}, given

    def test_several_references_give_each_step_the_first_that_holds_it(self):
        newer, older = self.two_runs()
        rows, given = self.several([newer, older])
        for name, path, run in (('stock-exam', older, 'run-old'), ('stock-spec', older, 'run-old'), ('stock-fill', older, 'run-old'),
                                ('search-json', older, 'run-old'), ('stock-multicore-2', newer, 'run-new'), ('search-hash', newer, 'run-new')):
            competitors, command = rows[name]['competitors'], rows[name]['command']
            self.assertEqual((competitors['source'], competitors['run'], competitors['path']), ('reference', run, path), name)
            self.assertEqual(command[command.index('--reference-run') + 1], path, name)
            self.assertEqual(command[command.index('--reference-step') + 1], name, name)
        passed = rows['stock-exam']['competitors']['passed_over']
        self.assertEqual([row['run'] for row in passed], ['run-new'])
        self.assertEqual('the reference step took its own competitor numbers from another run, run-old', passed[0]['reason'])
        alone, _ = self.several([newer])
        self.assertIn('run-old; give that run as a later reference', alone['stock-exam']['competitors']['reason'])
        self.assertNotIn('passed_over', rows['stock-multicore-2']['competitors'])
        for name in ('vector-sets', 'persistence-engines'):
            competitors = rows[name]['competitors']
            self.assertEqual(competitors['source'], 'this run', name)
            self.assertNotIn('--reference-run', rows[name]['command'])
            self.assertEqual([row['run'] for row in competitors['passed_over']], ['run-new', 'run-old'], name)
            self.assertIn('run-new: ', competitors['reason'])
            self.assertIn('run-old: ', competitors['reason'])
        calibration = rows[baseline.CALIBRATION_STEP]['command']
        self.assertEqual(calibration[calibration.index('--reference-run') + 1], older)
        found = {tuple(row['steps']): row['finding'] for row in baseline.findings(given)}
        self.assertIn('the calibration compares with the reference run run-old, the run the stock exam', found[(baseline.CALIBRATION_STEP,)])
        self.assertIn('come from the reference run run-old', found[('stock-exam',)])
        self.assertIn('run-new passed over', found[('stock-exam',)])
        self.assertIn('come from the reference run run-new', found[('stock-multicore-2',)])
        self.assertIn('measured in this run: no reference holds it', found[('vector-sets',)])

    def test_the_order_of_several_references_decides_and_the_calibration_follows_the_workload(self):
        newer, older = self.two_runs()
        rows, _ = self.several([older, newer])
        self.assertNotIn('passed_over', rows['stock-exam']['competitors'])
        self.assertEqual(rows['stock-exam']['competitors']['run'], 'run-old')
        self.assertEqual(rows['stock-multicore-2']['competitors']['run'], 'run-new')
        self.assertIn('method version 1', rows['stock-multicore-2']['competitors']['passed_over'][0]['reason'])
        newer, older = self.two_runs('second', older_stages={'stock-exam': dict(kind='baseline', exit_code=0, method_version=7)})
        rows, given = self.several([newer, older])
        self.assertEqual(rows['stock-exam']['competitors']['source'], 'this run')
        calibration = rows[baseline.CALIBRATION_STEP]['command']
        self.assertEqual(calibration[calibration.index('--reference-run') + 1], newer)
        found = {tuple(row['steps']): row['finding'] for row in baseline.findings(given)}
        self.assertIn('run-new, the first reference whose stock exam measured the calibration workload', found[(baseline.CALIBRATION_STEP,)])

    def test_an_unreadable_reference_among_several_is_passed_over(self):
        newer, _ = self.two_runs()
        absent = str(self.base / 'absent')
        rows, given = self.several([absent, newer])
        self.assertEqual(rows['stock-multicore-2']['competitors']['run'], 'run-new')
        self.assertIn('cannot be read', rows['stock-multicore-2']['competitors']['passed_over'][0]['reason'])
        self.assertEqual(rows['stock-exam']['competitors']['source'], 'this run')
        self.assertTrue(any('cannot be read' in row['finding'] and 'consulted without it' in row['finding'] for row in baseline.findings(given)))
        with self.assertRaises(ValueError):
            baseline.steps(dict(context('full'), reference=[newer, 'relative/path']))

    def test_an_unreadable_reference_falls_back_to_full_measurement(self):
        given = dict(context('full'), reference=str(self.base / 'absent'))
        rows = {row['name']: row for row in baseline.steps(given)}
        self.assertEqual(rows['stock-exam']['competitors']['source'], 'this run')
        self.assertIn('cannot be read', rows['stock-exam']['competitors']['reason'])
        self.assertTrue(any('cannot be read' in row['finding'] for row in baseline.findings(given)))
        for bad in ('relative/path', 7):
            with self.assertRaises(ValueError):
                baseline.steps(dict(context('full'), reference=bad))
        with self.assertRaises(ValueError):
            baseline.steps(dict(context('full'), spare_cpus='2'))


class PlanTests(unittest.TestCase):
    def setUp(self):
        self.plans = {profile: baseline.steps(context(profile)) for profile in baseline.PROFILES}

    def test_names_are_unique_and_the_same_in_both_profiles(self):
        for profile, rows in self.plans.items():
            names = [row['name'] for row in rows]
            self.assertEqual(len(names), len(set(names)), profile)
            for name in names:
                self.assertRegex(name, baseline.NAME)
        self.assertEqual([r['name'] for r in self.plans['full']], [r['name'] for r in self.plans['rehearsal']])

    def test_every_area_is_covered_or_listed(self):
        covered = {row['area'] for row in self.plans['full']}
        for row in self.plans['full']:
            self.assertIn(row['area'], baseline.AREAS)
        listed = {key.split(':', 1)[0] for key in baseline.UNCOVERED}
        missing = set(baseline.AREAS) - covered - set(baseline.UNCOVERED_AREAS)
        self.assertEqual(missing, set())
        self.assertTrue(all(reason for reason in baseline.UNCOVERED.values()))
        self.assertTrue(listed)

    def test_the_candidate_reaches_the_image_step_only(self):
        rows = baseline.steps(dict(context('full'), candidate='/srv/candidate'))
        self.assertEqual([row['name'] for row in rows if '/srv/candidate' in row['command']], ['stock-image'])
        with self.assertRaises(ValueError):
            baseline.steps(dict(context('full'), candidate='candidate'))

    def test_an_earlier_engine_gets_its_own_checked_image_and_a_row_beside_the_present_one(self):
        plain = {row['name']: row for row in self.plans['full']}
        self.assertNotIn('--before', plain['search-mixed']['command'])
        self.assertFalse([name for name in plain if name.startswith('earlier-')])
        self.assertIn('--earlier search-workers=DIR', ' '.join(row['finding'] for row in baseline.findings(context('full'))))
        given = dict(context('full'), earlier={'search-workers': '/srv/earlier/a', 'scoped-log': '/srv/earlier/b'})
        self.assertNotIn('--earlier search-workers=DIR', ' '.join(row['finding'] for row in baseline.findings(given)))
        rows = {row['name']: row for row in baseline.steps(given)}
        self.assertEqual(rows['earlier-search-workers']['command'][-2:], ['--earlier', '/srv/earlier/a'])
        self.assertEqual(rows['earlier-scoped-log']['area'], 'change-log')
        self.assertLess(list(rows).index('earlier-search-workers'), list(rows).index('search-mixed'))
        mixed = rows['search-mixed']
        self.assertEqual(mixed['command'][mixed['command'].index('--before') + 1], '/srv/run/run-1/earlier-search-workers/eski')
        self.assertEqual(mixed['environment'][baseline.SERVER_IMAGES],
                         '/srv/run/run-1/stock-image/result.json:/srv/run/run-1/earlier-search-workers/result.json')
        self.assertEqual(rows['search-hash']['environment'][baseline.SERVER_IMAGES], '/srv/run/run-1/stock-image/result.json')
        self.assertGreater(mixed['estimate_seconds'], plain['search-mixed']['estimate_seconds'])
        for wrong in ({'unknown': '/x'}, {'scoped-log': 'relative'}, ['search-workers']):
            with self.assertRaises(ValueError):
                baseline.steps(dict(context('full'), earlier=wrong))

    def test_the_mixed_step_gives_every_engine_two_cpus_and_leaves_two_to_the_clients(self):
        command = next(row for row in self.plans['full'] if row['name'] == 'search-mixed')['command']
        driver = command[command.index('--') + 1:]
        server, client = (baseline.cpu_set(driver[driver.index(flag) + 1]) for flag in ('--server-cpus', '--client-cpus'))
        self.assertEqual(len(server), 2)
        self.assertGreaterEqual(len(client), 2)
        self.assertFalse(server & client)
        self.assertFalse((server | client) & {3})
        narrow = dict(context('full'), client_cpus='4-5')
        self.assertNotIn('search-mixed', [row['name'] for row in baseline.steps(narrow)])
        self.assertIn(['stock-multicore-2', 'search-mixed'], [row['steps'] for row in baseline.findings(narrow)])

    def test_the_moved_measurements_are_present(self):
        names = {row['name'] for row in self.plans['full']}
        for name in MOVED:
            self.assertIn(name, names)

    def test_every_command_points_at_a_file_that_exists(self):
        for profile, rows in self.plans.items():
            for row in rows:
                found = scripts(row['command'])
                self.assertTrue(found, row['name'])
                for script in found:
                    self.assertTrue((ROOT / script).is_file(), '%s: %s' % (row['name'], script))
                for part in row['command']:
                    for name in PLACEHOLDER.findall(part):
                        self.assertIn(name, KNOWN, row['name'])

    def test_fields_types_and_artifacts_inside_out(self):
        for profile, rows in self.plans.items():
            for row in rows:
                self.assertEqual(set(row) - {'method_version', 'competitors'}, {'name', 'area', 'command', 'artifact', 'timeout', 'environment', 'needs',
                                                                                 'estimate_seconds'})
                self.assertEqual('method_version' in row, row['name'] in baseline.METHOD_VERSIONS)
                self.assertTrue(all(isinstance(part, str) for part in row['command']))
                self.assertIsInstance(row['timeout'], int)
                self.assertIsInstance(row['estimate_seconds'], int)
                self.assertGreater(row['timeout'], row['estimate_seconds'])
                self.assertIsInstance(row['environment'], dict)
                self.assertTrue(set(row['needs']) <= set(baseline.IMAGE_KEYS))
                artifact = Path(row['artifact'])
                self.assertFalse(artifact.is_absolute())
                self.assertNotIn('..', artifact.parts)
                self.assertEqual(artifact.parts[0], row['name'])

    def test_steps_write_only_under_their_own_directory(self):
        out = context()['out']
        for row in self.plans['rehearsal']:
            command = row['command']
            for index, part in enumerate(command):
                if index and command[index - 1] == '--eski-image-result':
                    self.assertEqual(part, out + '/stock-image/result.json')
                    continue
                if part.startswith(out):
                    self.assertTrue(part == out or part.startswith(out + '/' + row['name']), '%s: %s' % (row['name'], part))

    def test_ports_stay_in_the_given_block(self):
        first, last = context()['ports']
        for row in self.plans['full']:
            command = row['command']
            for index, part in enumerate(command[:-1]):
                if part == '--port':
                    self.assertTrue(first <= int(command[index + 1]) <= last - 9, row['name'])
                if part == '--ports':
                    low, high = map(int, command[index + 1].split('-'))
                    self.assertTrue(first <= low <= high <= last, row['name'])

    def test_a_rehearsal_on_a_wide_host_plans_one_multicore_level_and_stays_under_its_bound(self):
        wide = dict(server_cpus='1', client_cpus='2-5', control_cpus='0', spare_cpus='6-9')
        rehearsal = baseline.steps(dict(context('rehearsal'), **wide))
        full = baseline.steps(dict(context('full'), **wide))
        self.assertIn('stock-multicore-4', [row['name'] for row in full])
        self.assertEqual([row['name'] for row in rehearsal if row['name'].startswith('stock-multicore')], ['stock-multicore-2'])
        self.assertLess(sum(row['estimate_seconds'] for row in rehearsal), 3600)

    def test_the_documented_hours_are_the_ones_of_the_plan(self):
        def hours(profile='full', **changes):
            given = {**context(profile), 'server_cpus': '1', 'client_cpus': '2-5', 'control_cpus': '6', 'spare_cpus': '7', **changes}
            return {row['name']: row['estimate_seconds'] for row in baseline.steps(given)}
        text = (ROOT / 'docs/baseline.md').read_text().partition('## Time and disk')[2].partition('## Not covered')[0]
        recorded = next(row for row in json.loads((ROOT / 'tools/recorded_durations.json').read_text())['records'] if row.get('plan_profile') == 'full')['plan']
        earlier = dict(earlier={'search-workers': '/e/a', 'scoped-log': '/e/b'})
        plan = hours(**earlier)
        figure = {name: recorded.get(name, seconds) for name, seconds in plan.items()}
        found = {name: cells for name, *cells in re.findall(r'(?m)^\| `([a-z0-9-]+)` \| ([\d.]+) \| ([\d.]+)(, not recorded yet)? \|$', text)}
        self.assertEqual(found, {name: ['%.1f' % (plan[name] / 3600), '%.1f' % (figure[name] / 3600), '' if name in recorded else ', not recorded yet'] for name in found})
        self.assertGreaterEqual({name for name in found}, {name for name, seconds in figure.items() if seconds >= 1800})
        rest = set(plan) - set(found)
        for line in ('| the other %d steps | %.1f | %.1f |' % (len(rest), sum(plan[name] for name in rest) / 3600, sum(figure[name] for name in rest) / 3600),
                     '| all %d steps | %.1f | %.1f |' % (len(plan), sum(plan.values()) / 3600, sum(figure.values()) / 3600),
                     '%d of these steps took %.1f hours' % (len(set(plan) & set(recorded)), sum(recorded[name] for name in plan if name in recorded) / 3600),
                     'has %d steps and adds up to %.1f hours' % (len(hours()), sum(hours().values()) / 3600),
                     '%.1f in all' % (sum(hours(**dict(earlier, spare_cpus='7-11')).values()) / 3600),
                     'adds up to %.1f hours on the same host' % (sum(hours('match').values()) / 3600),
                     '`vector-paths` is estimated at about %d minutes' % round(plan['vector-paths'] / 60)):
            self.assertIn(line, text)

    def test_the_kernel_comparison_is_counted_from_its_tool_and_can_be_required(self):
        module = baseline.paths_module()
        self.assertEqual(baseline.paths_work(baseline.SIZES['full']), dict(variants=3, kinds=2, cases=21, graphs=4, verified=41))
        listed = module.cases(8)
        self.assertEqual(sum(len(module.EFS) if case['graph'] else 1 for case in listed), 17 + 4 * 6)
        for profile in ('full', 'rehearsal'):
            for wanted in (False, True):
                [row] = [row for row in baseline.steps(dict(context(profile), require_vector_paths=wanted)) if row['name'] == baseline.PATHS_STEP]
                self.assertEqual('--require-comparison' in row['command'], wanted)
                argv = row['command'][row['command'].index('--') + 1:]
                args = module.parsed(argv[argv.index('bench/vectorset/paths.py') + 1:])
                self.assertEqual((args.rounds % len(module.ORDERS), args.require_comparison, args.recall), (0, wanted, 0.95))
        with self.assertRaisesRegex(ValueError, 'require_vector_paths'):
            baseline.steps(dict(context(), require_vector_paths='yes'))

    def test_rehearsal_is_smaller_than_full(self):
        full = sum(row['estimate_seconds'] for row in self.plans['full'])
        rehearsal = sum(row['estimate_seconds'] for row in self.plans['rehearsal'])
        self.assertLess(rehearsal * 10, full)
        self.assertLess(rehearsal, 3600)

    def test_calling_steps_has_no_side_effects(self):
        with tempfile.TemporaryDirectory() as folder:
            out = str(Path(folder) / 'never-created')
            refuse = mock.Mock(side_effect=AssertionError('side effect'))
            with mock.patch.object(builtins, 'open', refuse), mock.patch.object(subprocess, 'Popen', refuse), \
                    mock.patch.object(os, 'mkdir', refuse), mock.patch.object(os, 'makedirs', refuse), mock.patch.object(os, 'system', refuse):
                rows = baseline.steps(context('full', out))
            self.assertTrue(rows)
            self.assertFalse(Path(out).exists())
            self.assertEqual(os.listdir(folder), [])

    def test_invalid_contexts_are_refused(self):
        for change in (dict(profile='quick'), dict(out='relative'), dict(ports=[17840, 17850]), dict(python=[])):
            with self.assertRaises(ValueError):
                baseline.steps(dict(context(), **change))
        bad = context()
        del bad['seeds']
        with self.assertRaises(ValueError):
            baseline.steps(bad)
        bad = context()
        bad['images'] = dict(bad['images'], memtier=None)
        with self.assertRaises(ValueError):
            baseline.steps(bad)

    def test_preflight_context_with_nothing_resolved_still_plans(self):
        with tempfile.TemporaryDirectory() as folder:
            early = context('full', str(Path(folder) / 'not-yet'))
            early['images'] = {key: '' for key in baseline.IMAGE_KEYS}
            early['binaries'] = {key: str(Path(folder) / 'missing' / key) for key in baseline.BINARY_KEYS}
            rows = baseline.steps(early)
            self.assertEqual([r['name'] for r in rows], [r['name'] for r in self.plans['full']])
            self.assertEqual(os.listdir(folder), [])

    def test_names_avoid_the_coordinators_own(self):
        for row in self.plans['full']:
            self.assertNotIn(row['name'], baseline.RESERVED)
            self.assertFalse(row['name'].startswith(baseline.RESERVED_PREFIXES), row['name'])

    def test_controller_cpus_reach_the_steps_that_need_a_controller(self):
        for profile, rows in self.plans.items():
            for row in rows:
                command = row['command']
                if row['name'] in ('stock-exam', 'stock-multicore-2', 'stock-multicore-4', 'stock-spec', 'stock-fill', 'noise-floor', 'match-calibration'):
                    self.assertEqual(command[command.index('--control-cpus') + 1], '3', row['name'])
                    self.assertNotEqual(command[0], 'taskset', row['name'])
                else:
                    self.assertNotIn('--control-cpus', command, row['name'])
        for change in (dict(control_cpus='2'), dict(control_cpus='5'), dict(control_cpus=''), dict(control_cpus='x')):
            with self.assertRaises(ValueError, msg=str(change)):
                baseline.steps(dict(context(), **change))

    def test_downloads_name_the_archive_the_step_reads(self):
        text = (ROOT / 'bench/run.sh').read_text()
        version = re.search(r'^SPEC_VERSION="([^"]+)"$', text, re.MULTILINE)[1]
        digest = re.search(r'^SPEC_SHA256="([^"]+)"$', text, re.MULTILINE)[1]
        exam = (ROOT / 'bench/stock_exam.py').read_text()
        pins = (ROOT / baseline.VECTORDB_PINS).read_text()
        annb = (ROOT / baseline.ANN_PINS).read_text()
        names = {row['name'] for row in self.plans['full']}
        self.assertTrue(baseline.DOWNLOADS)
        for row in baseline.DOWNLOADS:
            self.assertEqual(set(row), {'name', 'url', 'sha256', 'path', 'steps'})
            self.assertTrue(row['path'].startswith('.build/downloads/') and '..' not in Path(row['path']).parts)
            self.assertTrue(set(row['steps']) <= names)
            if baseline.VECTORDB_STEP in row['steps']:
                self.assertIn(row['sha256'], pins)
                self.assertTrue(row['url'].startswith('https://huggingface.co/datasets/'))
                continue
            if baseline.ANN_STEP in row['steps']:
                self.assertIn(row['sha256'], annb)
                self.assertIn(row['url'], annb)
                continue
            self.assertIn(row['sha256'], exam)
            self.assertIn(row['url'], exam)
        spec = next(row for row in baseline.DOWNLOADS if 'stock-spec' in row['steps'])
        self.assertEqual(spec['sha256'], digest)
        self.assertIn('v%s.tar.gz' % version, spec['url'])
        self.assertEqual(spec['path'], '.build/downloads/redis-benchmarks-specification-%s.tar.gz' % version)
        for profile, rows in self.plans.items():
            command = next(row['command'] for row in rows if row['name'] == 'stock-spec')
            self.assertEqual(command[command.index('--spec-archive') + 1], spec['path'])

    def test_the_full_profile_cannot_be_softened(self):
        for row in self.plans['full']:
            command = row['command']
            self.assertNotIn('--advisory-gates', command, row['name'])
            self.assertFalse(any('rehearsal' in part for part in command), row['name'])
            self.assertEqual(command[command.index('--profile') + 1], 'full', row['name'])
            starts_eski = '/srv/run/bin/eski' in command and row['name'] != 'stock-image'
            self.assertEqual(row['environment'], {'ESKI_BENCH_SERVER_IMAGES': '/srv/run/run-1/stock-image/result.json',
                                                  'ESKI_BENCH_SERVER_MEMORY': '8g'} if starts_eski else {}, row['name'])
        for row in self.plans['rehearsal']:
            self.assertEqual(row['command'][row['command'].index('--profile') + 1], 'rehearsal', row['name'])

    def test_multicore_roles_on_an_eight_core_host(self):
        roles, reason = baseline.multicore_roles('1', '2-5', 2)
        self.assertEqual(roles, dict(server=[1, 2], client=[3, 4, 5]))
        self.assertEqual(baseline.multicore_roles('1', '2-5', 2, '7')[0], dict(server=[1, 2], client=[3, 4, 5, 7]))
        self.assertEqual(baseline.eski_keyspace_workers(2), 1)
        self.assertIsNone(reason)
        roles, reason = baseline.multicore_roles('1', '2-5', 4)
        self.assertIsNone(roles)
        self.assertIn('cannot be fair', reason)
        self.assertEqual(baseline.multicore_roles('0', '1-8', 4)[0], dict(server=[0, 1, 2, 3], client=[4, 5, 6, 7]))
        self.assertEqual(baseline.multicore_roles('0', '1-11', 2)[0], dict(server=[0, 1], client=[2, 3, 4, 5]))
        rows = baseline.steps(dict(context('full'), server_cpus='1', client_cpus='2-5', control_cpus='6'))
        names = [row['name'] for row in rows]
        self.assertIn('stock-multicore-2', names)
        self.assertNotIn('stock-multicore-4', names)
        found = baseline.findings(dict(context('full'), server_cpus='1', client_cpus='2-5', control_cpus='6'))
        self.assertEqual([row['steps'] for row in found], [['stock-multicore-4'], ['search-mixed'], ['change-log-append']])
        wide = [row['name'] for row in baseline.steps(dict(context('full'), server_cpus='0', client_cpus='1-8', control_cpus='9'))]
        self.assertIn('stock-multicore-4', wide)
        command = next(row['command'] for row in rows if row['name'] == 'stock-multicore-2')
        self.assertEqual(command[command.index('--threads') + 1], '2')
        self.assertEqual(command[command.index('--repetitions') + 1], str(baseline.SIZES['full']['multicore_repetitions']))

    def test_the_match_profile_is_the_head_to_head_steps_after_a_calibration(self):
        rows = self.plans['match']
        names = [row['name'] for row in rows]
        self.assertEqual(names[0], baseline.CALIBRATION_STEP)
        full = [row['name'] for row in self.plans['full']]
        self.assertEqual(names[1:], [name for name in full if name in baseline.MATCH_STEPS])
        self.assertFalse({row['area'] for row in rows} & {'trace', 'access', 'simulation'})
        for row in rows:
            command = row['command']
            self.assertNotIn('--advisory-gates', command, row['name'])
            self.assertEqual(command[command.index('--profile') + 1], 'full', row['name'])
        calibration = rows[0]['command']
        self.assertEqual(calibration[calibration.index('--reference') + 1], baseline.MATCH_REFERENCE)

    def test_every_repeated_comparison_passes_its_repetitions(self):
        flags = {'stock-exam': '--repetitions', 'stock-multicore-2': '--repetitions', 'stock-spec': '--spec-repetitions', 'search-hash': '--repetitions',
                 'search-by-design': '--repetitions', 'search-json': '--rounds', 'vector-sets': '--repetitions', 'persistence-engines': '--repetitions'}
        keys = {'stock-exam': 'exam_repetitions', 'stock-multicore-2': 'multicore_repetitions', 'stock-spec': 'spec_repetitions',
                'search-hash': 'search_repetitions', 'search-by-design': 'search_repetitions', 'search-json': 'json_rounds',
                'vector-sets': 'vset_repetitions', 'persistence-engines': 'engine_repetitions'}
        reference = dict(noise_floor=0.02, repetition_spread=0.01)
        with mock.patch.object(baseline, 'match_reference', lambda: reference):
            for profile in baseline.PROFILES:
                sizes = baseline.profile_sizes(profile, reference)
                rows = {row['name']: row['command'] for row in baseline.steps(context(profile))}
                for name, flag in flags.items():
                    command = rows[name]
                    self.assertEqual(command[command.index(flag) + 1], str(sizes[keys[name]]), '%s %s' % (profile, name))
                    if profile == 'match':
                        self.assertEqual(command[command.index(flag) + 1], '2', name)

    def test_the_match_repetitions_follow_the_noise_floor(self):
        self.assertEqual(baseline.match_repetitions(None), 4)
        self.assertEqual(baseline.match_repetitions(dict(noise_floor=0.02, repetition_spread=0.01)), 2)
        self.assertEqual(baseline.match_repetitions(dict(noise_floor=0.02, repetition_spread=0.03)), 3)
        self.assertEqual(baseline.match_repetitions(dict(noise_floor=0.02, repetition_spread=0.09)), 4)
        self.assertEqual(baseline.match_repetitions(dict(noise_floor=0, repetition_spread=0.01)), 4)
        self.assertEqual(baseline.match_repetitions(dict(noise_floor=True, repetition_spread=0.01)), 4)
        sizes = baseline.profile_sizes('match', dict(noise_floor=0.02, repetition_spread=0.01))
        for key in baseline.MATCH_REPEATED:
            self.assertEqual(sizes[key], 2, key)
        self.assertEqual(sizes['exam_test_seconds'], baseline.SIZES['full']['exam_test_seconds'])
        odd = baseline.profile_sizes('match', dict(noise_floor=0.02, repetition_spread=0.03))
        self.assertEqual((odd['exam_repetitions'], odd['search_repetitions'], odd['vset_repetitions']), (3, 4, 4))
        self.assertEqual(baseline.profile_sizes('match', None)['exam_repetitions'], 4)
        self.assertEqual(baseline.profile_sizes('match', None)['spec_repetitions'], baseline.SIZES['full']['spec_repetitions'])

    def test_the_shipped_reference_is_readable(self):
        record = baseline.match_reference()
        self.assertTrue(record is None or isinstance(record.get('noise_floor'), float))
        found = baseline.findings(context('match'))
        if record is None:
            self.assertIn([baseline.CALIBRATION_STEP], [row['steps'] for row in found])

    def test_images_named_by_needs_are_the_ones_the_command_uses(self):
        images = context()['images']
        for row in self.plans['full']:
            text = ' '.join(row['command'])
            for key in row['needs']:
                self.assertIn(images[key], text, row['name'])


if __name__ == '__main__':
    unittest.main()
