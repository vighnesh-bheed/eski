import argparse
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/compatibility'))
import scoped_log as sl
from support import ServerError

BINARY = ROOT / 'bin/eski'
KEYSPACE_THREADS = 0
COMPUTE_THREADS = 0
FAR = sl.FAR
SPAN = 6000
HASH_SCHEMA = ('FT.CREATE', 'items', 'PREFIX', 1, 'item:', 'SCHEMA', 'body', 'TEXT', 'NOSTEM', 'other', 'TEXT', 'NOSTEM')
JSON_SCHEMA = ('FT.CREATE', 'jitems', 'ON', 'JSON', 'PREFIX', 1, 'jitem:', 'SCHEMA', '$.body', 'AS', 'body', 'TEXT', 'NOSTEM')


def text(value):
    return value.decode() if isinstance(value, bytes) else value


class SearchExpiry(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='eski-search-expiry-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.servers = []
        self.hashes = []
        self.documents = []
        self.steps = 0

    def server(self, extra=()):
        directory = self.root / str(len(self.servers))
        directory.mkdir()
        server = sl.Server(BINARY, directory, '', ('--appendonly', 'no', '--save', '') + tuple(extra), KEYSPACE_THREADS)
        self.servers.append(server)
        self.addCleanup(server.kill)
        client = server.up()
        self.addCleanup(client.close)
        return server, client

    def clock(self, c):
        seconds, micros = (int(t) for t in c.call('TIME'))
        return seconds * 1000 + micros // 1000

    def wait_past(self, c, deadline):
        end = time.monotonic() + 30
        while time.monotonic() < end:
            if self.clock(c) > deadline:
                return
        self.fail('the server clock did not pass the deadline')

    def hash(self, c, name):
        key = 'item:' + name
        if key not in self.hashes:
            self.hashes.append(key)
        self.assertEqual(c.call('HSET', key, 'body', 'common w' + name, 'other', 'extra'), 2)
        return key

    def document(self, c, name):
        key = 'jitem:' + name
        if key not in self.documents:
            self.documents.append(key)
        self.assertEqual(c.call('JSON.SET', key, '$', '{"body":"common w%s"}' % name), 'OK')
        return key

    def found(self, c, index, query):
        reply = c.call('FT.SEARCH', index, query, 'NOCONTENT', 'LIMIT', 0, 1000)
        keys = sorted(text(key) for key in reply[1:])
        self.assertEqual(reply[0], len(keys))
        return keys

    def docs(self, c, index):
        row = c.call('FT.INFO', index)
        return dict(zip((text(name) for name in row[::2]), row[1::2]))['num_docs']

    def searched(self, c):
        return {
            'any': self.found(c, 'items', '*'),
            'body': self.found(c, 'items', 'common'),
            'other': self.found(c, 'items', 'extra'),
            'json': self.found(c, 'jitems', '*'),
            'json body': self.found(c, 'jitems', 'common'),
            'hash documents': self.docs(c, 'items'),
            'json documents': self.docs(c, 'jitems'),
        }

    def stored(self, c):
        body, other, json = [], [], []
        hashes = sorted(self.hashes)
        documents = sorted(self.documents)
        commands = []
        for key in hashes:
            commands += [('TYPE', key), ('HGET', key, 'body'), ('HGET', key, 'other')]
        commands += [('TYPE', key) for key in documents]
        replies = c.pipeline(commands)
        for at, key in enumerate(hashes):
            kind, first, second = replies[3 * at:3 * at + 3]
            if text(kind) != 'hash':
                continue
            self.assertNotIsInstance(first, ServerError)
            self.assertNotIsInstance(second, ServerError)
            if first is not None:
                body.append(key)
            if second is not None:
                other.append(key)
        for key, kind in zip(documents, replies[3 * len(hashes):]):
            if text(kind) not in ('none', 'hash', 'string'):
                json.append(key)
        return {
            'any': sorted(set(body) | set(other)),
            'body': body,
            'other': other,
            'json': json,
            'json body': json,
            'hash documents': len(set(body) | set(other)),
            'json documents': len(json),
        }

    def exact(self, c, what):
        searched = self.searched(c)
        stored = self.stored(c)
        self.assertEqual(searched, stored, what)
        return stored

    def step(self, c, *command, reply=None):
        got = c.call(*command)
        if reply is not None:
            self.assertEqual(text(got), reply, command)
        self.steps += 1
        self.exact(c, 'after %r' % (command[:4],))
        return got

    def script(self, c, near):
        rel = lambda: max(1, near - self.clock(c))
        gone, kept, body_gone = [], [], []
        h, j, s = self.hash, self.document, self.step

        s(c, 'PEXPIREAT', h(c, 'a'), near, reply=1)
        gone.append('item:a')
        s(c, 'EXPIREAT', h(c, 'b'), near // 1000, reply=1)
        gone.append('item:b')
        s(c, 'PEXPIRE', h(c, 'c'), rel(), reply=1)
        gone.append('item:c')
        s(c, 'EXPIRE', h(c, 'd'), max(1, rel() // 1000), reply=1)
        gone.append('item:d')
        s(c, 'PEXPIREAT', h(c, 'e'), FAR, reply=1)
        s(c, 'PEXPIREAT', 'item:e', near, 'LT', reply=1)
        gone.append('item:e')
        s(c, 'PEXPIREAT', h(c, 'f'), near, reply=1)
        s(c, 'PEXPIREAT', 'item:f', FAR, 'GT', reply=1)
        kept.append('item:f')
        s(c, 'PEXPIREAT', h(c, 'g'), near, 'NX', reply=1)
        s(c, 'PERSIST', 'item:g', reply=1)
        kept.append('item:g')
        s(c, 'PEXPIREAT', h(c, 'h'), near, reply=1)
        s(c, 'HSET', 'item:h', 'body', 'common rewritten', reply=0)
        s(c, 'HINCRBY', 'item:h', 'count', 3, reply=3)
        s(c, 'HDEL', 'item:h', 'count', reply=1)
        gone.append('item:h')
        s(c, 'PEXPIREAT', h(c, 'i'), FAR, reply=1)
        s(c, 'PEXPIREAT', 'item:i', near, 'XX', reply=1)
        gone.append('item:i')

        s(c, 'PEXPIREAT', h(c, 'j'), near, reply=1)
        self.hashes.append('item:j2')
        s(c, 'RENAME', 'item:j', 'item:j2', reply='OK')
        gone.append('item:j2')
        s(c, 'PEXPIREAT', h(c, 'k'), near, reply=1)
        s(c, 'RENAME', 'item:k', 'elsewhere:k', reply='OK')
        self.hashes.append('item:k3')
        s(c, 'RENAME', 'elsewhere:k', 'item:k3', reply='OK')
        gone.append('item:k3')
        h(c, 'l')
        s(c, 'PEXPIREAT', h(c, 'm'), near, reply=1)
        s(c, 'RENAME', 'item:l', 'item:m', reply='OK')
        kept.append('item:m')
        h(c, 'o')
        s(c, 'PEXPIREAT', h(c, 'n'), near, reply=1)
        s(c, 'RENAMENX', 'item:n', 'item:o', reply=0)
        s(c, 'RENAME', 'item:n', 'item:o', reply='OK')
        gone.append('item:o')

        s(c, 'PEXPIREAT', h(c, 'p'), near, reply=1)
        self.hashes.append('item:p2')
        s(c, 'COPY', 'item:p', 'item:p2', reply=1)
        gone += ['item:p', 'item:p2']
        h(c, 'r')
        s(c, 'PEXPIREAT', h(c, 'q'), near, reply=1)
        s(c, 'COPY', 'item:q', 'item:r', 'REPLACE', reply=1)
        gone += ['item:q', 'item:r']
        h(c, 's')
        s(c, 'PEXPIREAT', h(c, 't'), near, reply=1)
        s(c, 'COPY', 'item:s', 'item:t', 'REPLACE', reply=1)
        kept += ['item:s', 'item:t']

        s(c, 'PEXPIREAT', h(c, 'u'), near, reply=1)
        s(c, 'MOVE', 'item:u', 1, reply=1)
        self.assertEqual(c.call('SELECT', 1), 'OK')
        self.assertEqual(c.call('MOVE', 'item:u', 0), 1)
        self.assertEqual(c.call('HSET', 'item:v', 'body', 'common wv', 'other', 'extra'), 2)
        self.assertEqual(c.call('PEXPIREAT', 'item:v', near), 1)
        self.hashes.append('item:v')
        self.assertEqual(c.call('COPY', 'item:v', 'item:v2', 'DB', 0), 1)
        self.hashes.append('item:v2')
        self.assertEqual(c.call('SELECT', 0), 'OK')
        self.exact(c, 'after MOVE and COPY from another database')
        gone += ['item:u', 'item:v2']
        s(c, 'SWAPDB', 0, 1, reply='OK')
        s(c, 'SWAPDB', 0, 1, reply='OK')

        dump = c.call('DUMP', h(c, 'w'))
        kept.append('item:w')
        self.hashes += ['item:x', 'item:y']
        s(c, 'RESTORE', 'item:x', rel(), dump, reply='OK')
        s(c, 'RESTORE', 'item:y', near, dump, 'ABSTTL', reply='OK')
        gone += ['item:x', 'item:y']
        s(c, 'PEXPIREAT', h(c, 'z'), near, reply=1)
        s(c, 'RESTORE', 'item:z', 0, dump, 'REPLACE', reply='OK')
        kept.append('item:z')

        s(c, 'PEXPIREAT', h(c, 'aa'), near, reply=1)
        s(c, 'SET', 'item:aa', 'plain', 'KEEPTTL', reply='OK')
        s(c, 'GETEX', 'item:aa', 'PERSIST')
        s(c, 'GETEX', 'item:aa', 'PXAT', near)
        s(c, 'SET', 'item:ab', 'plain', 'PXAT', near, reply='OK')
        s(c, 'SET', 'item:ac', 'plain', 'PX', rel(), reply='OK')
        s(c, 'SET', 'item:ad', 'plain', 'EXAT', near // 1000, reply='OK')
        s(c, 'SET', 'item:ae', 'plain', 'EX', max(1, rel() // 1000), reply='OK')
        s(c, 'GETDEL', 'item:ae')
        self.hashes.append('item:ae')
        s(c, 'HSET', 'item:ae', 'body', 'common wae', 'other', 'extra', reply=2)
        kept.append('item:ae')
        s(c, 'PEXPIREAT', h(c, 'af'), near, reply=1)
        s(c, 'DEL', 'item:af', reply=1)
        s(c, 'HSET', 'item:af', 'body', 'common waf', 'other', 'extra', reply=2)
        kept.append('item:af')
        s(c, 'PEXPIREAT', h(c, 'ag'), near, reply=1)
        s(c, 'UNLINK', 'item:ag', reply=1)

        s(c, 'HPEXPIREAT', h(c, 'fa'), near, 'FIELDS', 1, 'body')
        body_gone.append('item:fa')
        s(c, 'HPEXPIREAT', h(c, 'fb'), near, 'FIELDS', 2, 'body', 'other')
        gone.append('item:fb')
        s(c, 'HEXPIREAT', h(c, 'fc'), near // 1000, 'FIELDS', 1, 'body')
        body_gone.append('item:fc')
        s(c, 'HPEXPIRE', h(c, 'fd'), rel(), 'FIELDS', 1, 'body')
        body_gone.append('item:fd')
        s(c, 'HEXPIRE', h(c, 'fe'), max(1, rel() // 1000), 'FIELDS', 1, 'body')
        body_gone.append('item:fe')
        s(c, 'HPEXPIREAT', h(c, 'ff'), near, 'FIELDS', 1, 'body')
        s(c, 'HPERSIST', 'item:ff', 'FIELDS', 1, 'body')
        kept.append('item:ff')
        s(c, 'HPEXPIREAT', h(c, 'fg'), near, 'FIELDS', 1, 'body')
        s(c, 'HSET', 'item:fg', 'body', 'common again', reply=0)
        kept.append('item:fg')
        s(c, 'HPEXPIREAT', h(c, 'fh'), near, 'FIELDS', 1, 'body')
        self.hashes += ['item:fh2', 'item:fh3']
        s(c, 'RENAME', 'item:fh', 'item:fh2', reply='OK')
        s(c, 'COPY', 'item:fh2', 'item:fh3', reply=1)
        body_gone += ['item:fh2', 'item:fh3']
        s(c, 'HPEXPIREAT', h(c, 'fi'), near, 'FIELDS', 1, 'body')
        s(c, 'PEXPIREAT', 'item:fi', FAR, reply=1)
        body_gone.append('item:fi')
        s(c, 'HPEXPIREAT', h(c, 'fj'), FAR, 'FIELDS', 1, 'body')
        s(c, 'PEXPIREAT', 'item:fj', near, reply=1)
        gone.append('item:fj')
        s(c, 'HPEXPIREAT', h(c, 'fk'), near, 'FIELDS', 1, 'body')
        s(c, 'HDEL', 'item:fk', 'body', reply=1)
        body_gone.append('item:fk')
        s(c, 'HPEXPIREAT', h(c, 'fl'), FAR, 'FIELDS', 2, 'body', 'other')
        s(c, 'HPEXPIREAT', 'item:fl', near, 'LT', 'FIELDS', 1, 'other')

        jgone, jkept = [], []
        s(c, 'PEXPIREAT', j(c, 'a'), near, reply=1)
        jgone.append('jitem:a')
        s(c, 'PEXPIREAT', j(c, 'b'), near, reply=1)
        s(c, 'PERSIST', 'jitem:b', reply=1)
        jkept.append('jitem:b')
        s(c, 'PEXPIREAT', j(c, 'c'), near, reply=1)
        s(c, 'JSON.SET', 'jitem:c', '$.body', '"common changed"', reply='OK')
        jgone.append('jitem:c')
        s(c, 'PEXPIREAT', j(c, 'd'), near, reply=1)
        self.documents += ['jitem:d2', 'jitem:d3']
        s(c, 'RENAME', 'jitem:d', 'jitem:d2', reply='OK')
        s(c, 'COPY', 'jitem:d2', 'jitem:d3', reply=1)
        jgone += ['jitem:d2', 'jitem:d3']
        j(c, 'e')
        jkept.append('jitem:e')
        s(c, 'PEXPIREAT', j(c, 'f'), near, reply=1)
        s(c, 'JSON.SET', 'jitem:f', '$', '{"body":"common whole"}', reply='OK')
        return gone, kept, body_gone, jgone, jkept

    def outcome(self, c, stored, gone, kept, body_gone, jgone, jkept):
        for key in gone:
            self.assertNotIn(key, stored['any'], key)
        for key in kept:
            self.assertIn(key, stored['body'], key)
            self.assertIn(key, stored['other'], key)
        for key in body_gone:
            self.assertNotIn(key, stored['body'], key)
            self.assertIn(key, stored['other'], key)
        for key in jgone:
            self.assertNotIn(key, stored['json'], key)
        for key in jkept:
            self.assertIn(key, stored['json'], key)

    def prepared(self, active):
        server, c = self.server()
        self.assertEqual(c.call('DEBUG', 'SET-ACTIVE-EXPIRE', 1 if active else 0), 'OK')
        self.assertEqual(c.call(*HASH_SCHEMA), 'OK')
        self.assertEqual(c.call(*JSON_SCHEMA), 'OK')
        near = self.clock(c) + SPAN
        near -= near % 1000
        lists = self.script(c, near)
        self.assertLess(self.clock(c), near - 300, 'the commands took too long to finish before the deadline')
        self.assertGreater(self.steps, 80)
        return server, c, near, lists

    def timed(self):
        return self.hashes + self.documents + ['item:aa', 'item:ab', 'item:ac', 'item:ad']

    def latest(self, c, near):
        last = near
        for at in c.pipeline([('PEXPIRETIME', key) for key in self.timed()]):
            if at > 0 and at < FAR:
                last = max(last, at)
        for reply in c.pipeline([('HPEXPIRETIME', key, 'FIELDS', 2, 'body', 'other') for key in self.hashes]):
            if isinstance(reply, list):
                for at in reply:
                    if at > 0 and at < FAR:
                        last = max(last, at)
        self.assertLess(last, near + 2500)
        return last

    def volatile(self, c):
        return sum(1 for at in c.pipeline([('PEXPIRETIME', key) for key in self.timed()]) if 0 < at < FAR)

    def test_every_deadline_command_keeps_search_exact_while_expired_keys_wait(self):
        server, c, near, lists = self.prepared(False)
        last = self.latest(c, near)
        size = c.call('DBSIZE')
        self.wait_past(c, last)
        searched = self.searched(c)
        self.assertEqual(c.call('DBSIZE'), size)
        stored = self.stored(c)
        self.assertEqual(searched, stored)
        self.outcome(c, stored, *lists)
        self.assertEqual(self.exact(c, 'after the lazy removals'), stored)

    def test_every_deadline_command_keeps_search_exact_with_active_expiry(self):
        server, c, near, lists = self.prepared(True)
        last = self.latest(c, near)
        self.wait_past(c, last)
        stored = self.exact(c, 'right after the deadline')
        self.outcome(c, stored, *lists)
        sl.wait_for(lambda: self.volatile(c) == 0, what='the expired keys to be removed')
        self.assertEqual(self.exact(c, 'after the active removals'), stored)

    def test_reload_and_restart_keep_the_deadlines(self):
        directory = self.root / 'kept'
        directory.mkdir()
        server = sl.Server(BINARY, directory, '', ('--appendonly', 'no'), KEYSPACE_THREADS)
        self.addCleanup(server.kill)
        c = server.up()
        self.assertEqual(c.call('DEBUG', 'SET-ACTIVE-EXPIRE', 0), 'OK')
        self.assertEqual(c.call(*HASH_SCHEMA), 'OK')
        self.assertEqual(c.call(*JSON_SCHEMA), 'OK')
        near = self.clock(c) + 5000
        for name in ('a', 'b', 'c', 'd'):
            self.hash(c, name)
            self.document(c, name)
        self.assertEqual(c.call('PEXPIREAT', 'item:a', near), 1)
        self.assertEqual(c.call('PEXPIREAT', 'jitem:a', near), 1)
        c.call('HPEXPIREAT', 'item:b', near, 'FIELDS', 1, 'body')
        c.call('HPEXPIREAT', 'item:c', near, 'FIELDS', 2, 'body', 'other')
        before = self.exact(c, 'before the reload')
        self.assertEqual(c.call('DEBUG', 'RELOAD'), 'OK')
        self.assertEqual(self.exact(c, 'after the reload'), before)
        self.assertEqual(c.call('SAVE'), 'OK')
        server.stop()
        c = server.up()
        self.addCleanup(c.close)
        self.assertEqual(c.call('DEBUG', 'SET-ACTIVE-EXPIRE', 0), 'OK')
        self.assertEqual(self.exact(c, 'after the restart'), before)
        self.assertLess(self.clock(c), near - 200, 'the restart took too long to finish before the deadline')
        self.wait_past(c, near)
        searched = self.searched(c)
        stored = self.stored(c)
        self.assertEqual(searched, stored)
        self.assertEqual(stored['any'], ['item:b', 'item:d'])
        self.assertEqual(stored['body'], ['item:d'])
        self.assertEqual(stored['json'], ['jitem:b', 'jitem:c', 'jitem:d'])
        self.assertEqual(self.exact(c, 'after the lazy removals'), stored)

    def test_flush_and_recreate_start_from_nothing(self):
        server, c = self.server()
        self.assertEqual(c.call('DEBUG', 'SET-ACTIVE-EXPIRE', 0), 'OK')
        self.assertEqual(c.call(*HASH_SCHEMA), 'OK')
        self.assertEqual(c.call(*JSON_SCHEMA), 'OK')
        near = self.clock(c) + 1500
        for name in ('a', 'b', 'c'):
            self.step(c, 'PEXPIREAT', self.hash(c, name), near, reply=1)
            self.step(c, 'PEXPIREAT', self.document(c, name), near, reply=1)
        self.assertEqual(c.call('FLUSHDB'), 'OK')
        self.assertEqual(c.call(*HASH_SCHEMA), 'OK')
        self.assertEqual(c.call(*JSON_SCHEMA), 'OK')
        self.exact(c, 'after FLUSHDB')
        for name in ('a', 'b'):
            self.hash(c, name)
            self.document(c, name)
        self.step(c, 'PEXPIREAT', 'item:b', near, reply=1)
        self.assertEqual(c.call('FLUSHALL'), 'OK')
        self.assertEqual(c.call(*HASH_SCHEMA), 'OK')
        self.assertEqual(c.call(*JSON_SCHEMA), 'OK')
        self.exact(c, 'after FLUSHALL')
        for name in ('a', 'b'):
            self.hash(c, name)
            self.document(c, name)
        self.step(c, 'PEXPIREAT', 'item:a', near, reply=1)
        self.step(c, 'PEXPIREAT', 'jitem:a', near, reply=1)
        self.assertEqual(c.call('FT.DROPINDEX', 'items'), 'OK')
        self.assertEqual(c.call(*HASH_SCHEMA), 'OK')
        sl.indexed(c, 'items')
        self.exact(c, 'after the index was created again')
        self.step(c, 'FT.ALTER', 'items', 'SCHEMA', 'ADD', 'more', 'TAG', reply='OK')
        self.assertLess(self.clock(c), near - 100, 'the commands took too long to finish before the deadline')
        self.wait_past(c, near)
        searched = self.searched(c)
        stored = self.stored(c)
        self.assertEqual(searched, stored)
        self.assertEqual(stored['any'], ['item:b'])
        self.assertEqual(stored['json'], ['jitem:b'])


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--server', default=str(BINARY))
    parser.add_argument('--keyspace-threads', type=int, default=0)
    parser.add_argument('--compute-threads', type=int, default=0)
    parser.add_argument('--ports', default=os.getenv('ESKI_SEARCH_PORTS', ''))
    parser.add_argument('--span', type=int, default=SPAN)
    args, names = parser.parse_known_args()
    BINARY = Path(args.server).resolve()
    KEYSPACE_THREADS = args.keyspace_threads
    SPAN = args.span
    COMPUTE_THREADS = args.compute_threads
    sl.lf.COMPUTE_THREADS = COMPUTE_THREADS
    if args.ports:
        sl.use_ports(args.ports)
    unittest.main(argv=[sys.argv[0]] + names, verbosity=1)
