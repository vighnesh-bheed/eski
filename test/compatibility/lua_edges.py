import argparse
from pathlib import Path
import signal
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/threading'))
sys.path.insert(0, str(ROOT / 'test/compatibility'))
from support import Server, ServerError
import scoped_log as sl

POP = "return redis.call('LPOP', KEYS[1])"
CAUGHT = "local r = redis.pcall(ARGV[1], KEYS[1], unpack(ARGV, 2)) if type(r) == 'table' and r.err then return 'caught ' .. r.err end return r"

BINARY = ROOT / 'bin/eski'
COMPUTE_THREADS = 0


class LuaEdges(unittest.TestCase):
    def setUp(self):
        self.server = Server(BINARY, workers=COMPUTE_THREADS, arguments=('--keyspace-threads', '2'))
        self.server.start()
        self.addCleanup(self.server.close)
        self.client = self.server.client()

    def test_time_is_frozen_to_microseconds_inside_script(self):
        self.client.call('DEBUG', 'SET-DISABLE-DENY-SCRIPTS', 1)
        source = 'local first=redis.call("TIME");redis.call("DEBUG","SLEEP",0.02);return {first,redis.call("TIME")}'
        result = self.client.call('EVAL', source, 0)
        self.assertEqual(result[0], result[1])
        self.assertEqual(len(result[0]), 2)
        self.assertTrue(0 <= int(result[0][1]) < 1000000)

    def test_debug_object_preserves_expired_physical_key(self):
        self.client.call('DEBUG', 'SET-ACTIVE-EXPIRE', 0)
        self.client.call('SET', 'expired', 'kept-physically', 'PX', 1)
        self.client.call('DEBUG', 'SLEEP', 0.01)
        self.assertIn('encoding:', self.client.call('DEBUG', 'OBJECT', 'expired'))
        self.assertEqual(self.client.call('EVAL', 'return redis.call("EXISTS",KEYS[1])', 1, 'expired'), 0)
        result = self.client.pipeline([('DEBUG', 'OBJECT', 'expired'), ('PING',)])
        self.assertIsInstance(result[0], ServerError)
        self.assertEqual(result[1], 'PONG')

    def test_sort_constant_orders_set_before_projection_and_limit(self):
        self.client.call('SADD', 'unordered', 'z', 'a', 'aaa', 'aa', 'b')
        self.client.call('MSET', 'value:a', 'A', 'value:aa', 'AA')
        source = 'return redis.call("SORT",KEYS[1],unpack(ARGV))'
        self.assertEqual(self.client.call('EVAL', source, 1, 'unordered', 'BY', '_'), [b'a', b'aa', b'aaa', b'b', b'z'])
        self.assertEqual(self.client.call('EVAL', source, 1, 'unordered', 'BY', '_', 'DESC', 'LIMIT', 1, 2), [b'b', b'aaa'])
        self.assertEqual(self.client.call('EVAL', source, 1, 'unordered', 'BY', '_', 'LIMIT', 0, 2, 'GET', '#', 'GET', 'value:*'), [b'a', b'A', b'aa', b'AA'])
        self.client.call('RPUSH', 'ordered-list', 'z', 'a', 'b')
        self.client.call('ZADD', 'ordered-zset', 1, 'z', 2, 'a', 3, 'b')
        for key in ('ordered-list', 'ordered-zset'):
            self.assertEqual(self.client.call('EVAL', source, 1, key, 'BY', '_'), [b'z', b'a', b'b'])

    def test_value_returning_writes_reply_from_large_values(self):
        for _ in range(10):
            self.client.call('RPUSH', 'big', *[b'e' * 1000] * 1000)
        self.client.call('HSET', 'wide', *[x for i in range(10000) for x in ('f%d' % i, 'v' * 1000)])
        self.assertEqual(self.client.call('EVAL', POP, 1, 'big'), b'e' * 1000)
        for key in ('big', 'wide'):
            for command in (('GETDEL',), ('SET', 'x', 'GET'), ('GETSET', 'x')):
                result = self.client.call('EVAL', CAUGHT, 1, key, *command)
                self.assertTrue(result.startswith(b'caught WRONGTYPE '), (key, command, result))
        self.assertEqual(self.client.call('LLEN', 'big'), 9999)
        self.assertEqual(self.client.call('HLEN', 'wide'), 10000)

    def test_dynamic_configuration_errors_preserve_protocol_framing(self):
        result = self.client.pipeline([('CONFIG', 'SET', 'unknown\r\n+injected', 'x'), ('PING', 'following')])
        self.assertIsInstance(result[0], ServerError)
        self.assertNotIn('\r', str(result[0]))
        self.assertNotIn('\n', str(result[0]))
        self.assertIn('unknown  +injected', str(result[0]))
        self.assertEqual(result[1], b'following')
        self.assertFalse(self.client.available(0.01))


