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
LISTPACK = 167
SCHEMA = ('SCHEMA', 'title', 'TEXT', 'n', 'NUMERIC', 'SORTABLE', 'tag', 'TAG')
DOCS = (('alpha comet', 3, 'red'), ('beta comet', 1, 'blue'), ('gamma star', 2, 'red'), ('delta star', 5, 'green'))


def pairs(prefix, count):
    result = []
    for i in range(count):
        result += [b'f%s%02d' % (prefix, i), b'v%s%02d' % (prefix, i)]
    return result


def twin(value):
    if isinstance(value, list):
        return [twin(item) for item in value]
    if isinstance(value, bytes) and value[:2] in (b'd:', b't:'):
        return b'x:' + value[2:]
    return value


class DirectHashes(unittest.TestCase):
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

    def fields(self, key):
        flat = self.client.call('HGETALL', key)
        return sorted(zip(flat[::2], flat[1::2]))

    def fixture(self):
        c = self.client
        c.call('HSET', 'packed', *pairs(b'', 16))
        c.call('HSET', 'ints', 'a', 1, 'b', -7, 'c', 4000000000)
        c.call('HSET', 'mixed', b'', b'', 'x', 1.5)
        c.call('HSET', 'big', *pairs(b'b', 600))
        c.call('HSET', 'wide', 'w', LONG)
        c.call('HSET', 'volatile', 'a', 1, 'b', 2)
        c.call('HPEXPIRE', 'volatile', 100000000, 'FIELDS', 1, 'a')
        c.call('HSET', 'timed', 'a', 1)
        c.call('PEXPIRE', 'timed', 100000000)
        return ('packed', 'ints', 'mixed', 'big', 'wide', 'volatile', 'timed')

    def snapshot(self, keys):
        c = self.client
        result = {}
        for key in keys:
            encoding = self.encoding(key)
            entry = [self.fields(key), encoding, c.call('DEBUG', 'DIGEST-VALUE', key)]
            if encoding != 'hashtable':
                entry.append(c.call('DUMP', key))
            result[key] = entry
        return result

    def renamed(self, snapshot, suffix):
        return {key[:-len(suffix)]: value for key, value in snapshot.items()}

    def test_forms_encodings_and_memory(self):
        c = self.client
        self.fixture()
        expected = {'packed': 'listpack', 'ints': 'listpack', 'mixed': 'listpack', 'big': 'hashtable', 'wide': 'hashtable', 'volatile': 'listpackex', 'timed': 'listpack'}
        for key, name in expected.items():
            self.assertEqual(self.encoding(key), name, key)
            self.assertIn('encoding:' + name + ' ', c.call('DEBUG', 'OBJECT', key))
            self.assertEqual(c.call('TYPE', key), 'hash')
        c.call('HSET', 'h:500000', *pairs(b'', 16))
        self.assertIn(c.call('MEMORY', 'USAGE', 'h:500000') - SLOT - KEY_CELL, (LISTPACK, LISTPACK + 1))
        self.assertEqual(c.call('HSET', 'ints', *pairs(b'n', 600)), 600)
        self.assertEqual(self.encoding('ints'), 'hashtable')
        self.assertEqual(c.call('HSET', 'mixed', 'long', LONG), 1)
        self.assertEqual(self.encoding('mixed'), 'hashtable')
        self.assertEqual(len(c.call('SCAN', 0, 'TYPE', 'hash', 'COUNT', 1000)[1]), 8)
        for key in ('p1', 'p2'):
            c.call('HSET', key, *pairs(b'p', 5))
        piped = c.pipeline([('HSET', 'p1', 'x', 9), ('MEMORY', 'USAGE', 'p1'), ('HINCRBY', 'p1', 'x', 2), ('MEMORY', 'USAGE', 'p1'), ('HSET', 'n1', 'x', 9), ('MEMORY', 'USAGE', 'n1'), ('HDEL', 'p1', b'fp01', b'fp02'), ('MEMORY', 'USAGE', 'p1')])
        single = [c.call('HSET', 'p2', 'x', 9), c.call('MEMORY', 'USAGE', 'p2'), c.call('HINCRBY', 'p2', 'x', 2), c.call('MEMORY', 'USAGE', 'p2')]
        single += [c.call('HSET', 'n2', 'x', 9), c.call('MEMORY', 'USAGE', 'n2'), c.call('HDEL', 'p2', b'fp01', b'fp02'), c.call('MEMORY', 'USAGE', 'p2')]
        self.assertEqual(piped, single)

    def test_writes_and_reads(self):
        c = self.client
        self.assertEqual(c.call('HSET', 'h', 'a', 1, 'b', 'two'), 2)
        self.assertEqual(c.call('HMSET', 'h', 'c', 3), 'OK')
        self.assertEqual(c.call('HSETNX', 'h', 'a', 9), 0)
        self.assertEqual(c.call('HSETNX', 'h', 'd', 4), 1)
        self.assertEqual(c.call('HINCRBY', 'h', 'a', 10), 11)
        self.assertEqual(c.call('HINCRBYFLOAT', 'h', 'c', 0.5), b'3.5')
        self.assertEqual(self.encoding('h'), 'listpack')
        dump = c.call('DUMP', 'h')
        for command in (('HINCRBY', 'h', 'b', 1), ('HINCRBYFLOAT', 'h', 'b', 1), ('HINCRBY', 'h', 'a', 9223372036854775807)):
            with self.assertRaises(ServerError):
                c.call(*command)
        self.assertEqual(c.call('DUMP', 'h'), dump)
        self.assertEqual(c.call('HGET', 'h', 'b'), b'two')
        self.assertEqual(c.call('HMGET', 'h', 'a', 'none', 'c'), [b'11', None, b'3.5'])
        self.assertEqual(c.call('HGETALL', 'h'), [b'a', b'11', b'b', b'two', b'c', b'3.5', b'd', b'4'])
        self.assertEqual(c.call('HKEYS', 'h'), [b'a', b'b', b'c', b'd'])
        self.assertEqual(c.call('HVALS', 'h'), [b'11', b'two', b'3.5', b'4'])
        self.assertEqual((c.call('HLEN', 'h'), c.call('HEXISTS', 'h', 'd'), c.call('HSTRLEN', 'h', 'b')), (4, 1, 3))
        self.assertIn(c.call('HRANDFIELD', 'h'), (b'a', b'b', b'c', b'd'))
        self.assertEqual(len(c.call('HRANDFIELD', 'h', -6, 'WITHVALUES')), 12)
        self.assertEqual(sorted(c.call('HRANDFIELD', 'h', 10)), [b'a', b'b', b'c', b'd'])
        self.assertEqual(c.call('HSCAN', 'h', 0, 'MATCH', 'a'), [b'0', [b'a', b'11']])
        self.assertEqual(c.call('HTTL', 'h', 'FIELDS', 2, 'a', 'none'), [-1, -2])
        self.assertEqual(c.call('HPERSIST', 'h', 'FIELDS', 1, 'a'), [-1])
        self.assertEqual(self.encoding('h'), 'listpack')
        self.assertEqual(c.call('HDEL', 'h', 'a', 'none'), 1)
        self.assertEqual(c.call('HDEL', 'h', 'b', 'c', 'd'), 3)
        self.assertEqual(c.call('EXISTS', 'h'), 0)
        c.call('SET', 'str', 'v')
        with self.assertRaises(ServerError):
            c.call('HSET', 'str', 'f', 'v')
        c.call('HSET', 'over', 'f', 'v')
        c.call('SET', 'over', 'replaced')
        self.assertEqual(c.call('GET', 'over'), b'replaced')
        c.call('RPUSH', 'list', 3, 1, 2)
        for i in (1, 2, 3):
            c.call('HSET', 'w_%d' % i, 'rank', 10 - i, 'name', 'n%d' % i)
        self.assertEqual(c.call('SORT', 'list', 'BY', 'w_*->rank', 'GET', 'w_*->name'), [b'n3', b'n2', b'n1'])

    def test_field_expiry_promotes(self):
        c = self.client
        c.call('HSET', 'e', 'a', 1, 'b', 2)
        direct = c.call('MEMORY', 'USAGE', 'e')
        self.assertEqual(c.call('HPEXPIRE', 'e', 100000, 'FIELDS', 1, 'a'), [1])
        self.assertEqual(self.encoding('e'), 'listpackex')
        self.assertGreaterEqual(c.call('MEMORY', 'USAGE', 'e'), direct + 40)
        self.assertEqual(c.call('HPERSIST', 'e', 'FIELDS', 1, 'a'), [1])
        self.assertEqual((self.encoding('e'), c.call('HTTL', 'e', 'FIELDS', 1, 'a')), ('listpackex', [-1]))
        c.call('HSET', 'miss', 'a', 1)
        self.assertEqual(c.call('HPEXPIRE', 'miss', 100000, 'FIELDS', 1, 'none'), [-2])
        self.assertEqual(c.call('HGETALL', 'miss'), [b'a', b'1'])
        self.assertEqual(c.call('HEXPIRE', 'absent', 100, 'FIELDS', 1, 'a'), [-2])
        c.call('HSET', 'short', 'a', 1, 'b', 2)
        self.assertEqual(c.call('HPEXPIRE', 'short', 1, 'FIELDS', 1, 'b'), [1])
        wait_for(lambda: c.call('HLEN', 'short') == 1, timeout=30, label='the field to expire')
        self.assertEqual(c.call('HGETALL', 'short'), [b'a', b'1'])
        self.assertEqual(c.call('HPEXPIRE', 'short', 0, 'FIELDS', 1, 'a'), [2])
        self.assertEqual(c.call('EXISTS', 'short'), 0)
        c.call('HSET', 'reload', 'a', 1, 'b', 2)
        c.call('HPEXPIRE', 'reload', 100000000, 'FIELDS', 1, 'b')
        before = (c.call('DUMP', 'reload'), c.call('HPEXPIRETIME', 'reload', 'FIELDS', 2, 'a', 'b'))
        self.assertEqual(c.call('DEBUG', 'RELOAD'), 'OK')
        self.assertEqual((c.call('DUMP', 'reload'), c.call('HPEXPIRETIME', 'reload', 'FIELDS', 2, 'a', 'b')), before)
        self.assertEqual(self.encoding('reload'), 'listpackex')

    def search_replies(self, index):
        c = self.client
        queries = (('comet', 'RETURN', 2, 'title', 'n', 'SORTBY', 'n'), ('@tag:{red}', 'RETURN', 1, 'n', 'SORTBY', 'n', 'DESC'),
                   ('*', 'NOCONTENT', 'SORTBY', 'n'), ('@n:[2 3]', 'RETURN', 1, 'title', 'SORTBY', 'n'), ('star', 'NOCONTENT', 'SORTBY', 'n'))
        replies = [twin(c.call('FT.SEARCH', index, *query)) for query in queries]
        replies.append(c.call('FT.AGGREGATE', index, '*', 'LOAD', 3, '@title', '@n', '@tag', 'SORTBY', 2, '@n', 'ASC'))
        counts = dict(zip(*[iter(c.call('FT.INFO', index))] * 2))
        replies.append([counts[name] for name in ('num_docs', 'num_terms', 'num_records')])
        return replies

    def test_search_over_direct_hashes(self):
        c = self.client
        for i, (title, n, tag) in enumerate(DOCS):
            c.call('HSET', 'd:%d' % i, 'title', title, 'n', n, 'tag', tag)
        self.assertEqual(c.call('FT.CREATE', 'late', 'ON', 'HASH', 'PREFIX', 1, 'd:', *SCHEMA), 'OK')
        self.assertEqual(c.call('FT.CREATE', 'twin', 'ON', 'HASH', 'PREFIX', 1, 't:', *SCHEMA), 'OK')
        c.call('CONFIG', 'SET', 'hash-max-listpack-entries', 0)
        for i, (title, n, tag) in enumerate(DOCS):
            c.call('HSET', 't:%d' % i, 'title', title, 'n', n, 'tag', tag)
        c.call('CONFIG', 'SET', 'hash-max-listpack-entries', 512)
        self.assertEqual((self.encoding('d:0'), self.encoding('t:0')), ('listpack', 'hashtable'))
        self.assertEqual(self.search_replies('late'), self.search_replies('twin'))
        self.assertEqual(c.call('FT.SEARCH', 'late', 'comet', 'NOCONTENT', 'SORTBY', 'n'), [2, b'd:1', b'd:0'])
        writes = (('HSET', '0', 'title', 'epsilon star'), ('HDEL', '1', 'tag'), ('HINCRBY', '2', 'n', 5), ('HSETNX', '3', 'tag', 'blue'),
                  ('HINCRBYFLOAT', '3', 'n', 0.5), ('RENAME', '2', '9'), ('HPEXPIRE', '9', 100000, 'FIELDS', 1, 'tag'))
        for name, key, *rest in writes:
            for prefix in ('d:', 't:'):
                target = [prefix + value if name == 'RENAME' else value for value in rest]
                c.call(name, prefix + key, *target)
            self.assertEqual(self.search_replies('late'), self.search_replies('twin'), name)
        for prefix in ('d:', 't:'):
            c.call('HPEXPIRE', prefix + '0', 1, 'FIELDS', 1, 'title')
            c.call('MOVE', prefix + '1', 1)
            c.call('DEL', prefix + '3')
        wait_for(lambda: c.call('HLEN', 'd:0') == 2 and c.call('HLEN', 't:0') == 2, timeout=30, label='the titles to expire')
        self.assertEqual(self.search_replies('late'), self.search_replies('twin'))
        self.assertEqual(c.call('FT.SEARCH', 'late', '*', 'NOCONTENT', 'SORTBY', 'n'), [2, b'd:0', b'd:9'])

    def test_keyspace_operations(self):
        c = self.client
        keys = self.fixture()
        before = self.snapshot(keys)
        for key in keys:
            self.assertEqual(c.call('COPY', key, key + ':copy'), 1)
        self.assertEqual(self.renamed(self.snapshot([key + ':copy' for key in keys]), ':copy'), before)
        self.assertEqual(c.call('HSET', 'packed', 'extra', 1), 1)
        self.assertEqual(self.snapshot(['packed:copy'])['packed:copy'], before['packed'])
        self.assertEqual(c.call('MOVE', 'ints:copy', 1), 1)
        self.assertEqual(c.call('RENAME', 'mixed:copy', 'renamed'), 'OK')
        self.assertEqual(self.snapshot(['renamed'])['renamed'], before['mixed'])
        self.assertEqual(c.call('RENAME', 'volatile:copy', 'volatile:moved'), 'OK')
        self.assertEqual(self.snapshot(['volatile:moved'])['volatile:moved'], before['volatile'])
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
        wait_for(lambda: int(info(c, 'memory')['used_memory_dataset']) == dataset, timeout=60, label='the flushed hashes to be released')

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
            c.call('HSET', 'packed', 'after-rewrite', 1)
            c.call('HDEL', 'packed', 'after-rewrite')
            c.call('HINCRBY', 'ints', 'a', 0)
            self.assertEqual(c.call('DEBUG', 'LOADAOF'), 'OK')
            self.assertEqual(c.call('DEBUG', 'DIGEST'), digest)
            self.assertEqual(self.snapshot(keys), before)
            c.call('CONFIG', 'SET', 'appendonly', 'no')


def main():
    global BINARY, WORKERS, PORT
    parser = argparse.ArgumentParser(description='Small hashes held directly in their slots behave, persist, index and account like hashes behind an object, through commands, field expiry, search indexes, copies, moves, flushes, reloads and rewrites.')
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
    return 0 if unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(DirectHashes)).wasSuccessful() else 1


if __name__ == '__main__':
    raise SystemExit(main())
