import json
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path[:0] = [str(HERE), str(HERE / 'persist')]
import aof_append
import baseline
import ship_bench


def context(profile='full', **changes):
    value = dict(profile=profile, out='/srv/run', binaries={key: '/srv/bin/' + key for key in baseline.BINARY_KEYS}, server_cpus='1', client_cpus='2-5',
                 control_cpus='6', ports=[17840, 17879], images={key: 'image-' + key for key in baseline.IMAGE_KEYS},
                 limits=dict(server_memory='8g', client_memory='2g', maxmemory=1 << 30), python=['python3'], seeds=dict(first=1, count=2, steps=3))
    return dict(value, **changes)


def step(name, **changes):
    return next((row for row in baseline.steps(context(**changes)) if row['name'] == name), None)


class LagTests(unittest.TestCase):
    def test_the_lag_is_the_age_of_the_oldest_record_the_follower_lacks(self):
        primary = [(0.0, 1), (1.0, 5), (2.0, 5), (3.0, 9)]
        self.assertEqual(ship_bench.lags(primary, [(0.5, 1), (1.5, 1), (2.5, 5), (3.5, 5), (4.0, 9)]), [0.0, 0.5, 0.0, 0.5, 0.0])

    def test_a_follower_read_after_the_primary_is_never_ahead(self):
        self.assertEqual(ship_bench.lags([(0.0, 1)], [(0.1, 7)]), [0.0])

    def test_percentiles_are_given_in_milliseconds(self):
        row = ship_bench.summarised([0.001 * value for value in range(1, 101)])
        self.assertAlmostEqual(row['p50_ms'], 50)
        self.assertAlmostEqual(row['p99_ms'], 99)
        self.assertAlmostEqual(row['max_ms'], 100)


class LossTests(unittest.TestCase):
    def test_lost_writes_are_the_acknowledged_ones_the_copy_lacks(self):
        acknowledged = [(number, number / 10) for number in range(10)]
        row = ship_bench.loss(acknowledged, set(range(7)), 1.0)
        self.assertEqual((row['acknowledged'], row['restored'], row['lost']), (10, 7, 3))
        self.assertAlmostEqual(row['newest_restored_age_ms'], 400)

    def test_a_restored_write_without_an_acknowledgement_is_no_loss(self):
        self.assertEqual(ship_bench.loss([(0, 0.0)], {0, 1}, 1.0)['lost'], 0)
        self.assertIsNone(ship_bench.loss([(0, 0.0)], set(), 1.0)['newest_restored_age_ms'])

    def test_a_hole_in_the_restored_writes_is_an_error(self):
        with self.assertRaisesRegex(RuntimeError, 'not the first ones'):
            ship_bench.loss([(0, 0.0), (1, 0.1), (2, 0.2)], {0, 2}, 1.0)


class ReportTests(unittest.TestCase):
    def rate(self, shipped, valid=True):
        row = dict(rate=100, shipped=shipped, valid=valid, load=dict(from_schedule_ms={'p50.00': 1, 'p99.00': 2 if shipped else 1}))
        return dict(row, copy_lag_ms=dict(p99_ms=90), standby_lag_ms=dict(p99_ms=180)) if shipped else row

    def rows(self):
        return [dict(config='plain-always', backlog=dict(ship_mib_per_s=speed), restore=dict(recovery_s=1), standby=dict(replay_writes_per_s=10),
                     rates=[self.rate(True, speed != 30), self.rate(False)]) for speed in (10, 20, 30)]

    def test_the_table_gives_medians_and_leaves_invalid_windows_out(self):
        [entry] = ship_bench.table(self.rows(), [dict(config='plain-always', lost=lost, newest_restored_age_ms=5) for lost in (1, 3, 8)])
        self.assertEqual(entry['ship_mib_per_s'], dict(median=20, low=10, high=30, count=3))
        self.assertEqual(entry['lost_writes']['median'], 3)
        [rate] = entry['rates']
        self.assertEqual((rate['copy_lag_p99_ms']['count'], rate['write_p99_alone_ms']['count']), (2, 3))
        self.assertEqual((rate['write_p99_shipped_ms']['median'], rate['write_p99_alone_ms']['median']), (2, 1))

    def test_a_verification_keeps_no_time(self):
        text = json.dumps(ship_bench.untimed(dict(rows=self.rows(), loss=dict(lost=3, newest_restored_age_ms=5))))
        for word in ('mib_per_s', 'recovery_s', 'from_schedule', 'lag', 'age_ms', 'writes_per_s'):
            self.assertNotIn(word, text)
        self.assertIn('"lost": 3', text)

    def test_waiting_ends_at_once_when_a_tool_has_died(self):
        with tempfile.TemporaryDirectory() as folder:
            tool = subprocess.Popen([sys.executable, '-c', 'raise SystemExit(9)'])
            tool.wait()
            (Path(folder) / 'replay.log').write_text('the reason')
            case = types.SimpleNamespace(tools=[tool], folder=Path(folder))
            case.failed = lambda code: ship_bench.Case.failed(case, code)
            with self.assertRaisesRegex(RuntimeError, 'exited with 9: the reason'):
                ship_bench.wait(lambda: False, 60, 'nothing', lambda: ship_bench.Case.alive(case))


class MirrorTests(unittest.TestCase):
    def test_a_scoped_write_is_looked_for_without_its_scope(self):
        plain = aof_append.encode(['SET', 'k', 'v'])
        scoped = aof_append.encode(aof_append.head('owners', 3) + ['SET', 'k', 'v'])
        self.assertEqual(aof_append.recorded(plain, 'off'), plain)
        self.assertEqual(aof_append.recorded(scoped, 'owners'), plain[len(b'*3\r\n'):])


class PlanTests(unittest.TestCase):
    def test_the_change_log_is_compared_in_every_mode_and_with_the_engine_before_it_carried_scopes(self):
        command = step('change-log-append')['command']
        self.assertEqual(command[command.index('--mirror-modes') + 1], 'off,labels,owners')
        self.assertNotIn('--before', command)
        given = step('change-log-append', earlier={'scoped-log': '/srv/earlier'})
        self.assertEqual(given['command'][given['command'].index('--before') + 1], '/srv/run/earlier-scoped-log/eski')
        self.assertIn('/srv/run/earlier-scoped-log/result.json', given['environment'][baseline.SERVER_IMAGES])

    def test_shipping_needs_four_client_cpus(self):
        self.assertEqual(step('change-log-ship')['environment'][baseline.SERVER_IMAGES], '/srv/run/stock-image/result.json')
        self.assertIsNone(step('change-log-ship', client_cpus='2-4'))
        self.assertIn(['change-log-ship'], [row['steps'] for row in baseline.findings(context(client_cpus='2-4'))])
        self.assertEqual(len(ship_bench.CONFIGS), baseline.SHIP_CONFIGS)


if __name__ == '__main__':
    unittest.main()
