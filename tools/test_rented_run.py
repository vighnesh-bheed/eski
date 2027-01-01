import argparse
import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import types
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import rented_run

AREAS = ('stock', 'memory', 'search-hash', 'search-json', 'full-text', 'vector-search', 'hybrid', 'aggregate', 'json',
         'vector-sets', 'persistence', 'change-log', 'access', 'internal', 'simulation', 'trace')


def plan_module(rows, areas=AREAS, downloads=()):
    module = types.ModuleType('plan')
    module.AREAS = areas
    module.DOWNLOADS = downloads
    module.steps = lambda context: [dict(row) for row in rows]
    return module


def plan_row(name, area='stock', fail=False, measured=None, own_directory=False):
    report = {'exit_code': int(fail)}
    if measured:
        report['measured'] = measured
    artifact = f'{name}/result.json' if own_directory else f'plan/{name}.json'
    script = 'import json,sys,pathlib; p=pathlib.Path(sys.argv[1]); p.parent.mkdir(parents=True, exist_ok=%s); ' \
             'p.write_text(json.dumps(%r)); sys.exit(%d)' % (not own_directory, report, int(fail))
    return {'name': name, 'area': area, 'artifact': artifact, 'timeout': 60, 'environment': {},
            'needs': [], 'estimate_seconds': 1, 'command': [sys.executable, '-c', script, '{out}/' + artifact]}


def ready(rehearsal=False, plan=None):
    images = {key: {'name': key, 'id': 'sha256:' + '0' * 64} for key in
              ('redis', 'valkey', 'dragonfly', 'memtier', 'redis-search', 'search-reference', 'smoke-redis', 'memcached')}
    sizes = dict(rented_run.REHEARSAL_SIZES if rehearsal else rented_run.FULL_SIZES)
    return {'errors': [], 'timing_refusals': [], 'quiet_findings': [], 'sizes': sizes, 'rehearsal': rehearsal,
            'platform': {'system': 'Linux'}, 'source': {'revision': 'a' * 40, 'sha256': 'b' * 64},
            'tools': {'odin': {'path': '/bin/true', 'version': 'odin version ' + rented_run.ODIN_VERSION}},
            'interpreters': {}, 'images': images, 'boot_id_sha256': 'c' * 64,
            'input_files': {'expected': {'path': '/dev/null', 'sha256': 'd' * 64}},
            'settings': {'stock_limits': {'server_memory': '8g', 'client_memory': '2g', 'maxmemory': 1}},
            'plan': plan}


def arguments(out, **changes):
    values = dict(out=out, resume=None, revision='a' * 40, server_cpus='0', client_cpus='1', control_cpus='2', capture=None,
                  observed=None, expected=None, modern_python=None, llama_python=None, input_sums=None,
                  port_base=17840, min_free_gib=1, first_seed=8, seeds=2, steps=4, cycles=2, transactions=3,
                  plan_profile='rehearsal', only=None, skip=None, allow_unqualified=False, allow_noisy_host=False,
                  rehearsal=True)
    values.update(changes)
    return argparse.Namespace(**values)


class StubRun(rented_run.Run):
    fail = ()
    calls = None

    def step(self, name, args, timeout, artifact=None, extra=None, kind='correctness', inputs=None):
        self.calls.append((name, [str(part) for part in args]))
        if kind == 'baseline':
            command = [part.replace('{out}', str(self.out)) for part in args]
            return super().step(name, command, timeout, artifact, extra, kind, inputs)
        result = {'exit_code': int(name in self.fail)}
        for key, binary in rented_run.BUILD_OUTPUTS.items():
            if name == key:
                (self.bin / binary).write_text('stub ' + name)
        if name == 'virtual':
            result.update(sha256=rented_run.digest(self.worker), first_seed=self.sizes['first_seed'], seeds=self.sizes['seeds'],
                          completed_seeds=self.sizes['seeds'], steps=self.sizes['steps'], failures=[])
        elif name == 'native':
            result.update(sha256=rented_run.digest(self.server), recovered_cycles=self.sizes['cycles'], appendfsync='always',
                          acknowledged_transactions=self.sizes['cycles'] * self.sizes['transactions'])
        elif name == 'change-log-probe':
            result['rows'] = [{'change_log': flag, 'timed': False, 'fsync': 'always', 'writes': self.sizes['probe_writes'],
                               'dbsize': self.sizes['probe_writes'] + 1, 'all_writes_mirrored': True} for flag in (False, True)]
        elif name == 'search-json-probe':
            result.update(timed=False, rows=[{'target': target, 'checked_requests': 8} for target in ('eski', 'redis-search')])
        elif name == 'functional':
            steps = rented_run.required_functional_steps('light')
            result.update(profile='light', complete=not result['exit_code'], server_sha256=rented_run.digest(self.server),
                          planned=steps, steps=[{'step': step, 'exit_code': int(result['exit_code'] and step == steps[-1])} for step in steps])
        script = ['import json,sys', 'from pathlib import Path']
        if artifact:
            script += [f'out=Path({str(self.out / artifact)!r})', 'out.parent.mkdir(parents=True, exist_ok=True)',
                       f'out.write_text(json.dumps({result!r}))']
        script.append(f'sys.exit({result["exit_code"]})')
        return super().step(name, [sys.executable, '-IB', '-c', '\n'.join(script)], 30, artifact, extra, kind, inputs)