class ScopedWriteReplies(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix='eski-lua-edges-')
        self.addCleanup(self.scratch.cleanup)
        self.n = 0

    def server(self, mode):
        directory = Path(self.scratch.name) / str(self.n)
        self.n += 1
        directory.mkdir()
        server = sl.Server(BINARY, directory, mode, ('--lua-max-output', '65536'))
        self.addCleanup(self.stop, server)
        c = server.up()
        self.addCleanup(c.close)
        return c

    def stop(self, server):
        if server.run.process is not None:
            self.assertEqual(server.stop(), 0, server.run.log()[-3000:])

    def test_a_write_whose_reply_passes_the_output_limit_is_logged(self):
        directory = Path(self.scratch.name) / 'limit'
        directory.mkdir()
        server = sl.Server(BINARY, directory, '', ('--lua-max-output', '4096', '--appendonly', 'yes',
                                                   '--appendfsync', 'always', '--save', ''))
        self.addCleanup(self.stop, server)
        c = server.up()
        c.call('SET', 's', 'x' * 5000)
        c.call('RPUSH', 'l', *['e' * 1000] * 8)
        script = ("redis.call('SET', 'before', 1) redis.call(ARGV[1], KEYS[1], unpack(ARGV, 2)) "
                  "redis.call('SET', 'after', 1) return 1")
        for key, command in (('s', ('GETDEL',)), ('l', ('LPOP', 5))):
            with self.assertRaises(ServerError):
                c.call('EVAL', script, 1, key, *command)
        state = [c.call('EXISTS', 's'), c.call('LLEN', 'l'), c.call('GET', 'before'), c.call('EXISTS', 'after')]
        self.assertEqual(state, [0, 3, b'1', 0])
        c.close()
        self.assertEqual(server.stop(), 0)
        c = server.up()
        self.addCleanup(c.close)
        self.assertEqual([c.call('EXISTS', 's'), c.call('LLEN', 'l'), c.call('GET', 'before'), c.call('EXISTS', 'after')], state)

    def test_other_copies_do_not_change_a_script_outcome(self):
        filler = [b'e' * 100] * 200
        cases = (
            ('labels', sl.at('labels', 'C'), sl.at('labels', 'C;VETTED'), sl.at('labels', 'U'), sl.at('labels', 'U')),
            ('owners', sl.at('owners', 'UNCLASSIFIED', 'u1'), sl.at('owners', 'UNCLASSIFIED', 'u1'),
             sl.at('owners', 'UNCLASSIFIED'), sl.at('owners', 'UNCLASSIFIED', 'u2')),
        )
        for mode, owner_reader, reader, lower, hidden in cases:
            with self.subTest(mode=mode):
                twins = (self.server(mode), self.server(mode))
                for c in twins:
                    c.call(*owner_reader, 'RPUSH', 'k', 'mine')
                twins[0].call(*lower, 'RPUSH', 'k', *filler)
                twins[0].call(*hidden, 'RPUSH', 'gone', *filler)
                outcomes = []
                for c in twins:
                    outcomes.append((
                        c.call(*reader, 'EXISTS', 'gone'),
                        c.call(*reader, 'EVAL', POP, 1, 'gone'),
                        c.call(*owner_reader, 'EVAL', POP, 1, 'k'),
                    ))
                self.assertEqual(outcomes[0], outcomes[1])
                self.assertEqual(outcomes[0], (0, None, b'mine'))


def main():
    global BINARY, COMPUTE_THREADS
    parser = argparse.ArgumentParser()
    parser.add_argument('--server', type=Path, default=BINARY)
    parser.add_argument('--compute-threads', type=int, default=0)
    args = parser.parse_args()
    BINARY = args.server.resolve()
    COMPUTE_THREADS = args.compute_threads
    sl.lf.COMPUTE_THREADS = COMPUTE_THREADS
    signal.alarm(180)
    suite = unittest.TestSuite(unittest.defaultTestLoader.loadTestsFromTestCase(case) for case in (LuaEdges, ScopedWriteReplies))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return 0 if result.wasSuccessful() else 1


if __name__ == '__main__':
    raise SystemExit(main())
