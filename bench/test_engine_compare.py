import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path[:0] = [str(HERE), str(HERE / 'persist')]
import engine_compare


class FakeEngine:
    starts, lost, status = 0, (), 'ok'

    def __init__(self, target, args, port, data, label):
        self.data = Path(data)
        (self.data / 'appendonlydir').mkdir(parents=True)

    def start(self, extra, folder):
        type(self).starts += 1
        self.number = type(self).starts
        return self

    def pipeline(self, frames, window):
        self.write(200)
        return ['OK' for _ in frames]

    def write(self, size):
        (self.data / 'appendonlydir/log').write_bytes(b'x' * size)

    def call(self, *argv):
        if argv[0] == 'BGREWRITEAOF':
            self.write(50)
            return 'started'
        if argv[0] == 'INFO':
            return 'aof_rewrite_in_progress:0\r\naof_rewrite_scheduled:0\r\naof_last_bgrewrite_status:%s\r\n' % self.status
        return 3 if argv[0] == 'DBSIZE' else 'gone' if self.number in self.lost else 'kept'

    def close(self):
        pass

    def stop(self):
        pass


class RewriteTests(unittest.TestCase):
    def rewrite(self, timed=True, **state):
        engine = type('Engine', (FakeEngine,), state)
        with tempfile.TemporaryDirectory() as folder, mock.patch.object(engine_compare, 'Engine', engine):
            return engine_compare.rewrite(types.SimpleNamespace(port=1), 'eski', 1, Path(folder), [b'a', b'b'], 3, [('GET', 'k')], timed)

    def test_the_restart_before_and_after_the_rewrite_and_both_sizes_are_kept(self):
        row = self.rewrite()
        self.assertTrue(row['log_equal'])
        self.assertEqual((row['log_bytes'], row['rewritten_log_bytes']), (200, 50))
        self.assertTrue(all(row[name] >= 0 for name in ('restart_written_seconds', 'rewrite_seconds', 'restart_rewritten_seconds')))

    def test_an_untimed_pass_checks_the_same_and_keeps_no_time(self):
        row = self.rewrite(timed=False)
        self.assertTrue(row['log_equal'])
        self.assertFalse([name for name in row if name.endswith('_seconds')])

    def test_a_value_lost_in_either_restart_or_a_failed_rewrite_is_not_equal(self):
        for state in (dict(lost=(2,)), dict(lost=(3,)), dict(status='err')):
            self.assertFalse(self.rewrite(**state)['log_equal'], state)


if __name__ == '__main__':
    unittest.main()
