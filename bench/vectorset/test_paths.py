import itertools
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path[:0] = [str(HERE), str(HERE.parent), str(ROOT / 'tools')]
sys.dont_write_bytecode = True
import harness
import paired_steps
import paths

BINARY = Path(os.environ.get('ESKI_PATHS_BIN', ROOT / 'bin/eski'))
PORT = int(os.environ.get('ESKI_PATHS_PORT', '7690'))
NARROW = {'f32,f64': 'avx2', 'f16,bf16,byte-l2': 'avx2', 'byte-dot': 'avx2', 'binary': 'avx2'}
TIMED = 21
WIDE = {'f32,f64': 'avx512f', 'f16,bf16,byte-l2': 'avx512bw', 'byte-dot': 'avx512vnni', 'binary': 'avx512vpopcntdq'}


def words(frame):
    out, at = [], frame.index(b'\r\n') + 2
    while at < len(frame):
        end = frame.index(b'\r\n', at)
        size = int(frame[at + 1:end])
        out.append(frame[end + 2:end + 2 + size])
        at = end + 4 + size
    return out


class Conn:
    def __init__(self, engine):
        self.engine, self.s, self.waiting = engine, self, []

    def sendall(self, frame):
        self.waiting.append(words(frame))

    def reply(self):
        return self.engine.answer(self.waiting.pop(0), True)

    def call(self, *args):
        return self.engine.answer([value if isinstance(value, bytes) else str(value).encode() for value in args], False)

    def pipeline(self, frames, window):
        return [1] * len(frames)

    def close(self):
        pass


class Engine:
    def __init__(self, variant, faults):
        self.variant, self.faults, self.pid, self.stopped = variant, faults, os.getpid(), False

    def kernels(self):
        return self.faults.get('kernels', {}).get(self.variant, WIDE if paths.VARIANTS[self.variant] == 'on' else NARROW)

    def received(self):
        return dict(value=self.faults.get('received', {}).get(self.variant, paths.VARIANTS[self.variant]), image='sha256:1')

    def conn(self):
        return Conn(self)

    def stop(self):
        self.stopped = True

    def answer(self, command, timed):
        name = command[0].decode()
        if name == 'DUMP':
            return b'graph of ' + command[1] + (b' from another walk' if self.faults.get('graph') == self.variant else b'')
        if name == 'FT.CREATE':
            return 'OK'
        fault = self.faults.get('timed' if timed else 'verified')
        score = b'0.25' if fault == (self.variant, name) else b'0.5'
        if name == 'VSIM':
            low = b'EF' in command and int(command[command.index(b'EF') + 1]) < self.faults.get('reach', 64)
            return [b'e1', b'0.75', b'e9' if low else b'e2', score]
        return [2, b'doc:1', [b'd', b'0.1'], b'doc:2', [b'd', score]]


