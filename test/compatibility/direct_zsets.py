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
LISTPACK = 119
PALERMO = (13.361389, 38.115556, b'Palermo')
CATANIA = (15.087269, 37.502669, b'Catania')


def pairs(prefix, count, first=0):
    result = []
    for i in range(count):
        result += [first + i, b'%s%02d' % (prefix, i)]
    return result


class DirectZsets(unittest.TestCase):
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

    def entries(self, key):
        return self.client.call('ZRANGE', key, 0, -1, 'WITHSCORES')

    def blocked(self, count):
        wait_for(lambda: info(self.client, 'clients')['blocked_clients'] == str(count), timeout=30, label='%d blocked clients' % count)

    def fixture(self):
        c = self.client
        c.call('ZADD', 'packed', *pairs(b'm', 16))
        c.call('ZADD', 'ints', 1, 100, 2, -7, 3.5, 4000000000, 4, b'')
        c.call('ZADD', 'mixed', '-inf', b'low', 0, b'zero', '+inf', b'top', 0.25, b'quarter')
        c.call('ZADD', 'big', *pairs(b'b', 200))
        c.call('ZADD', 'wide', 1, b'w', 2, LONG)
        c.call('ZADD', 'timed', 1, b'a', 2, b'b')
        c.call('PEXPIRE', 'timed', 100000000)
        c.call('GEOADD', 'geo', *PALERMO, *CATANIA)
        return ('packed', 'ints', 'mixed', 'big', 'wide', 'timed', 'geo')

    def snapshot(self, keys):
        c = self.client
        return {key: [self.entries(key), self.encoding(key), c.call('DEBUG', 'DIGEST-VALUE', key), c.call('DUMP', key)] for key in keys}

    def renamed(self, snapshot, suffix):
        return {key[:-len(suffix)]: value for key, value in snapshot.items()}

    def test_forms_encodings_and_memory(self):
        c = self.client
        self.fixture()
        expected = {'packed': 'listpack', 'ints': 'listpack', 'mixed': 'listpack', 'big': 'skiplist', 'wide': 'skiplist', 'timed': 'listpack', 'geo': 'listpack'}
        for key, name in expected.items():
            self.assertEqual(self.encoding(key), name, key)
            self.assertIn('encoding:' + name + ' ', c.call('DEBUG', 'OBJECT', key))
            self.assertEqual(c.call('TYPE', key), 'zset')
        c.call('ZADD', 'z:500000', *pairs(b'm', 16))
        self.assertIn(c.call('MEMORY', 'USAGE', 'z:500000') - SLOT - KEY_CELL, (LISTPACK, LISTPACK + 1))
        self.assertEqual(c.call('ZADD', 'ints', *pairs(b'n', 130)), 130)
        self.assertEqual(self.encoding('ints'), 'skiplist')
        self.assertEqual(c.call('ZADD', 'mixed', 9, LONG), 1)
        self.assertEqual(self.encoding('mixed'), 'skiplist')
        self.assertEqual(len(c.call('SCAN', 0, 'TYPE', 'zset', 'COUNT', 1000)[1]), 8)
        for key in ('p1', 'p2'):
            c.call('ZADD', key, *pairs(b'p', 5))
        piped = c.pipeline([('ZADD', 'p1', 9, b'x'), ('MEMORY', 'USAGE', 'p1'), ('ZINCRBY', 'p1', 2, b'p01'), ('MEMORY', 'USAGE', 'p1'), ('ZADD', 'n1', 9, b'x'), ('MEMORY', 'USAGE', 'n1'), ('ZPOPMIN', 'p1', 2), ('MEMORY', 'USAGE', 'p1')])
        single = [c.call('ZADD', 'p2', 9, b'x'), c.call('MEMORY', 'USAGE', 'p2'), c.call('ZINCRBY', 'p2', 2, b'p01'), c.call('MEMORY', 'USAGE', 'p2')]
        single += [c.call('ZADD', 'n2', 9, b'x'), c.call('MEMORY', 'USAGE', 'n2'), c.call('ZPOPMIN', 'p2', 2), c.call('MEMORY', 'USAGE', 'p2')]
        self.assertEqual(piped, single)

    def test_writes_and_reads(self):
        c = self.client
        c.call('ZADD', 'a', 1, b'one', 2, b'two', 3, b'three')
        self.assertEqual(self.encoding('a'), 'listpack')
        self.assertEqual(c.call('ZADD', 'a', 'NX', 5, b'one', 4, b'four'), 1)
        self.assertEqual(c.call('ZADD', 'a', 'XX', 'CH', 10, b'one', 9, b'nine'), 1)
        self.assertEqual(c.call('ZADD', 'a', 'GT', 'CH', 5, b'one', 7, b'two'), 1)
        self.assertEqual(c.call('ZADD', 'a', 'LT', 'CH', 1, b'three'), 1)
        self.assertEqual(c.call('ZADD', 'a', 'INCR', 2, b'four'), b'6')
        self.assertIsNone(c.call('ZADD', 'a', 'NX', 'INCR', 2, b'four'))
        self.assertEqual(c.call('ZINCRBY', 'a', 0.5, b'three'), b'1.5')
        self.assertEqual(self.entries('a'), [b'three', b'1.5', b'four', b'6', b'two', b'7', b'one', b'10'])
        self.assertEqual(c.call('ZCARD', 'a'), 4)
        self.assertEqual(c.call('ZSCORE', 'a', b'two'), b'7')
        self.assertEqual(c.call('ZMSCORE', 'a', b'one', b'none'), [b'10', None])
        self.assertEqual(c.call('ZRANK', 'a', b'two'), 2)
        self.assertEqual(c.call('ZREVRANK', 'a', b'two', 'WITHSCORE'), [1, b'7'])
        self.assertEqual(c.call('ZCOUNT', 'a', 2, '(10'), 2)
        self.assertEqual(c.call('ZLEXCOUNT', 'a', '-', '+'), 4)
        self.assertEqual(c.call('ZRANGE', 'a', '(1.5', 10, 'BYSCORE', 'LIMIT', 1, 2), [b'two', b'one'])
        self.assertEqual(c.call('ZRANGE', 'a', 0, 1, 'REV'), [b'one', b'two'])
        self.assertEqual(c.call('ZREVRANGEBYSCORE', 'a', 7, 6, 'WITHSCORES'), [b'two', b'7', b'four', b'6'])
        cursor, page = c.call('ZSCAN', 'a', 0)
        self.assertEqual((cursor, len(page)), (b'0', 8))
        self.assertTrue(set(c.call('ZRANDMEMBER', 'a', 3)) <= {b'one', b'two', b'three', b'four'})
        self.assertEqual(len(c.call('ZRANDMEMBER', 'a', -10, 'WITHSCORES')), 20)
        self.assertIn(c.call('ZRANDMEMBER', 'a'), (b'one', b'two', b'three', b'four'))
        self.assertEqual(c.call('ZREM', 'a', b'four', b'none'), 1)
        self.assertEqual(c.call('ZREMRANGEBYSCORE', 'a', '-inf', 2), 1)
        self.assertEqual(c.call('ZREMRANGEBYLEX', 'a', '[a', '[b'), 0)
        self.assertEqual(c.call('ZREMRANGEBYRANK', 'a', 0, 0), 1)
        self.assertEqual(self.entries('a'), [b'one', b'10'])
        self.assertEqual(self.encoding('a'), 'listpack')
        self.assertEqual(c.call('ZREM', 'a', b'one'), 1)
        self.assertEqual(c.call('EXISTS', 'a'), 0)
        c.call('ZADD', 'n', '+inf', b'm')
        dump = c.call('DUMP', 'n')
        with self.assertRaises(ServerError):
            c.call('ZINCRBY', 'n', '-inf', b'm')
        with self.assertRaises(ServerError):
            c.call('ZADD', 'n', 'INCR', '-inf', b'm')
        with self.assertRaises(ServerError):
            c.call('ZADD', 'n', 1, b'x', b'nan', b'y')
        self.assertEqual((c.call('DUMP', 'n'), c.call('ZSCORE', 'n', b'm')), (dump, b'inf'))
        self.assertEqual(c.call('ZADD', 'missing', 'XX', 1, b'a'), 0)
        self.assertEqual(c.call('EXISTS', 'missing'), 0)
        c.call('SET', 'str', 'v')
        with self.assertRaises(ServerError):
            c.call('ZADD', 'str', 1, b'a')
        with self.assertRaises(ServerError):
            c.call('ZUNIONSTORE', 'out', 2, 'n', 'str')
        self.assertEqual(c.call('EXISTS', 'out'), 0)
        c.call('ZADD', 'over', 1, b'a')
        c.call('SET', 'over', 'replaced')
        self.assertEqual(c.call('GET', 'over'), b'replaced')
        c.call('ZADD', 'sorted', 3, b'c', 1, b'a', 2, b'b')
        self.assertEqual(c.call('SORT', 'sorted', 'ALPHA'), [b'a', b'b', b'c'])
        self.assertEqual(c.call('SORT', 'sorted', 'BY', 'nosort'), [b'a', b'b', b'c'])
        self.assertEqual(c.call('SORT', 'sorted', 'ALPHA', 'STORE', 'sorted'), 3)
        self.assertEqual(c.call('TYPE', 'sorted'), 'list')

    def test_pops_and_blocked_clients(self):
        c = self.client
        c.call('ZADD', 'p', *pairs(b'm', 100))
        popped = c.call('ZPOPMIN', 'p', 95)
        self.assertEqual((len(popped), popped[:4]), (190, [b'm00', b'0', b'm01', b'1']))
        self.assertEqual(c.call('ZPOPMAX', 'p'), [b'm99', b'99'])
        self.assertEqual(c.call('ZMPOP', 1, 'p', 'MAX', 'COUNT', 2), [b'p', [[b'm98', b'98'], [b'm97', b'97']]])
        self.assertEqual(c.call('BZPOPMIN', 'p', 0), [b'p', b'm95', b'95'])
        self.assertEqual(self.encoding('p'), 'listpack')
        self.assertEqual(c.call('BZMPOP', 0, 1, 'p', 'MIN', 'COUNT', 5), [b'p', [[b'm96', b'96']]])
        self.assertEqual(c.call('EXISTS', 'p'), 0)
        self.assertEqual(c.call('ZPOPMIN', 'p'), [])
        c.call('ZADD', 'ints', 1, 100, 2, b'x', 3, -7)
        self.assertEqual(c.call('ZPOPMIN', 'ints', 2), [b'100', b'1', b'x', b'2'])
        self.assertEqual(c.call('ZPOPMAX', 'ints', 0), [])
        self.assertEqual(self.entries('ints'), [b'-7', b'3'])
        waiter = self.server.client(timeout=60)
        waiter.send('BZPOPMAX', 'bk', 'other', 0)
        self.blocked(1)
        self.assertEqual(c.call('ZADD', 'bk', 1, b'a', 2, b'b'), 2)
        self.assertEqual(waiter.reply(), [b'bk', b'b', b'2'])
        self.assertEqual((self.entries('bk'), self.encoding('bk')), ([b'a', b'1'], 'listpack'))
        waiter.send('BZMPOP', 0, 1, 'bk2', 'MIN', 'COUNT', 3)
        self.blocked(1)
        c.call('ZADD', 'bk2', 1, b'only')
        self.assertEqual(waiter.reply(), [b'bk2', [[b'only', b'1']]])
        self.assertEqual(c.call('EXISTS', 'bk2'), 0)
        waiter.send('BZPOPMIN', 'bk3', 0)
        self.blocked(1)
        c.call('ZADD', 'src3', 5, b'c', 6, b'd')
        self.assertEqual(c.call('COPY', 'src3', 'bk3'), 1)
        self.assertEqual(waiter.reply(), [b'bk3', b'c', b'5'])
        self.assertEqual(self.entries('bk3'), [b'd', b'6'])
        waiter.send('BZPOPMIN', 'bk4', 0)
        self.blocked(1)
        c.call('ZADD', 'src4', 7, b'e')
        self.assertEqual(c.call('ZUNIONSTORE', 'bk4', 1, 'src4'), 1)
        self.assertEqual(waiter.reply(), [b'bk4', b'e', b'7'])
        self.assertEqual(c.call('EXISTS', 'bk4'), 0)

    def test_store_forms(self):
        c = self.client
        c.call('ZADD', 's1', 1, b'x', 2, b'y')
        c.call('ZADD', 's2', 3, b'y', 4, b'z')
        c.call('SADD', 'set', b'x', b'w')
        self.assertEqual(c.call('ZUNIONSTORE', 's1', 3, 's1', 's2', 'set', 'WEIGHTS', 1, 2, 3), 4)
        self.assertEqual(self.entries('s1'), [b'w', b'3', b'x', b'4', b'y', b'8', b'z', b'8'])
        self.assertEqual(c.call('ZINTERSTORE', 's2', 2, 's2', 's1', 'AGGREGATE', 'MAX'), 2)
        self.assertEqual(self.entries('s2'), [b'y', b'8', b'z', b'8'])
        self.assertEqual(c.call('ZUNION', 2, 's2', 'set', 'WITHSCORES'), [b'w', b'1', b'x', b'1', b'y', b'8', b'z', b'8'])
        self.assertEqual(c.call('ZINTERCARD', 2, 's2', 's1'), 2)
        self.assertEqual(c.call('ZDIFF', 2, 's1', 's2'), [b'w', b'x'])
        self.assertEqual(c.call('ZDIFFSTORE', 's1', 2, 's1', 's2'), 2)
        self.assertEqual(self.entries('s1'), [b'w', b'3', b'x', b'4'])
        self.assertEqual(c.call('ZRANGESTORE', 's1', 's1', 1, 1), 1)
        self.assertEqual(self.entries('s1'), [b'x', b'4'])
        self.assertEqual(c.call('ZDIFFSTORE', 's1', 2, 's1', 's1'), 0)
        self.assertEqual(c.call('EXISTS', 's1'), 0)
        for key in ('s2',):
            self.assertEqual(self.encoding(key), 'listpack')
        c.call('ZADD', 'h', *pairs(b'h', 150))
        self.assertEqual(c.call('ZRANGESTORE', 'h', 'h', 0, 9), 10)
        self.assertEqual(self.encoding('h'), 'listpack')
        c.call('ZADD', 'h2', *pairs(b'h', 150))
        self.assertEqual(c.call('ZUNIONSTORE', 'h3', 1, 'h2'), 150)
        self.assertEqual(self.encoding('h3'), 'skiplist')
        c.call('GEOADD', 'g', *PALERMO, *CATANIA)
        self.assertEqual(self.encoding('g'), 'listpack')
        c.call('CONFIG', 'SET', 'zset-max-listpack-entries', 0)
        c.call('GEOADD', 'gs', *PALERMO, *CATANIA)
        c.call('CONFIG', 'SET', 'zset-max-listpack-entries', 128)
        self.assertEqual(self.encoding('gs'), 'skiplist')
        for command in (('GEODIST', b'Palermo', b'Catania', 'km'), ('GEOHASH', b'Palermo', b'Catania', b'none'), ('GEOPOS', b'Palermo', b'none'), ('ZRANGE', 0, -1, 'WITHSCORES')):
            self.assertEqual(c.call(command[0], 'g', *command[1:]), c.call(command[0], 'gs', *command[1:]), command[0])
        search = ('FROMLONLAT', 15, 37, 'BYRADIUS', 200, 'km', 'ASC', 'WITHCOORD', 'WITHDIST', 'WITHHASH')
        self.assertEqual(c.call('GEOSEARCH', 'g', *search), c.call('GEOSEARCH', 'gs', *search))
        self.assertEqual(c.call('GEOSEARCHSTORE', 'g', 'g', 'FROMMEMBER', b'Palermo', 'BYRADIUS', 100, 'km'), 1)
        self.assertEqual((c.call('ZCARD', 'g'), self.encoding('g')), (1, 'listpack'))
        c.call('GEOADD', 'g', *CATANIA)
        self.assertEqual(c.call('GEORADIUS', 'g', 15, 37, 200, 'km', 'STORE', 'gr'), 2)
        self.assertEqual(c.call('ZRANGE', 'gr', 0, -1, 'WITHSCORES'), c.call('ZRANGE', 'gs', 0, -1, 'WITHSCORES'))
        self.assertEqual(c.call('GEORADIUSBYMEMBER', 'g', b'Catania', 200, 'km', 'STOREDIST', 'g'), 2)
        self.assertEqual(self.encoding('g'), 'listpack')
        self.assertEqual(c.call('ZRANGE', 'g', 0, 0), [b'Catania'])
        self.assertEqual(c.call('GEORADIUS', 'g', 0, 0, 1, 'km', 'STORE', 'g'), 0)
        self.assertEqual(c.call('EXISTS', 'g'), 0)

    def test_keyspace_operations(self):
        c = self.client
        keys = self.fixture()
        before = self.snapshot(keys)
        for key in keys:
            self.assertEqual(c.call('COPY', key, key + ':copy'), 1)
        self.assertEqual(self.renamed(self.snapshot([key + ':copy' for key in keys]), ':copy'), before)
        self.assertEqual(c.call('ZADD', 'packed', 99, b'extra'), 1)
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
        wait_for(lambda: int(info(c, 'memory')['used_memory_dataset']) == dataset, timeout=60, label='the flushed sorted sets to be released')

    def test_persistence_round_trips(self):
        c = self.client
        keys = self.fixture()
        before = self.snapshot(keys)
        dumps = {key: before[key][3] for key in keys}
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
            c.call('ZADD', 'packed', 1000, b'after-rewrite')
            c.call('ZREM', 'packed', b'after-rewrite')
            c.call('ZINCRBY', 'packed', 0, b'm03')
            self.assertEqual(c.call('DEBUG', 'LOADAOF'), 'OK')
            self.assertEqual(c.call('DEBUG', 'DIGEST'), digest)
            self.assertEqual(self.snapshot(keys), before)
            c.call('CONFIG', 'SET', 'appendonly', 'no')


def main():
    global BINARY, WORKERS, PORT
    parser = argparse.ArgumentParser(description='Small sorted sets held directly in their slots behave, persist and account like sorted sets behind an object, through commands, blocked clients, stores, copies, moves, flushes, reloads and rewrites.')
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
    return 0 if unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(DirectZsets)).wasSuccessful() else 1


if __name__ == '__main__':
    raise SystemExit(main())
