import argparse
import os
from pathlib import Path
import signal
import sys
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/threading'))
from support import Server, ServerError, info, wait_for

BINARY = ROOT / 'bin/eski'
WORKERS = 0
PORT = 0
LONG = b'x' * 70
SLOT = 19
KEY_CELL = 8
LISTPACK = 87


def members(prefix, count):
    return [b'%s%02d' % (prefix, i) for i in range(count)]


class DirectSets(unittest.TestCase):
    def setUp(self):
        self.server = Server(BINARY, workers=0, arguments=('--keyspace-threads', str(WORKERS)))
        if PORT:
            self.server.port = PORT
        self.addCleanup(self.server.close)
        self.server.start()
        self.client = self.server.client(timeout=60)

    def restart(self):
        self.server.stop()
        self.server.start()
        self.client = self.server.client(timeout=60)

    def encoding(self, key):
        return self.client.call('OBJECT', 'ENCODING', key).decode()

    def members(self, key):
        return sorted(self.client.call('SMEMBERS', key))

    def fixture(self):
        c = self.client
        c.call('SADD', 'ints', 1, 2, 3, -40000, 7)
        c.call('SADD', 'packed', *members(b'm', 16))
        c.call('SADD', 'mixed', 5, b'five', b'')
        c.call('SADD', 'big', *members(b'b', 99), *members(b'c', 99))
        c.call('SADD', 'wide', b'w', LONG)
        c.call('SADD', 'timed', b'a', b'b')
        c.call('PEXPIRE', 'timed', 100000000)
        return ('ints', 'packed', 'mixed', 'big', 'wide', 'timed')

    def snapshot(self, keys):
        c = self.client
        result = {}
        for key in keys:
            encoding = self.encoding(key)
            entry = [self.members(key), encoding, c.call('DEBUG', 'DIGEST-VALUE', key)]
            if encoding != 'hashtable':
                entry.append(c.call('DUMP', key))
            result[key] = entry
        return result

    def renamed(self, snapshot, suffix):
        return {key[:-len(suffix)]: value for key, value in snapshot.items()}

    def test_forms_encodings_and_memory(self):
        c = self.client
        self.fixture()
        expected = {'ints': 'intset', 'packed': 'listpack', 'mixed': 'listpack', 'big': 'hashtable', 'wide': 'hashtable', 'timed': 'listpack'}
        for key, name in expected.items():
            self.assertEqual(self.encoding(key), name, key)
            self.assertIn('encoding:' + name + ' ', c.call('DEBUG', 'OBJECT', key))
            self.assertEqual(c.call('TYPE', key), 'set')
        c.call('SADD', 's:500000', *members(b'm', 16))
        self.assertIn(c.call('MEMORY', 'USAGE', 's:500000') - SLOT - KEY_CELL, (LISTPACK, LISTPACK + 1))
        self.assertEqual(c.call('SADD', 'ints', b'word'), 1)
        self.assertEqual(self.encoding('ints'), 'listpack')
        self.assertEqual(c.call('SADD', 'ints', LONG), 1)
        self.assertEqual(self.encoding('ints'), 'hashtable')
        self.assertEqual(len(c.call('SCAN', 0, 'TYPE', 'set', 'COUNT', 1000)[1]), 7)
        for key in ('p1', 'p2', 'p3'):
            c.call('SADD', key, *members(b'p', 5))
        c.call('SADD', 'p3', *members(b'q', 200))
        piped = c.pipeline([('SADD', 'p1', b'x'), ('MEMORY', 'USAGE', 'p1'), ('SADD', 'p3', b'x'), ('MEMORY', 'USAGE', 'p3'), ('SADD', 'n1', b'x'), ('MEMORY', 'USAGE', 'n1')])
        single = [c.call('SADD', 'p2', b'x'), c.call('MEMORY', 'USAGE', 'p2')]
        c.call('SADD', 'p4', *members(b'p', 5))
        c.call('SADD', 'p4', *members(b'q', 200))
        single += [c.call('SADD', 'p4', b'x'), c.call('MEMORY', 'USAGE', 'p4'), c.call('SADD', 'n2', b'x'), c.call('MEMORY', 'USAGE', 'n2')]
        self.assertEqual(piped, single)

    def test_commands_match_set_semantics(self):
        c = self.client
        c.call('SADD', 'a', 1, 2, 3, 4)
        c.call('SADD', 'b', 3, 4, 5, b'z')
        c.call('SADD', 'h', *members(b'h', 150), 3)
        self.assertEqual(c.call('SISMEMBER', 'a', 2), 1)
        self.assertEqual(c.call('SMISMEMBER', 'b', 3, 9, b'z'), [1, 0, 1])
        self.assertEqual(c.call('SCARD', 'b'), 4)
        self.assertEqual(sorted(c.call('SINTER', 'a', 'b')), [b'3', b'4'])
        self.assertEqual(sorted(c.call('SUNION', 'a', 'b')), sorted([b'1', b'2', b'3', b'4', b'5', b'z']))
        self.assertEqual(sorted(c.call('SDIFF', 'a', 'b')), [b'1', b'2'])
        self.assertEqual(c.call('SINTERCARD', 2, 'a', 'b'), 2)
        self.assertEqual(sorted(c.call('SINTER', 'a', 'h')), [b'3'])
        self.assertEqual(c.call('SUNIONSTORE', 'a', 'a', 'b'), 6)
        self.assertEqual(self.members('a'), sorted([b'1', b'2', b'3', b'4', b'5', b'z']))
        self.assertEqual(self.encoding('a'), 'listpack')
        self.assertEqual(c.call('SINTERSTORE', 'b', 'b', 'a', 'b'), 4)
        self.assertEqual(c.call('SDIFFSTORE', 'a', 'a', 'b'), 2)
        self.assertEqual(self.members('a'), [b'1', b'2'])
        self.assertEqual(self.encoding('a'), 'intset')
        self.assertEqual(c.call('SDIFFSTORE', 'a', 'a', 'a'), 0)
        self.assertEqual(c.call('EXISTS', 'a'), 0)
        self.assertEqual(c.call('SINTERSTORE', 'hs', 'h', 'h'), 151)
        self.assertEqual(self.encoding('hs'), 'hashtable')
        c.call('SADD', 'pop', *members(b'm', 100))
        popped = c.call('SPOP', 'pop', 95)
        self.assertEqual(len(set(popped)), 95)
        rest = self.members('pop')
        self.assertEqual(sorted(popped + rest), sorted(members(b'm', 100)))
        self.assertEqual(self.encoding('pop'), 'listpack')
        popped = c.call('SPOP', 'pop', 2)
        self.assertEqual(sorted(popped + self.members('pop')), sorted(rest))
        last = self.members('pop')
        self.assertEqual(sorted(c.call('SPOP', 'pop', 10)), last)
        self.assertEqual(c.call('EXISTS', 'pop'), 0)
        c.call('SADD', 'one', b'only')
        self.assertEqual(c.call('SPOP', 'one'), b'only')
        self.assertEqual(c.call('EXISTS', 'one'), 0)
        c.call('SADD', 'r', *members(b'r', 10))
        self.assertTrue(set(c.call('SRANDMEMBER', 'r', 5)) <= set(members(b'r', 10)))
        self.assertEqual(len(c.call('SRANDMEMBER', 'r', -20)), 20)
        cursor, page = c.call('SSCAN', 'r', 0, 'MATCH', 'r0*')
        self.assertEqual((cursor, sorted(page)), (b'0', members(b'r', 10)))
        self.assertEqual(c.call('SREM', 'r', *members(b'r', 10)), 10)
        self.assertEqual(c.call('EXISTS', 'r'), 0)
        c.call('SET', 'str', 'v')
        with self.assertRaises(ServerError):
            c.call('SADD', 'str', 1)
        c.call('SADD', 'r', 1)
        c.call('SET', 'r', 'overwritten')
        self.assertEqual(c.call('GET', 'r'), b'overwritten')
        c.call('SADD', 'sorted', 3, 1, 2)
        self.assertEqual(c.call('SORT', 'sorted'), [b'1', b'2', b'3'])
        self.assertEqual(c.call('SORT', 'sorted', 'STORE', 'sorted'), 3)
        self.assertEqual(c.call('TYPE', 'sorted'), 'list')
        c.call('SADD', 'zs', 1, 2)
        c.call('ZADD', 'zz', 5, 2)
        self.assertEqual(c.call('ZUNIONSTORE', 'zu', 2, 'zs', 'zz'), 2)
        self.assertEqual(c.call('ZRANGE', 'zu', 0, -1, 'WITHSCORES'), [b'1', b'1', b'2', b'6'])

    def test_smove_cases(self):
        c = self.client
        c.call('SADD', 'src', 1, 2, b'x')
        c.call('SADD', 'dst', 9)
        self.assertEqual(c.call('SMOVE', 'src', 'src', 1), 1)
        self.assertEqual(c.call('SMOVE', 'src', 'src', 5), 0)
        self.assertEqual(c.call('SMOVE', 'src', 'dst', 1), 1)
        self.assertEqual((self.members('src'), self.members('dst')), ([b'2', b'x'], [b'1', b'9']))
        self.assertEqual(c.call('SMOVE', 'src', 'fresh', b'x'), 1)
        self.assertEqual((self.members('fresh'), self.encoding('fresh')), ([b'x'], 'listpack'))
        self.assertEqual(c.call('SMOVE', 'src', 'dst', 2), 1)
        self.assertEqual(c.call('EXISTS', 'src'), 0)
        self.assertEqual(self.members('dst'), [b'1', b'2', b'9'])
        c.call('SADD', 'hsrc', *members(b'h', 150))
        self.assertEqual(c.call('SMOVE', 'hsrc', 'dst', b'h07'), 1)
        self.assertEqual(self.encoding('dst'), 'listpack')
        c.call('SADD', 'dst', LONG)
        self.assertEqual(c.call('SMOVE', 'dst', 'fresh', LONG), 1)
        self.assertEqual(self.encoding('dst'), 'hashtable')
        self.assertEqual(self.encoding('fresh'), 'hashtable')
        c.call('SET', 'str', 'v')
        with self.assertRaises(ServerError):
            c.call('SMOVE', 'fresh', 'str', b'x')
        self.assertEqual(self.members('fresh'), sorted([b'x', LONG]))

    def test_keyspace_operations(self):
        c = self.client
        keys = self.fixture()
        before = self.snapshot(keys)
        for key in keys:
            self.assertEqual(c.call('COPY', key, key + ':copy'), 1)
        self.assertEqual(self.renamed(self.snapshot([key + ':copy' for key in keys]), ':copy'), before)
        self.assertEqual(c.call('SADD', 'packed', b'extra'), 1)
        self.assertEqual(self.snapshot(['packed:copy'])['packed:copy'], before['packed'])
        self.assertEqual(c.call('MOVE', 'ints:copy', 1), 1)
        self.assertEqual(c.call('RENAME', 'mixed:copy', 'renamed'), 'OK')
        self.assertEqual(self.snapshot(['renamed'])['renamed'], before['mixed'])
        self.assertEqual(c.call('SWAPDB', 0, 1), 'OK')
        self.assertEqual(self.snapshot(['ints:copy'])['ints:copy'], before['ints'])
        self.assertEqual(c.call('SWAPDB', 0, 1), 'OK')
        self.assertEqual(c.call('FLUSHALL', 'ASYNC'), 'OK')
        wait_for(lambda: info(c, 'memory')['lazyfree_pending_objects'] == '0', timeout=60, label='the async flush')
        self.assertEqual(c.call('DBSIZE'), 0)
        dataset = int(info(c, 'memory')['used_memory_dataset'])
        self.fixture()
        self.assertGreater(int(info(c, 'memory')['used_memory_dataset']), dataset)
        self.assertEqual(c.call('FLUSHALL'), 'OK')
        wait_for(lambda: int(info(c, 'memory')['used_memory_dataset']) == dataset, timeout=60, label='the flushed sets to be released')

    def test_persistence_round_trips(self):
        c = self.client
        keys = self.fixture()
        before = self.snapshot(keys)
        dumps = {key: c.call('DUMP', key) for key in keys}
        digest = c.call('DEBUG', 'DIGEST')
        self.assertEqual(c.call('DEBUG', 'RELOAD'), 'OK')
        self.assertEqual(c.call('DEBUG', 'DIGEST'), digest)
        self.assertEqual(self.snapshot(keys), before)
        for key in keys:
            self.assertEqual(c.call('RESTORE', key + ':r', 0, dumps[key]), 'OK')
            self.assertEqual(self.renamed(self.snapshot([key + ':r']), ':r'), {key: before[key]})
            c.call('DEL', key + ':r')
        self.assertEqual(c.call('BGSAVE'), 'Background saving started')
        wait_for(lambda: info(c, 'persistence')['rdb_bgsave_in_progress'] == '0', timeout=60, label='BGSAVE')
        self.assertEqual(info(c, 'persistence')['rdb_last_bgsave_status'], 'ok')
        self.restart()
        c = self.client
        self.assertEqual(c.call('DEBUG', 'DIGEST'), digest)
        self.assertEqual(self.snapshot(keys), before)
        for preamble in ('yes', 'no'):
            c.call('CONFIG', 'SET', 'aof-use-rdb-preamble', preamble)
            c.call('CONFIG', 'SET', 'appendonly', 'yes')
            wait_for(lambda: info(c, 'persistence')['aof_rewrite_in_progress'] == '0' and info(c, 'persistence')['aof_rewrite_scheduled'] == '0', timeout=60, label='the AOF rewrite')
            c.call('SADD', 'packed', b'after-rewrite')
            c.call('SREM', 'packed', b'after-rewrite')
            self.assertEqual(c.call('DEBUG', 'LOADAOF'), 'OK')
            self.assertEqual(c.call('DEBUG', 'DIGEST'), digest)
            self.assertEqual(self.snapshot(keys), before)
            c.call('CONFIG', 'SET', 'appendonly', 'no')


def main():
    global BINARY, WORKERS, PORT
    parser = argparse.ArgumentParser(description='Small sets held directly in their slots behave, persist and account like sets behind an object, through commands, copies, moves, flushes, reloads and rewrites.')
    parser.add_argument('--server', type=Path, default=BINARY)
    parser.add_argument('--keyspace-threads', type=int, choices=(0, 2), default=0)
    parser.add_argument('--port', type=int, default=0)
    args = parser.parse_args()
    BINARY, WORKERS, PORT = args.server.resolve(), args.keyspace_threads, args.port
    if not BINARY.is_file():
        parser.error('existing binary required')
    if os.environ.get('ASAN_OPTIONS'):
        os.environ['ASAN_OPTIONS'] += ':detect_stack_use_after_return=1'
    signal.alarm(600)
    return 0 if unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(DirectSets)).wasSuccessful() else 1


if __name__ == '__main__':
    raise SystemExit(main())