class RunStages(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.out = Path(self.folder.name)
        self.patches = [mock.patch.object(rented_run, 'source_fingerprint', lambda revision: 'b' * 64),
                        mock.patch.object(rented_run, 'probe', lambda command, input=None, timeout=20: 'sha256:' + '0' * 64)]
        for patch in self.patches:
            patch.start()

    def tearDown(self):
        for patch in self.patches:
            patch.stop()
        sys.stdout, sys.stderr = sys.__stdout__, sys.__stderr__
        self.folder.cleanup()

    def run_once(self, args, plan, fail=(), previous=None, state=None):
        StubRun.fail, StubRun.calls = fail, []
        with mock.patch.object(rented_run, 'load_plan', lambda: plan), contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            run = StubRun(args, state or ready(rehearsal=args.rehearsal, plan={'steps': []}), previous, log_output=False)
            code = run.execute()
        return run, code, [name for name, _ in StubRun.calls]

    def test_baseline_steps_are_independent_and_a_failed_one_completes_alone(self):
        plan = plan_module([plan_row('one'), plan_row('two', fail=True), plan_row('three', 'trace')])
        run, code, called = self.run_once(arguments(self.out), plan)
        self.assertEqual(code, 1)
        self.assertEqual(called[-3:], ['one', 'two', 'three'])
        self.assertTrue(run.passed('one') and run.passed('three') and not run.passed('two'))
        owed = [row for row in run.report['owed'] if row.get('kind') == 'baseline']
        self.assertEqual([row['stage'] for row in owed], ['two'])
        self.assertEqual(owed[0]['command'][-2:], ['--only', 'two'])
        self.assertTrue(Path(run.report['bundle']['main']['path']).is_file())
        plan = plan_module([plan_row('one'), plan_row('two'), plan_row('three', 'trace')])
        args = arguments(self.out, resume=run.out, only=['two'])
        again, code, called = self.run_once(args, plan, previous=run.out)
        self.assertEqual(code, 0)
        self.assertEqual(called, ['two'])
        self.assertEqual(len(again.report['stages']['two']['history']), 1)

    def test_correctness_failure_blocks_timing_unless_unqualified_is_allowed(self):
        plan = plan_module([plan_row('one')])
        run, code, called = self.run_once(arguments(self.out), plan, fail=('native',))
        self.assertEqual(code, 1)
        self.assertNotIn('one', called)
        self.assertIn('correctness is incomplete', ' '.join(run.report['timing']['blocked_by']))
        self.assertFalse(run.report['qualified'])
        self.assertIn('native', [row['stage'] for row in run.report['correctness']['failures']])
        run, code, called = self.run_once(arguments(self.out, allow_unqualified=True), plan, fail=('native',))
        self.assertIn('one', called)
        self.assertFalse(run.report['qualified'])
        self.assertEqual([row['stage'] for row in run.report['unqualified']['failures']], ['native'])
        self.assertFalse(run.report['stages']['one']['qualified'])

    def test_a_candidate_takes_the_place_of_the_release_build(self):
        plan = plan_module([plan_row('one')])
        stub = rented_run.hashlib.sha256(b'stub release-build').hexdigest()
        for value, code in ((stub, 0), ('f' * 64, 1)):
            with self.subTest(code):
                state = dict(ready(rehearsal=True, plan={'steps': []}), candidate={'binary_sha256': value})
                run, got, called = self.run_once(arguments(self.out, candidate=Path('/candidate')), plan, state=state)
                self.assertEqual(got, code)
                self.assertEqual(dict(StubRun.calls)['release-build'][2:5], [rented_run.STOCK_IMAGE, '--candidate', '/candidate'])
                self.assertEqual('functional' in called, not code)
                self.assertNotEqual(rented_run.identity(state), rented_run.identity(ready(rehearsal=True)))

    def test_a_step_with_an_earlier_engine_brings_the_image_of_that_engine(self):
        class Later(StubRun):
            def plan_steps(self):
                rows = super().plan_steps()
                for row in rows:
                    if row['name'] == 'one':
                        row['environment'] = {'ESKI_BENCH_SERVER_IMAGES': '%s/stock-image/result.json:%s/earlier-a/result.json' % (self.out, self.out)}
                return rows
        plan = plan_module([plan_row('stock-image'), plan_row('earlier-a'), plan_row('earlier-b'), plan_row('one')])
        with mock.patch.object(sys.modules[__name__], 'StubRun', Later):
            run, code, called = self.run_once(arguments(self.out, only=['one']), plan)
        self.assertEqual([name for name in called if name in ('stock-image', 'earlier-a', 'earlier-b', 'one')], ['stock-image', 'earlier-a', 'one'])

    def test_earlier_engines_reach_the_plan_and_the_identity_of_the_run(self):
        self.assertEqual(rented_run.earlier_engine('scoped-log=/srv/a=b'), ('scoped-log', '/srv/a=b'))
        for wrong in ('scoped-log', '=/srv/a', 'scoped-log='):
            with self.assertRaises(argparse.ArgumentTypeError):
                rented_run.earlier_engine(wrong)
        self.assertEqual(rented_run.earlier_engines(arguments(self.out)), {})
        for given in ([('scoped-log', '/srv/a')], [['scoped-log', '/srv/a']]):
            args = arguments(self.out, earlier=given)
            context = rented_run.plan_context(args, self.out, self.out, {}, {}, dict(first_seed=1, seeds=1, steps=1))
            self.assertEqual(context['earlier'], {'scoped-log': '/srv/a'})
        self.assertNotEqual(rented_run.identity(dict(ready(), earlier={'scoped-log': {'binary_sha256': 'a'}})),
                            rented_run.identity(dict(ready(), earlier={'scoped-log': {'binary_sha256': 'b'}})))

    def test_a_step_in_a_container_brings_the_image_step_with_it(self):
        contained = dict(plan_row('one'), environment={'ESKI_BENCH_SERVER_IMAGES': '/x'})
        plan = plan_module([plan_row('stock-image'), contained, plan_row('two')])
        run, code, called = self.run_once(arguments(self.out, only=['two']), plan)
        self.assertEqual([name for name in called if name in ('stock-image', 'one', 'two')], ['two'])
        run, code, called = self.run_once(arguments(self.out, only=['one']), plan)
        self.assertEqual([name for name in called if name in ('stock-image', 'one', 'two')], ['stock-image', 'one'])
        run, code, called = self.run_once(arguments(self.out, only=['two', 'one']), plan, previous=run.out)
        self.assertEqual([name for name in called if name in ('stock-image', 'one', 'two')], ['two'])

    def test_timing_first_times_before_correctness_and_records_the_outcome_after(self):
        plan = plan_module([plan_row('one'), plan_row('two')])
        run, code, called = self.run_once(arguments(self.out, timing_first=True), plan, fail=('functional',))
        builds = [name for name in called if name in rented_run.BUILDS]
        self.assertEqual(called[:len(builds)], builds)
        self.assertEqual(called[len(builds):len(builds) + 2], ['one', 'two'])
        self.assertLess(called.index('two'), called.index('functional'))
        self.assertLess(called.index('functional'), called.index('search-json-probe'))
        self.assertEqual(run.report['timing']['blocked_by'], [])
        self.assertFalse(run.report['timing']['correctness_complete'])
        self.assertFalse(run.report['stages']['one']['qualified'])
        self.assertIn('correctness incomplete', run.report['stages']['one']['unqualified_because'])
        after = run.report['correctness_after_timing']
        self.assertFalse(after['complete'])
        self.assertIn('functional', [row['stage'] for row in after['failures']])
        self.assertIn('--timing-first', run.report['unqualified']['reason'])
        self.assertTrue(run.report['settings']['timing_first'])
        plan = plan_module([plan_row('one'), plan_row('two'), plan_row('three')])
        restored = arguments(self.out, resume=run.out, timing_first=None)
        rented_run.complete_settings(restored, rented_run.parser()[1])
        self.assertTrue(restored.timing_first)
        again, code, called = self.run_once(arguments(self.out, resume=run.out, timing_first=True), plan, previous=run.out)
        self.assertEqual(called, ['three', 'functional'], again.report.get('error'))
        self.assertTrue(again.report['correctness_after_timing']['complete'])
        self.assertFalse(again.report['stages']['one']['qualified'])
        self.assertTrue(again.report['correctness']['complete'])
        command, _ = rented_run.parser()
        self.assertTrue(command.parse_args(['run', '--timing-first']).timing_first)
        self.assertIsNone(command.parse_args(['run']).timing_first)
        self.assertEqual(rented_run.TIMING_FIRST_ORDER[1], 'baseline steps')

    def test_resume_reruns_only_failed_stages_and_passes_the_functional_resume(self):
        plan = plan_module([plan_row('one')])
        run, code, called = self.run_once(arguments(self.out), plan, fail=('functional', 'virtual'))
        self.assertEqual(code, 1)
        again, code, called = self.run_once(arguments(self.out, resume=run.out), plan, previous=run.out)
        self.assertEqual(code, 0)
        self.assertEqual(called, ['functional', 'virtual', 'one'])
        functional = dict(StubRun.calls)['functional']
        self.assertEqual(functional[functional.index('--resume') + 1], str(run.out / 'functional'))
        self.assertEqual(functional[functional.index('--out') + 1], str(run.out / 'functional-2'))
        self.assertTrue(again.report['qualified'] is False and again.report['correctness']['complete'])

    def test_changed_expected_input_reruns_the_functional_stage_only(self):
        plan = plan_module([])
        expected = self.out / 'expected.json'
        expected.write_text('{"categories": []}\n')
        state = ready(rehearsal=True, plan={'steps': []})
        state['input_files']['expected'] = {'path': str(expected), 'sha256': rented_run.digest(expected)}
        run, code, called = self.run_once(arguments(self.out, expected=expected), plan, state=state)
        self.assertEqual(code, 0)
        expected.write_text('{"categories": [] }\n')
        state['input_files']['expected']['sha256'] = rented_run.digest(expected)
        again, code, called = self.run_once(arguments(self.out, expected=expected, resume=run.out), plan,
                                            previous=run.out, state=state)
        self.assertEqual(called, ['functional'])
        self.assertTrue((run.out / 'inputs/expected-2.json').is_file())
        self.assertEqual(code, 0)

    def test_a_step_measured_with_exclusions_is_kept_and_rerun_only_by_name(self):
        measured = {'excluded': 2, 'valid': 30, 'cases': 32, 'list': 'phases.benchmark.excluded'}
        plan = plan_module([plan_row('stock-exam', fail=True, measured=measured), plan_row('two')])
        run, code, called = self.run_once(arguments(self.out), plan)
        self.assertEqual(code, 0)
        row = run.report['stages']['stock-exam']
        self.assertEqual(row['state'], 'measured')
        self.assertEqual(row['measured']['listed_in'], 'plan/stock-exam.json, field phases.benchmark.excluded')
        owed = run.report['owed']
        self.assertEqual([(entry['stage'], entry['state'], entry.get('choice')) for entry in owed], [('stock-exam', 'measured', True)])
        self.assertIn('operator', owed[0]['note'])
        self.assertEqual(run.report['measured_with_exclusions']['stock-exam']['excluded'], 2)
        again, code, called = self.run_once(arguments(self.out, resume=run.out), plan, previous=run.out)
        self.assertEqual((code, called), (0, []))
        again, code, called = self.run_once(arguments(self.out, resume=run.out, only=['stock']), plan, previous=run.out)
        self.assertEqual(called, [])
        again, code, called = self.run_once(arguments(self.out, resume=run.out, only=['stock-exam']), plan, previous=run.out)
        self.assertEqual(called, ['stock-exam'])
        broken = {'excluded': 0, 'valid': 30, 'cases': 30, 'list': 'x'}
        run, code, called = self.run_once(arguments(self.out), plan_module([plan_row('stock-spec', fail=True, measured=broken)]))
        self.assertEqual(code, 1)
        self.assertNotIn('state', run.report['stages']['stock-spec'])

    def test_a_rerun_step_gets_a_fresh_directory_and_keeps_the_old_one(self):
        plan = plan_module([plan_row('one', fail=True, own_directory=True)])
        run, code, called = self.run_once(arguments(self.out), plan)
        self.assertEqual(code, 1)
        plan = plan_module([plan_row('one', own_directory=True)])
        again, code, called = self.run_once(arguments(self.out, resume=run.out, only=['one']), plan, previous=run.out)
        self.assertEqual((code, called), (0, ['one']))
        history = again.report['stages']['one']['history'][0]
        self.assertEqual((history['directory'], history['artifact']), ('one.attempt-1', 'one.attempt-1/result.json'))
        self.assertTrue((run.out / 'one.attempt-1/result.json').is_file() and (run.out / 'one/result.json').is_file())

    def test_the_rehearsal_plan_profile_never_qualifies_a_timed_step(self):
        plan = plan_module([plan_row('one')])
        state = ready(rehearsal=False, plan={'steps': []})
        for profile, because in (('rehearsal', ['rehearsal plan profile']), ('full', None), ('match', None)):
            args = arguments(self.out, rehearsal=False, plan_profile=profile)
            with mock.patch.object(rented_run.Run, 'correctness', lambda self: None), \
                    mock.patch.object(rented_run.Run, 'verify_outcomes', lambda self: None), \
                    mock.patch.object(rented_run.Run, 'baseline_gate', lambda self: (True, [])):
                run, code, called = self.run_once(args, plan, state=state)
            row = run.report['stages']['one']
            self.assertEqual(row['qualified'], because is None, profile)
            self.assertEqual(row.get('unqualified_because'), because)

    def test_plan_findings_are_checked_and_carried(self):
        module = plan_module([plan_row('one')])
        self.assertEqual(rented_run.plan_findings(module, {}), [])
        module.findings = lambda context: [{'steps': ['one'], 'finding': 'too few CPUs'}]
        self.assertEqual(rented_run.plan_findings(module, {}), [{'steps': ['one'], 'finding': 'too few CPUs'}])
        for bad in ([{'steps': 'one', 'finding': 'x'}], [{'steps': ['one']}], [{'steps': ['one'], 'finding': 'x', 'extra': 1}], {'steps': []}):
            module.findings = lambda context, bad=bad: bad
            with self.assertRaises(ValueError, msg=str(bad)):
                rented_run.plan_findings(module, {})
        self.assertIn('match', rented_run.parser()[0]._option_string_actions['--plan-profile'].choices)

    def test_a_rehearsal_refuses_the_full_size_match_profile(self):
        done = subprocess.run([sys.executable, '-IB', str(Path(rented_run.__file__)), 'run', '--rehearsal', '--plan-profile', 'match',
                               '--out', str(self.out), '--revision', 'a' * 40, '--server-cpus', '0', '--client-cpus', '1'],
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 2)
        self.assertIn('the match profile runs at full size', done.stderr)
        self.assertFalse(any(self.out.iterdir()) if self.out.exists() else False)

    def test_a_reference_reaches_the_plan_and_the_summary(self):
        reference = self.out / 'run-ref'
        reference.mkdir()
        (reference / 'summary.json').write_text(json.dumps({'stages': {}}))
        args = arguments(self.out, server_cpus='1', client_cpus='2-5', control_cpus='6', plan_profile='full', reference=reference,
                         spare_cpus='7', stock_native=True)
        context = rented_run.plan_context(args, self.out / 'run-x', self.out / 'run-x/bin', {key: '' for key in rented_run.PLAN_IMAGES},
                                          {'server_memory': '8g', 'client_memory': '2g', 'maxmemory': 1}, dict(rented_run.FULL_SIZES))
        self.assertEqual((context['reference'], context['spare_cpus'], context['stock_native']), ([str(reference)], '7', True))
        areas, steps = rented_run.checked_plan(rented_run.load_plan(), context)
        self.assertEqual(steps[0]['name'], 'match-calibration')
        exam = next(step for step in steps if step['name'] == 'stock-exam')
        self.assertEqual(exam['command'][exam['command'].index('--eski-rows') + 1], 'both')
        self.assertIn('stock-multicore-2', [step['name'] for step in steps])
        multicore = next(step for step in steps if step['name'] == 'stock-multicore-2')
        self.assertEqual(multicore['command'][multicore['command'].index('--spare-cpus') + 1], '7')
        command, _ = rented_run.parser()
        parsed = command.parse_args(['run', '--reference', str(reference), '--spare-cpus', '7', '--stock-native'])
        self.assertEqual((parsed.reference, parsed.spare_cpus, parsed.stock_native), ([reference], '7', True))
        self.assertIsNone(command.parse_args(['run']).stock_native)
        row = dict(plan_row('stock-exam'), method_version=1, competitors={'source': 'reference', 'run': 'run-ref'})
        run, code, called = self.run_once(arguments(self.out), plan_module([row, plan_row('two')]))
        self.assertEqual(run.report['stages']['stock-exam']['competitors'], {'source': 'reference', 'run': 'run-ref'})
        self.assertEqual(run.report['stages']['stock-exam']['method_version'], 1)
        self.assertEqual(run.report['competitors_from_reference'], {'stock-exam': 'run-ref'})
        self.assertEqual(run.report['competitor_cells_not_valid_in_reference'], {})
        self.assertIsNone(run.report['calibration'])
        cells = [{'case': 'w', 'target': 'dragonfly', 'reasons': ['throughput_collapse']}]
        row = dict(plan_row('stock-spec'), method_version=1, competitors={'source': 'reference', 'run': 'run-ref', 'not_valid_in_reference': cells})
        other = self.out / 'second'
        other.mkdir()
        run, code, called = self.run_once(arguments(other), plan_module([row, plan_row('two')]))
        self.assertEqual(run.report['competitor_cells_not_valid_in_reference'], {'stock-spec': cells})

    def test_several_references_keep_their_order_and_the_summary_names_the_run_of_each_result(self):
        newer, older = self.out / 'run-new', self.out / 'run-old'
        command, _ = rented_run.parser()
        parsed = command.parse_args(['run', '--reference', str(newer), '--reference', str(older)])
        self.assertEqual(parsed.reference, [newer, older])
        context = rented_run.plan_context(arguments(self.out, reference=parsed.reference), self.out / 'run-x', self.out / 'run-x/bin',
                                          {key: '' for key in rented_run.PLAN_IMAGES}, {'server_memory': '8g', 'client_memory': '2g', 'maxmemory': 1},
                                          dict(rented_run.FULL_SIZES))
        self.assertEqual(context['reference'], [str(newer), str(older)])
        self.assertEqual(rented_run.plan_context(arguments(self.out), self.out, self.out, {key: '' for key in rented_run.PLAN_IMAGES},
                                                 {'server_memory': '8g', 'client_memory': '2g', 'maxmemory': 1},
                                                 dict(rented_run.FULL_SIZES))['reference'], [])
        for stored, expected in (([str(newer), str(older)], [newer, older]), (str(older), [older])):
            previous = self.out / ('resume-%d' % len(expected))
            (previous / 'run-1').mkdir(parents=True)
            (previous / 'run-1/summary.json').write_text(json.dumps({'settings': {'reference': stored, 'revision': 'a' * 40}}))
            args = command.parse_args(['run', '--resume', str(previous / 'run-1')])
            rented_run.complete_settings(args, {})
            self.assertEqual(args.reference, expected)
        def writes(name, value):
            script = 'import json,sys,pathlib; p=pathlib.Path(sys.argv[1]); p.parent.mkdir(parents=True, exist_ok=True); p.write_text(json.dumps(%r))' % value
            return dict(plan_row(name), artifact=f'{name}/result.json', command=[sys.executable, '-c', script, '{out}/' + name + '/result.json'],
                        method_version=1, competitors={'source': 'reference', 'run': 'run-new'})
        rows = [writes('stock-exam', {'exit_code': 0, 'competitors_from_reference': {'run': 'run-old'}}),
                writes('stock-fill', {'exit_code': 0, 'reference_not_used': {'run': 'run-new', 'reason': 'the reference filled other keys'}}),
                writes('stock-spec', {'exit_code': 0})]
        run, code, called = self.run_once(arguments(self.out), plan_module(rows))
        self.assertEqual(run.report['competitors_from_reference'], {'stock-exam': 'run-old', 'stock-spec': 'run-new'})
        self.assertEqual(run.report['competitors_measured_after_all'], {'stock-fill': 'the reference filled other keys'})
        self.assertEqual(run.report['settings']['reference'], None)
        other = self.out / 'second'
        other.mkdir()
        run, code, called = self.run_once(arguments(other, reference=[newer, older]), plan_module([plan_row('two')]))
        self.assertEqual(run.report['settings']['reference'], [str(newer), str(older)])
        json.dumps(run.report)
        newer.mkdir()
        rows, issues = rented_run.reference_rows([newer, older, newer])
        self.assertEqual([row['kind'] for row in rows], ['directory', None, 'directory'])
        self.assertEqual(issues, [f'--reference {older} is neither a run directory nor a bundle', '--reference names the same run more than once'])

    def test_the_tree_plan_reports_an_unfair_multicore_level(self):
        module = rented_run.load_plan()
        context = rented_run.plan_context(arguments(self.out, server_cpus='1', client_cpus='2-5', control_cpus='6', plan_profile='full'),
                                          self.out / 'run-x', self.out / 'run-x/bin', {key: '' for key in rented_run.PLAN_IMAGES},
                                          {'server_memory': '8g', 'client_memory': '2g', 'maxmemory': 1}, dict(rented_run.FULL_SIZES))
        rented_run.checked_plan(module, context)
        found = rented_run.plan_findings(module, context)
        self.assertIn(['stock-multicore-4'], [row['steps'] for row in found])
        for profile in ('rehearsal', 'match'):
            areas, steps = rented_run.checked_plan(module, dict(context, profile=profile))
            self.assertTrue(steps)

    def test_noisy_host_and_tmpfs(self):
        plan = plan_module([plan_row('one')])
        state = ready(rehearsal=False, plan={'steps': []})
        state['quiet_findings'] = ['CPU 0 governor is powersave, not performance']
        args = arguments(self.out, rehearsal=False, plan_profile='full', modern_python=None)
        with mock.patch.object(rented_run.Run, 'correctness', lambda self: None), \
                mock.patch.object(rented_run.Run, 'verify_outcomes', lambda self: None):
            run, code, called = self.run_once(args, plan, state=state)
        self.assertIn('host is not quiet', ' '.join(run.report['timing']['blocked_by']))
        state['timing_refusals'] = ['the output directory is on tmpfs, where sync timings are meaningless']
        run, code, called = self.run_once(arguments(self.out, allow_noisy_host=True, allow_unqualified=True), plan, state=state)
        self.assertNotIn('one', called)
        self.assertIn('tmpfs', ' '.join(run.report['timing']['blocked_by']))


class Pieces(unittest.TestCase):
    def test_plan_contract_is_checked(self):
        good = plan_row('stock-get')
        rented_run.checked_plan(plan_module([good]), {})
        for change in ({'name': 'Bad_Name'}, {'name': 'functional'}, {'area': 'nowhere'}, {'artifact': '../x.json'},
                       {'artifact': '/abs.json'}, {'timeout': 0}, {'estimate_seconds': 1.5}, {'needs': ['postgres']},
                       {'command': 'echo'}, {'environment': {'A': 1}}):
            with self.assertRaises(ValueError, msg=str(change)):
                rented_run.checked_plan(plan_module([dict(good, **change)]), {})
        with self.assertRaisesRegex(ValueError, 'repeated'):
            rented_run.checked_plan(plan_module([good, good]), {})
        with self.assertRaisesRegex(ValueError, 'AREAS'):
            rented_run.checked_plan(plan_module([good], areas=['stock']), {})

    def test_the_controller_is_chosen_outside_both_roles_or_refused(self):
        self.assertEqual(rented_run.control_cpus(None, set(range(8)), {2}, {4, 5}), ('7', None))
        self.assertEqual(rented_run.control_cpus(None, {0, 1, 2}, {1}, {2}), ('0', None))
        self.assertIn('no CPU', rented_run.control_cpus(None, {1, 2}, {1}, {2})[1])
        self.assertIsNone(rented_run.control_cpus('6-7', set(range(8)), {2}, {4, 5})[1])
        for given in ('2', '5', '9', 'x'):
            self.assertIsNotNone(rented_run.control_cpus(given, set(range(8)), {2}, {4, 5})[1], given)

    def test_plan_downloads_are_checked(self):
        good = {'name': 'archive', 'url': 'https://example.org/a.tar.gz', 'sha256': 'a' * 64,
                'path': '.build/downloads/a.tar.gz', 'steps': ('stock-get',)}
        self.assertEqual(rented_run.plan_downloads(plan_module([], downloads=(good,)), ['stock-get'])[0]['steps'], ['stock-get'])
        for change in ({'url': 'http://example.org/a'}, {'sha256': 'b'}, {'path': '.build/a.tar.gz'}, {'path': '.build/downloads/../a'},
                       {'path': '/tmp/a'}, {'steps': ()}, {'steps': ('other',)}):
            with self.assertRaises(ValueError, msg=str(change)):
                rented_run.plan_downloads(plan_module([], downloads=(dict(good, **change),)), ['stock-get'])
        with self.assertRaisesRegex(ValueError, 'DOWNLOADS'):
            rented_run.plan_downloads(types.ModuleType('plan'))
        with tempfile.TemporaryDirectory() as folder:
            with mock.patch.object(rented_run, 'ROOT', Path(folder)):
                (Path(folder) / '.build/downloads').mkdir(parents=True)
                (Path(folder) / good['path']).write_text('x')
                state = rented_run.download_state(dict(good, sha256=rented_run.digest(Path(folder) / good['path'])))
                self.assertEqual(state, {'cached': True})
                self.assertFalse(rented_run.download_state(good)['cached'])

    def test_a_required_kernel_comparison_reaches_the_plan_and_refuses_a_processor_without_the_kernels(self):
        module = rented_run.load_plan()
        every = [*module.paths_module().BASE_FLAGS, 'avx512f', 'avx512bw', 'avx512_vnni', 'avx512_vpopcntdq', 'sse2']
        steps = [{'name': module.PATHS_STEP}]
        self.assertEqual(rented_run.paths_refusals(module, steps, every), [])
        for flag in ('avx2', 'avx512f', 'avx512bw', 'avx512_vnni', 'avx512_vpopcntdq'):
            [found] = rented_run.paths_refusals(module, steps, [name for name in every if name != flag])
            self.assertIn(f'the processor lacks {flag}, so vector-paths', found)
        self.assertIn('no step vector-paths', rented_run.paths_refusals(module, [], every)[0])
        options, defaults = rented_run.parser()
        self.assertIs(options.parse_args(['run', '--require-vector-paths']).require_vector_paths, True)
        with tempfile.TemporaryDirectory() as folder:
            run = Path(folder) / 'run-1'
            run.mkdir()
            rented_run.write_json(run / 'summary.json', {'settings': {'require_vector_paths': True}})
            resumed = options.parse_args(['run', '--resume', str(run)])
            rented_run.complete_settings(resumed, defaults)
            self.assertIs(resumed.require_vector_paths, True)
        for wanted in (None, True):
            context = rented_run.plan_context(arguments(Path('/srv/x'), require_vector_paths=wanted), Path('/srv/x'), Path('/srv/x/bin'), {}, {}, dict(rented_run.FULL_SIZES))
            self.assertIs(context['require_vector_paths'], bool(wanted))

    def test_call_graphs_without_perf_are_a_finding(self):
        with mock.patch.object(rented_run.shutil, 'which', lambda name: None):
            probe = rented_run.call_graph_probe()
        self.assertFalse(probe['permitted'])
        self.assertIn('not installed', probe['reason'])

    def test_the_planning_figure_comes_from_recorded_durations(self):
        steps = rented_run.required_functional_steps('full')
        record = {'profile': 'full', 'recorded': '2026-11-18', 'machine': {'cpu': 'a test machine', 'cpus': 'CPUs 0 to 3'},
                  'stages': {name: 10 for name in rented_run.BUILDS if name != 'debug-build'} | {'virtual': 20, 'native': 30,
                                                                                                 'change-log-probe': 1, 'search-json-probe': 2},
                  'functional': {name: 100 for name in steps if not name.startswith('packages-') or name.endswith('-threads')} | {'packages': 1000},
                  'partial': {'functional/packages': 'ended early'},
                  'covers': {'functional/packages': ['functional/' + name for name in steps
                                                     if name.startswith('packages-') and not name.endswith('-threads')]}}
        rehearsal = {'profile': 'rehearsal', 'plan_profile': 'full', 'machine': {'cpu': 'another'}, 'plan': {'one': 500}}
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'durations.json'
            path.write_text(json.dumps({'records': [record, rehearsal]}))
            args = arguments(Path(folder), rehearsal=False, plan_profile='full')
            plan = {'steps': [{'name': 'one', 'estimate_seconds': 7}, {'name': 'two', 'estimate_seconds': 9}]}
            figure = rented_run.planning_figure(args, plan, path)
        functional = 100 * len([name for name in steps if not name.startswith('packages-') or name.endswith('-threads')]) + 1000
        self.assertEqual(figure['correctness_seconds'], 50 + 53 + functional)
        self.assertEqual(figure['unrecorded'], ['debug-build'])
        self.assertEqual(figure['lower_bounds'], {'functional/packages': 'ended early'})
        self.assertEqual((figure['plan_seconds'], figure['plan_steps_from_estimate']), (509, ['two']))
        line = rented_run.describe_estimate({'estimate': {'correctness_upper_bound_seconds': {'x': 3600}, 'plan_estimate_seconds': 16,
                                                          'planning': figure, 'disk_bytes_before_baseline': {}}})
        self.assertIn('planning figure', line)
        self.assertIn('from another machine, not a bound', line)
        self.assertIn('a test machine', line)
        self.assertIn('error', rented_run.planning_figure(args, plan, Path(folder) / 'missing.json'))
        tracked = rented_run.planning_figure(args, plan)
        self.assertNotIn('error', tracked)
        self.assertEqual(tracked['unrecorded'], ['debug-build'])
        threaded = [name for name in steps if name.endswith('-threads')]
        self.assertTrue(threaded)
        sanitized = [name for name in steps if name in ('packages-drivers-address', 'packages-drivers-thread', 'fuzz-parsers')]
        self.assertEqual(len(sanitized), 3)
        self.assertEqual(sorted(name for extra in tracked['supplements'] for name in extra['steps']),
                         sorted('functional/' + name for name in threaded + sanitized))
        record['functional'] = {name: value for name, value in record['functional'].items() if name not in threaded}
        supplement = {'profile': 'full', 'supplements': 'first', 'recorded': '2026-11-21', 'machine': {'cpu': 'a second machine'},
                      'functional': {name: 5 for name in threaded} | {'search-smoke': 99}, 'partial': {'functional/smoke-threads': 'stopped'}}
        record['name'] = 'first'
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'durations.json'
            path.write_text(json.dumps({'records': [record, supplement, dict(supplement, supplements='other')]}))
            figure = rented_run.planning_figure(args, plan, path)
        self.assertEqual(figure['correctness_seconds'], 50 + 53 + functional - 100 * len(threaded) + 5 * len(threaded))
        self.assertEqual(figure['unrecorded'], ['debug-build'])
        self.assertEqual(figure['lower_bounds'], {'functional/packages': 'ended early', 'functional/smoke-threads': 'stopped'})
        self.assertEqual([extra['steps'] for extra in figure['supplements']], [sorted('functional/' + name for name in threaded)])
        self.assertIn('steps from durations recorded on a second machine', rented_run.describe_estimate(
            {'estimate': {'correctness_upper_bound_seconds': {'x': 3600}, 'plan_estimate_seconds': 16, 'planning': figure,
                          'disk_bytes_before_baseline': {}}}))

    def test_identity_ignores_what_timing_may_change(self):
        first, second = ready(), ready()
        second.update(boot_id_sha256='e' * 64, settings={'server_cpus': '3', 'port_base': 9000, 'plan_profile': 'rehearsal'},
                      plan={'steps': [{'name': 'x'}]}, quiet_findings=['noisy'])
        second['input_files'] = {'expected': {'path': '/other', 'sha256': 'f' * 64}}
        self.assertEqual(rented_run.identity(first), rented_run.identity(second))
        second['sizes'] = dict(second['sizes'], seeds=3)
        self.assertNotEqual(rented_run.identity(first), rented_run.identity(second))
        self.assertNotEqual(rented_run.identity(ready(rehearsal=True)), rented_run.identity(ready()))

    def test_functional_names_come_from_the_check(self):
        steps = rented_run.required_functional_steps('full')
        self.assertIn('search-advanced-reference', steps)
        self.assertNotIn('release-build', steps)
        self.assertTrue(all(name == name.lower() and '_' not in name for name in steps))

    def test_bundle_separates_private_files_and_clean_removes_them(self):
        with tempfile.TemporaryDirectory() as folder:
            run = Path(folder) / 'run-1'
            for relative, text in (('summary.json', '{"owed": []}'), ('inputs/capture.py', 'secret'),
                                   ('functional/search-capture/comparison.json', 'replies'),
                                   ('functional/search-capture.log', 'sections'), ('functional/summary.json', '{}'),
                                   ('virtual/summary.json', '{}')):
                (run / relative).parent.mkdir(parents=True, exist_ok=True)
                (run / relative).write_text(text)
            with contextlib.redirect_stdout(io.StringIO()):
                result = rented_run.bundle(run)
            with tarfile.open(result['main']['path']) as archive:
                names = archive.getnames()
            self.assertIn('run-1/virtual/summary.json', names)
            self.assertFalse(any('capture' in name for name in names))
            with tarfile.open(result['private']['path']) as archive:
                self.assertEqual(sorted(archive.getnames()), ['run-1/SHA256SUMS.private', 'run-1/functional/search-capture.log',
                                                              'run-1/functional/search-capture/comparison.json',
                                                              'run-1/inputs/capture.py'])
            sidecar = Path(result['main']['path'] + '.sha256').read_text().split()
            self.assertEqual(sidecar[0], rented_run.digest(result['main']['path']))
            with contextlib.redirect_stdout(io.StringIO()):
                rented_run.clean(run)
            self.assertFalse((run / 'inputs').exists() or (run / 'functional/search-capture').exists())
            self.assertTrue((run / 'functional/summary.json').is_file())
            broken = Path(folder) / 'broken.tar.gz'
            with tarfile.open(broken, 'w:gz') as archive:
                (Path(folder) / 'SHA256SUMS').write_text('0' * 64 + '  a\n')
                (Path(folder) / 'a').write_text('x')
                archive.add(Path(folder) / 'SHA256SUMS', arcname='r/SHA256SUMS')
                archive.add(Path(folder) / 'a', arcname='r/a')
            with self.assertRaisesRegex(ValueError, 'does not match'):
                rented_run.verify_bundle(broken, 'SHA256SUMS')

    def test_quiet_host_findings(self):
        fingerprint = {'frequency': {'2': {'scaling_governor': 'powersave'}}, 'smt': {'active': '1', 'control': 'on'},
                       'transparent_hugepage': {'enabled': '[always] madvise never'},
                       'filesystems': {'output': {'fstype': 'tmpfs'}}}
        with mock.patch.object(rented_run.shutil, 'which', lambda name: None):
            findings, refusals = rented_run.quiet_findings(fingerprint, [3], Path('/tmp'))
        text = ' '.join(findings)
        for word in ('powersave', 'multithreading', 'share physical cores', 'always', 'systemctl'):
            self.assertIn(word, text)
        self.assertEqual(len(refusals), 1)
        self.assertIn('tmpfs', refusals[0])
        self.assertIsNotNone(rented_run.mount_of(Path('/')))

    def test_the_competitors_and_the_parity_references_are_pinned_apart(self):
        names, _ = rented_run.image_names()
        design = json.loads((rented_run.ROOT / 'bench/testbed/design.json').read_text())
        self.assertEqual(names['redis-search'], design['search_engine']['image'])
        self.assertEqual(names['redis'], next(row['image'] for row in design['engines'] if row['target'] == 'redis'))
        search = (rented_run.ROOT / 'test/search/compare.py').read_text()
        self.assertIn('IMAGE = "%s"' % names['search-reference'], search)
        self.assertNotEqual(names['search-reference'], names['redis-search'])
        self.assertEqual(names['smoke-redis'], rented_run.SMOKE_REDIS)
        self.assertIn('redis:7.4.11@', rented_run.SMOKE_REDIS)

    def test_staged_checksums_are_parsed_by_file_name(self):
        with tempfile.TemporaryDirectory() as folder:
            sums = Path(folder) / 'SHA256SUMS'
            sums.write_text('%s  capture.py\n%s *dir/observed.json\nnoise\n' % ('a' * 64, 'b' * 64))
            self.assertEqual(rented_run.parse_sums(sums), {'capture.py': 'a' * 64, 'observed.json': 'b' * 64})


if __name__ == '__main__':
    unittest.main()
