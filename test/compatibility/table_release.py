import argparse
from pathlib import Path
import re
import signal
import sys
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/threading'))
from support import Server, info, wait_for

BINARY = ROOT / 'bin/eski'
WORKERS = 0
PORT = 0
GRAIN = 2 << 20
STRIDES = (32, 128, 128)
KEYS = 600000
SOURCE_CAP = 655424
TARGET_CAP = 983136


def table_bytes(capacity):
    return (((capacity + 63) & ~63) + capacity * 18 + 4095) & ~4095


def value_of(i):
    if i % 997 == 0:
        return b'%06d' % i * 900
    return b'v%d' % i


def batches(items, size=2000):
    for start in range(0, len(items), size):
        yield items[start:start + size]


class TableRelease(unittest.TestCase):
    def setUp(self):
        self.server = Server(BINARY, workers=0, arguments=('--keyspace-threads', str(WORKERS), '--activerehashing', 'no'))
        if PORT:
            self.server.port = PORT
        self.addCleanup(self.server.close)
        self.server.start()
        self.client = self.server.client(timeout=120)
        self.db = 0

    def run_all(self, commands):
        replies = []
        for chunk in batches(commands):
            replies.extend(self.client.pipeline(chunk))
        return replies

    def fill(self):
        commands = []
        for i in range(KEYS):
            if i % 101 == 0:
                commands.append(('HSET', 'h:%d' % i, 'f', 'f%d' % i, 'g', i))
            elif i % 13 == 0:
                commands.append(('SET', 'k:%d' % i, value_of(i), 'EX', 100000))
            else:
                commands.append(('SET', 'k:%d' % i, value_of(i)))
        self.assertEqual(set(map(str, self.run_all(commands))), {'OK', '2'})

    def names(self):
        return {('h:%d' if i % 101 == 0 else 'k:%d') % i for i in range(KEYS)}

    def state(self):
        text = self.client.call('DEBUG', 'HTSTATS', self.db).decode()
        caps = [int(found) for found in re.findall(r'table size: (\d+)', text)]
        index = re.search(r'rehash index: (\d+)', text)
        rehashing = int(info(self.client, 'memory')['mem_overhead_db_hashtable_rehashing'])
        return caps, int(index.group(1)) if index else -1, rehashing

    def released(self):
        def caught_up():
            caps, index, rehashing = self.state()
            self.assertEqual(caps, [SOURCE_CAP, TARGET_CAP])
            freed = table_bytes(SOURCE_CAP) - rehashing
            self.assertTrue(freed >= 0 and freed % GRAIN == 0, freed)
            self.assertLessEqual(freed, sum(stride * index for stride in STRIDES))
            return (freed,) if freed >= sum(max(0, stride * index // GRAIN - 1) * GRAIN for stride in STRIDES) else None
        return wait_for(caught_up, timeout=60, label='the release of migrated groups')[0]

    def consistent(self, migrating):
        stats = self.client.call('MEMORY', 'STATS')
        fields = dict(zip(stats[::2], stats[1::2]))
        lut = fields[b'overhead.db.hashtable.lut']
        self.assertEqual(lut, sum(value[1] for name, value in fields.items() if re.fullmatch(rb'db\.\d+', name)))
        rehashing = fields[b'overhead.db.hashtable.rehashing']
        if migrating:
            self.assertTrue(0 < rehashing < table_bytes(SOURCE_CAP) and lut == rehashing + table_bytes(TARGET_CAP), (lut, rehashing))
        else:
            self.assertEqual(rehashing, 0)
        return lut

    def advance(self, want):
        ordinal = 0
        while True:
            freed = self.released()
            if freed >= want:
                return freed
            commands = [('SET', 'k:%d' % i, value_of(i)) for i in range(ordinal, ordinal + 20000) if i % 101 and i % 13]
            ordinal += 20000
            self.assertLess(ordinal, KEYS, 'the migration released too little')
            self.assertEqual(set(self.run_all(commands)), {'OK'})

    def read_everything(self):
        c = self.client
        strings = [i for i in range(KEYS) if i % 101]
        for chunk in batches(strings, 5000):
            self.assertEqual(c.call('MGET', *['k:%d' % i for i in chunk]), [value_of(i) for i in chunk])
        hashes = range(0, KEYS, 101)
        self.assertEqual(self.run_all([('HGET', 'h:%d' % i, 'f') for i in hashes]), [b'f%d' % i for i in hashes])
        self.assertEqual(set(self.run_all([('OBJECT', 'ENCODING', 'h:%d' % i) for i in hashes])), {b'listpack'})
        for i in range(13, KEYS, 13 * 97):
            if i % 101:
                self.assertGreater(c.call('TTL', 'k:%d' % i), 0)
        cursor, found = b'0', set()
        while True:
            cursor, page = c.call('SCAN', cursor, 'COUNT', 2000)
            found.update(name.decode() for name in page)
            if cursor == b'0':
                break
        self.assertEqual(found, self.names())
        self.assertEqual(len(c.call('KEYS', '*')), KEYS)
        self.assertEqual(c.call('DBSIZE'), KEYS)
        names = self.names()
        for _ in range(100):
            self.assertIn(c.call('RANDOMKEY').decode(), names)
        return c.call('DEBUG', 'DIGEST')

    def bgsave(self):
        c = self.client
        before = int(info(c, 'persistence')['rdb_saves'])
        self.assertEqual(c.call('BGSAVE'), 'Background saving started')
        wait_for(lambda: int(info(c, 'persistence')['rdb_saves']) > before and info(c, 'persistence')['rdb_bgsave_in_progress'] == '0', timeout=120, label='BGSAVE')
        self.assertEqual(info(c, 'persistence')['rdb_last_bgsave_status'], 'ok')

    def finish(self):
        self.client.call('CONFIG', 'SET', 'activerehashing', 'yes')
        wait_for(lambda: self.state()[2] == 0, timeout=120, label='the end of the migration')
        self.client.call('CONFIG', 'SET', 'activerehashing', 'no')

    def test_readers_snapshots_and_reload_beside_released_pages(self):
        self.fill()
        digest = self.client.call('DEBUG', 'DIGEST')
        freed = self.advance(2 * GRAIN)
        self.consistent(True)
        self.assertEqual(self.read_everything(), digest)
        self.bgsave()
        self.assertGreaterEqual(self.released(), freed)
        self.consistent(True)
        self.assertEqual(self.client.call('DEBUG', 'RELOAD'), 'OK')
        self.assertEqual(self.client.call('DEBUG', 'DIGEST'), digest)
        self.finish()
        self.assertEqual(self.read_everything(), digest)
        self.assertEqual(self.consistent(False), table_bytes(TARGET_CAP))

    def test_swaps_and_flushes_return_released_bytes(self):
        c = self.client
        for flush in (('FLUSHALL',), ('FLUSHALL', 'ASYNC'), ('SWAPDB', 0, 1)):
            self.fill()
            digest = c.call('DEBUG', 'DIGEST')
            freed = self.advance(2 * GRAIN)
            self.consistent(True)
            self.assertEqual(c.call(*flush), 'OK')
            if flush[0] == 'SWAPDB':
                c.call('SELECT', 1)
                self.db = 1
                self.assertGreaterEqual(self.released(), freed)
                self.consistent(True)
                digest = c.call('DEBUG', 'DIGEST')
                self.assertGreater(self.advance(freed + GRAIN), freed)
                self.consistent(True)
                self.finish()
                self.assertEqual(self.read_everything(), digest)
                self.assertEqual(self.consistent(False), table_bytes(TARGET_CAP))
                continue
            wait_for(lambda: info(c, 'memory')['lazyfree_pending_objects'] == '0' and self.consistent(False) == 0, timeout=120, label='the release of the flushed tables')
            self.assertEqual(c.call('DBSIZE'), 0)


def main():
    global BINARY, WORKERS, PORT
    parser = argparse.ArgumentParser(description='Pages of migrated key table groups are released during a migration while readers, snapshots, reloads, swaps and flushes run beside them.')
    parser.add_argument('--server', type=Path, default=BINARY)
    parser.add_argument('--keyspace-threads', type=int, choices=(0, 2), default=0)
    parser.add_argument('--port', type=int, default=0)
    args = parser.parse_args()
    BINARY, WORKERS, PORT = args.server.resolve(), args.keyspace_threads, args.port
    if not BINARY.is_file():
        parser.error('existing binary required')
    signal.alarm(1200)
    return 0 if unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(TableRelease)).wasSuccessful() else 1


if __name__ == '__main__':
    raise SystemExit(main())
