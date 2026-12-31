import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


improve = load('improve_report', HERE / 'improve_report.py')
paired = improve.paired


def ann_row(engine, recalls, rep=1):
    return dict(engine=engine, dataset='d', quantisation='Q8', rep=rep, insertion=dict(seconds=10.0), bytes_per_vector=dict(resident=100.0),
                points=[dict(ef=ef, recall=recall, queries_per_s=1000.0 / ef) for ef, recall in recalls])


def append_row(engine, change_log, rate, mode='off'):
    return dict(engine=engine, mode=mode, change_log=change_log, timed=True, successful_writes_per_s=rate, server_cpu_s=1.0, writes=1000)


def retrieval_row(engine, p99, hidden=0, valid=True):
    return dict(engine=engine, index='graph', hidden=hidden, fraction=0.5, repetition=1, valid=valid, errors=[] if valid else ['the client used its whole CPU'],
                by_kind=dict(knn=dict(latency_ms={'p50': 0.1, 'p99': p99, 'p99.9': 9})))


class RunCase(unittest.TestCase):
    def rank(self, files, native=False):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / 'run-1'
            for name, value in files.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(json.dumps(value))
            (root / 'summary.json').write_text(json.dumps(dict(stages={name.split('/')[0]: dict(kind='baseline', area='a', exit_code=0) for name in files})))
            report = improve.rank(improve.Source(root))
        json.dumps(improve.portable(report), allow_nan=False)
        return report, improve.markdown(report)


class ReaderTests(RunCase):
    def test_recall_is_matched_and_an_engine_that_never_reaches_it_says_so(self):
        rows = [ann_row('eski', [(10, 0.91), (100, 0.96)]), ann_row('redis', [(10, 0.89), (100, 0.94)])]
        report, _ = self.rank({'ann-benchmarks/rep-01/run/summary.json': dict(schema='eski-baseline-ann-benchmarks-v1', timed=True, rows=rows, exclusions=[])})
        found = {row['case']: row for row in report['comparisons'] if row['quantity'] == 'throughput'}
        self.assertEqual((found['d Q8 at recall 0.9']['eski_value'], found['d Q8 at recall 0.9']['best_value']), (100, 10))
        self.assertEqual(found['d Q8 at recall 0.95']['loss'], 0)
        self.assertIn('never reached recall 0.95 in its sweep, best 0.9400 at ef 100', ' '.join(found['d Q8 at recall 0.95']['missing']))
        self.assertEqual(found['d Q8 at recall 0.99']['loss'], 1)
        self.assertEqual({row['quantity'] for row in report['comparisons']}, {'throughput', 'build', 'bytes'})
        self.assertEqual(report['timed_steps_without_comparison'], [])

    def test_the_change_log_is_compared_with_itself_and_with_the_earlier_version(self):
        rows = [append_row('before', False, 100), append_row('before', True, 90), append_row('eski', False, 101), append_row('eski', True, 80),
                append_row('eski', False, 70, 'owners'), append_row('eski', True, 60, 'owners')]
        report, _ = self.rank({'change-log-append/rep-01/result.json': dict(rows=rows)})
        found = {row['case']: row for row in report['comparisons'] if row['quantity'] == 'throughput'}
        self.assertEqual(len(found), 4)
        self.assertTrue(all(paired.OWN in case for case in found))
        self.assertAlmostEqual(found['change log on against off (not a competitor), owners']['ratio'], 60 / 70)
        self.assertAlmostEqual(found['change log on against the earlier version (not a competitor), labels and owners off']['ratio'], 80 / 90)

    def test_the_recall_stands_beside_the_latency_and_an_invalid_window_is_not_used(self):
        checks = [dict(engine=engine, index='graph', hidden=0, recall_at_10=recall) for engine, recall in (('eski-owners', 0.98), ('redis-filter', 1.0))]
        summary = dict(schema='eski-shared-private-retrieval-v1', timed=True, verification=checks,
                       rows=[retrieval_row('eski-owners', 1.0), retrieval_row('redis-filter', 2.0), retrieval_row('redis-filter', 0.5, valid=False)])
        report, text = self.rank({'access-retrieval/rep-01/run/summary.json': summary})
        [row] = report['comparisons']
        self.assertEqual((row['best'], row['best_value'], row['best_valid'], row['best_planned']), ('redis-filter', 2.0, 1, 2))
        self.assertIn('eski-owners returned 0.9800 of the exact ten', ' '.join(row['missing']))
        self.assertIn('redis-filter returned 1.0000 of the exact ten', text)

    def test_an_untimed_summary_gives_no_row(self):
        report, text = self.rank({'access-retrieval/rep-01/run/summary.json': dict(schema='eski-shared-private-retrieval-v1', timed=False, rows=[]),
                                  'change-log-ship/rep-01/run/summary.json': dict(schema=paired.SHIPPING_SCHEMA, timed=False)})
        self.assertEqual((report['comparisons'], report['shipping']), ([], []))
        self.assertNotIn('on its way to a second copy', text)

    def test_shipping_has_its_own_tables(self):
        part = dict(median=2.0, low=1.0, high=3.0, count=3)
        row = dict(config='plain-always', ship_mib_per_s=part, replay_writes_per_s=part, recovery_s=part, lost_writes=part, newest_restored_age_ms=None,
                   rates=[dict(rate=2000, copy_lag_p99_ms=part, standby_lag_p99_ms=part, write_p99_shipped_ms=part, write_p99_alone_ms=None)])
        report, text = self.rank({'change-log-ship/rep-01/run/summary.json': dict(schema=paired.SHIPPING_SCHEMA, timed=True, medians=[row])})
        self.assertEqual(report['shipping'], [row])
        self.assertIn('| plain-always | 2 (1 to 3) | 2 (1 to 3) | 2 (1 to 3) | 2 (1 to 3) |  |', text)
        self.assertIn('| plain-always | 2000 | 2 (1 to 3) | 2 (1 to 3) | 2 (1 to 3) |  |', text)


class PersistenceTests(RunCase):
    def test_the_log_rows_are_read_and_the_native_note_goes_when_eski_ran_from_an_image(self):
        rows = [dict(kind='log', target=target, timed=True, rewrite_seconds=seconds, restart_written_seconds=2.0, restart_rewritten_seconds=1.0, log_bytes=200,
                     rewritten_log_bytes=100) for target, seconds in (('eski', 1.0), ('redis', 2.0))]
        for image, native in ((None, True), ('sha256:1', False)):
            report, _ = self.rank({'persistence-engines/rep-01/run/summary.json': dict(schema='eski-baseline-persistence-v1', eski_image=image, rows=rows)})
            found = {row['case']: row for row in report['comparisons']}
            self.assertEqual(len(found), 5)
            self.assertAlmostEqual(found['log rewrite_seconds']['ratio'], 0.5)
            self.assertEqual(any('native process' in ' '.join(row['missing']) for row in found.values()), native)


if __name__ == '__main__':
    unittest.main()