class Comparison(unittest.TestCase):
    def compare(self, faults=(), **more):
        started = []

        def start(args, variant, folder):
            started.append(Engine(variant, dict(faults)))
            return started[-1]
        clock = itertools.count(1, 0.5)
        with tempfile.TemporaryDirectory() as folder, mock.patch('sys.stderr'), mock.patch.object(paths, 'cpu_seconds', lambda pid: next(clock)):
            words = ['--server', str(HERE / 'paths.py'), '--server-cpus', '0', '--port', '1', '--out', folder + '/run', '--elements', '20', '--dim', '8',
                     '--queries', '3', '--seconds', '0.001']
            for key, value in more.items():
                words += ['--' + key.replace('_', '-')] + ([] if value is True else [str(value)])
            code = paths.run(paths.parsed(words), start)
            summary = json.loads((Path(folder) / 'run/summary.json').read_text())
        self.assertEqual(code, summary['exit_code'])
        self.assertTrue(all(engine.stopped for engine in started))
        return summary

    def test_every_round_runs_both_kinds_and_one_of_them_twice(self):
        summary = self.compare()
        self.assertEqual((summary['exit_code'], summary['problems'], summary['comparable'], summary['timed']), (0, [], True, True))
        self.assertEqual([row['variant'] for row in summary['rows']], [variant for order in paths.ORDERS for variant in order])
        for position in range(3):
            self.assertEqual({order[position] for order in paths.ORDERS}, set(paths.VARIANTS))
        self.assertEqual({row['setting'] for row in summary['rows'] if row['variant'] == 'wide'}, {'ESKI_AVX512=on'})
        self.assertTrue(all(set(row['cases']) == {case['name'] for case in paths.cases(8)} for row in summary['rows']))
        self.assertEqual({'flags', 'model', 'microcode'}, set(summary['processor']))
        efs = {row['case']: (row['ef'], row['reached']) for row in summary['verification']['cases'] if row.get('recalls')}
        self.assertEqual(efs['vector set Q8, graph'], (64, True))
        self.assertEqual(efs['graph FLOAT32 COSINE'], (16, True))
        self.assertEqual((summary['complete'], summary['incomplete'], summary['excluded']), (True, [], []))
        self.assertEqual({row['received']['value'] for row in summary['rows'] if row['variant'] != 'wide'}, {'off'})
        quantities = [(row['case'], row['quantity']) for row in summary['compared']]
        self.assertEqual((len(quantities), len(set(quantities))), (TIMED * 3 + 4,) * 2)
        self.assertEqual({quantity for _, quantity in quantities}, {'throughput', 'server CPU', 'p99'})
        self.assertTrue(all(row['rounds'] == 3 and row['lowest'] <= row['wide_over_narrow'] <= row['highest'] for row in summary['compared']))
        self.assertEqual({case['group'] for case in paths.cases(8)}, set(paths.KERNELS))
        self.assertEqual(len(paths.cases(8)), TIMED)

    def test_the_ranked_report_reads_the_rows(self):
        summary = self.compare()
        for row in summary['rows']:
            for part in row['cases'].values():
                part.update(queries_per_s=200 if row['variant'] == 'wide' else 100, server_cpu_us_per_query=5 if row['variant'] == 'wide' else 10)
        found = {(row['case'], row['quantity']): row for row in paired_steps.paths('vector-paths', 'vector-sets', [summary])}
        row = found[('AVX-512 kernels against the kernels without them (not a competitor), vector set Q8, exact', 'throughput')]
        self.assertEqual({name: value['median'] for name, value in row['values'].items()}, {'eski': 200, 'narrow': 100})
        row = found[('the kernels without AVX-512 against themselves (not a competitor), vector set Q8, exact', 'server CPU')]
        self.assertEqual({name: value['median'] for name, value in row['values'].items()}, {'eski': 10, 'narrow': 10})
        row = found[('AVX-512 kernels against the kernels without them (not a competitor), flat INT8 L2', 'p99')]
        self.assertTrue(all(value['valid'] == 3 and value['median'] > 0 for value in row['values'].values()), row)
        self.assertEqual(row['unit'], 'ms')
        self.assertEqual(paths.UNREACHED, paired_steps.UNREACHED)

    def test_a_different_reply_stops_the_step_before_anything_is_timed(self):
        summary = self.compare({'verified': ('wide', 'VSIM')})
        self.assertEqual((summary['exit_code'], summary['rows']), (1, []))
        self.assertEqual(len(summary['problems']), 6)
        self.assertIn("b'0.25'", summary['verification']['cases'][0]['examples'][0]['wide'])
        summary = self.compare(corrupt_check='flat INT8 L2', verify_only=True)
        self.assertEqual(summary['problems'], ['flat INT8 L2: 1 of 3 replies differ between the two kinds of kernels'])

    def test_a_different_reply_while_timed_or_another_graph_fails_the_step(self):
        summary = self.compare({'timed': ('narrow-again', 'FT.SEARCH')}, rounds=1)
        self.assertEqual(summary['exit_code'], 1)
        self.assertTrue(all('round 1 narrow-again' in problem and 'wrong replies' in problem for problem in summary['problems']))
        summary = self.compare({'graph': 'wide'})
        self.assertEqual(summary['problems'], ['vector set %s: the two kinds of kernels built different graphs' % quant for quant in paths.QUANTS])
        self.assertEqual(summary['rows'], [])

    def test_the_kernels_a_server_names_decide_what_is_compared(self):
        same = self.compare({'kernels': {'wide': NARROW}})
        self.assertEqual((same['exit_code'], same['comparable'], same['rows']), (0, False, []))
        self.assertIn('nothing was timed', same['note'])
        for kernels, words in ((dict(narrow=WIDE), 'still uses AVX-512'), (dict(narrow={}), 'did not name its vector kernels'),
                               (dict(wide=dict(WIDE, **{'comparison-sums': ''})), 'comparison build')):
            summary = self.compare({'kernels': kernels})
            self.assertEqual((summary['exit_code'], summary['rows']), (1, []))
            self.assertIn(words, ' '.join(summary['problems']))

    def test_a_required_comparison_fails_where_a_generic_one_only_says_why(self):
        part = dict(WIDE, binary='avx2')
        for faults, reasons in (({'kernels': {'wide': NARROW}}, ['%s: the server with AVX-512 uses avx2 and not %s' % (group, name) for group, name in WIDE.items()] + ['nothing was timed']),
                                ({'kernels': {'wide': part}}, ['binary: the server with AVX-512 uses avx2 and not avx512vpopcntdq'])):
            summary = self.compare(faults)
            self.assertEqual((summary['exit_code'], summary['complete'], summary['incomplete'], summary['problems']), (0, False, reasons, []))
            summary = self.compare(faults, require_comparison=True)
            self.assertEqual((summary['exit_code'], summary['complete'], summary['required']), (1, False, True))
            self.assertEqual(summary['problems'], ['the comparison is not complete: ' + reason for reason in reasons])
        summary = self.compare(require_comparison=True)
        self.assertEqual((summary['exit_code'], summary['complete'], summary['problems']), (0, True, []))
        summary = self.compare({'kernels': {'wide': part}})
        self.assertEqual({row['case']: row['reason'] for row in summary['excluded']},
                         {name: 'both sides use the avx2 kernel' for name in ('vector set BIN, exact', 'vector set BIN, graph', 'vector set BIN, build')})
        self.assertFalse({row['group'] for row in summary['compared']} & {'binary'})

    def test_an_unmet_recall_is_kept_for_diagnosis_and_never_compared(self):
        reason = 'never reached recall 0.95 in its sweep, best 0.5000 at ef 16'
        names = ['vector set %s, graph' % quant for quant in paths.QUANTS]
        summary = self.compare({'reach': 1000})
        self.assertEqual((summary['exit_code'], summary['complete'], summary['incomplete']), (0, False, ['%s: %s' % (name, reason) for name in names]))
        self.assertEqual([(row['case'], row['reason'], row['recall'], row['recall_target'], row['ef']) for row in summary['excluded']], [(name, reason, 0.5, 0.95, 16) for name in names])
        self.assertFalse({row['case'] for row in summary['compared']} & set(names))
        verified = {row['case']: row for row in summary['verification']['cases']}
        for row in summary['rows']:
            for name in names:
                part = row['cases'][name]
                self.assertEqual((part['reached'], part['recall'], part['reason'], part['ef']), (False, 0.5, reason, 16))
                self.assertGreater(part['queries_per_s'], 0)
                self.assertEqual(set(verified[name]['recalls'].values()), {0.5})
        for row in paired_steps.paths('vector-paths', 'vector-sets', [summary]):
            if row['case'].endswith(tuple(names)):
                self.assertEqual({(value['median'], tuple(value['reasons'])) for value in row['values'].values()}, {(None, (reason,))})
                self.assertIn('returned 0.5000 of the exact ten at ef 16', ' '.join(row['notes']))
            else:
                self.assertTrue(all(value['median'] for value in row['values'].values()), row)
        summary = self.compare({'reach': 1000}, require_comparison=True)
        self.assertEqual((summary['exit_code'], len(summary['problems']), len(summary['rows'])), (1, 3, 9))

    def test_a_setting_that_does_not_reach_the_container_stops_the_step(self):
        for variant, value, words in (('narrow', None, 'ESKI_AVX512=off, but its container received nothing'), ('wide', 'off', "ESKI_AVX512=on, but its container received 'off'")):
            summary = self.compare({'received': {variant: value}})
            self.assertEqual((summary['exit_code'], summary['rows']), (1, []))
            self.assertIn(words, ' '.join(summary['problems']))

    def test_every_missing_or_unusable_measurement_is_named(self):
        summary = self.compare()
        listed, name = paths.cases(8), 'flat INT8 L2'

        def problems(change):
            rows = json.loads(json.dumps(summary['rows']))
            change(rows)
            return paths.row_problems(rows, summary['verification'], summary['settings'], listed)
        self.assertEqual(problems(lambda rows: None), [])
        part = lambda rows: rows[4]['cases'][name]
        for change, words in ((lambda rows: rows.pop(), '8 of 9 measurements'), (lambda rows: rows.reverse(), 'rounds are not complete'), (lambda rows: rows.clear(), '0 of 9'),
                              (lambda rows: rows[4]['cases'].pop(name), 'not measured: flat INT8 L2'), (lambda rows: rows[4].pop('builds'), 'not measured: vector set NOQUANT, build'),
                              (lambda rows: rows[4]['builds']['graph FLOAT32 COSINE, build'].update(server_cpu_s=0), 'no valid time or server CPU'),
                              (lambda rows: part(rows).update(queries=0), 'no valid queries'), (lambda rows: part(rows).update(queries_per_s=float('nan')), 'no valid queries_per_s'),
                              (lambda rows: part(rows).update(server_cpu_us_per_query=0), 'no valid server_cpu'), (lambda rows: part(rows)['latency_us'].pop('p99'), 'no valid p99 latency'),
                              (lambda rows: part(rows)['latency_us'].update(p99=1e9), 'out of order'), (lambda rows: part(rows).update(seconds=0.0001), 'instead of'),
                              (lambda rows: part(rows).update(queries=part(rows)['queries'] + 1), 'whole passes'), (lambda rows: rows[4].pop('same_graphs'), 'graphs differ'),
                              (lambda rows: rows[4].update(received=dict(value=None, image='x')), 'received nothing')):
            self.assertIn(words, ' '.join(problems(change)))

    def test_a_failed_comparison_gives_the_report_reasons_and_no_numbers(self):
        summary = self.compare({'timed': ('wide', 'FT.SEARCH')})
        self.assertEqual(summary['exit_code'], 1)
        self.assertNotIn('compared', summary)
        found = paired_steps.paths('vector-paths', 'vector-sets', [summary])
        self.assertTrue(found)
        for row in found:
            for value in row['values'].values():
                self.assertIsNone(value['median'])
                self.assertIn('the comparison failed its own checks: round 1 wide', value['reasons'][0])

    def test_unusable_settings_are_refused(self):
        for change in (dict(graph_seed=0), dict(rounds=0), dict(elements=3), dict(require_comparison=True, verify_only=True), dict(require_comparison=True, rounds=2)):
            with self.assertRaises(SystemExit):
                self.compare(**change)

    def test_the_log_line_becomes_a_table(self):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / 'server.log'
            log.write_text('1:M x * eski vector kernels: f32,f64=avx2 byte-dot=avx2\n1:M x * eski vector kernels: f32,f64=avx512f byte-dot=avx512vnni comparison-sums\n')
            self.assertEqual(harness.vector_kernels(log), {'f32,f64': 'avx512f', 'byte-dot': 'avx512vnni', 'comparison-sums': ''})
            log.write_text('nothing\n')
            self.assertEqual((harness.vector_kernels(log), harness.vector_kernels(Path(folder) / 'none')), ({}, {}))
            chips = Path(folder) / 'cpuinfo'
            chips.write_text('model name\t: A\nmicrocode\t: 0x1\nflags\t\t: fpu avx2 avx512f\n\nmodel name\t: A\nmicrocode\t: 0x1\nflags\t\t: fpu avx2\n')
            self.assertEqual(harness.processor(chips), dict(model=['A'], microcode=['0x1'], flags=['avx2', 'fpu']))


class RealServer(unittest.TestCase):
    def test_both_kinds_of_kernels_give_the_same_replies_and_graphs(self):
        self.assertTrue(BINARY.is_file(), 'build bin/eski or set ESKI_PATHS_BIN to a server binary')
        with tempfile.TemporaryDirectory(prefix='eski-paths-test.') as folder:
            done = subprocess.run([sys.executable, '-IB', str(HERE / 'paths.py'), '--server', str(BINARY), '--server-cpus', ','.join(map(str, os.sched_getaffinity(0))),
                                   '--port', str(PORT), '--out', folder + '/run', '--elements', '400', '--dim', '45', '--queries', '12', '--verify-only'],
                                  capture_output=True, text=True, timeout=600)
            self.assertEqual(done.returncode, 0, done.stderr)
            summary = json.loads((Path(folder) / 'run/summary.json').read_text())
        self.assertEqual((summary['problems'], summary['rows'], summary['timed']), ([], [], False))
        self.assertEqual({row['different'] for row in summary['verification']['cases']}, {0})
        self.assertEqual(summary['comparable'], 'avx512f' in summary['processor']['flags'])


if __name__ == '__main__':
    unittest.main()
