import argparse
import hashlib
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
WRONGTYPE = 'WRONGTYPE Operation against a key holding the wrong kind of value'
JSON_WRONGTYPE = 'Existing key has wrong Redis type'

WRITES = (
    ('SET', 's:int', '12345'),
    ('SET', 's:emb', 'hello'),
    ('SET', 's:int-slab', '123456789012345'),
    ('SET', 's:emb-slab', 'a' * 30),
    ('SET', 's:raw-slab', 'r' * 100),
    ('SET', 's:raw-heap', 'h' * 5000),
    ('SET', 's:app', 'abc'),
    ('APPEND', 's:app', 'def'),
    ('RPUSH', 'l:lp', 'a', 'b', 'c'),
    ('RPUSH', 'l:ql', *[('%03d' % i) * 30 for i in range(200)]),
    ('SADD', 'set:int', 1, 2, 3),
    ('SADD', 'set:lp', 'a', 'b', 'c'),
    ('SADD', 'set:ht', *['m%d' % i for i in range(200)]),
    ('ZADD', 'z:lp', 1, 'a', 2, 'b'),
    ('ZADD', 'z:sl', *[part for i in range(200) for part in (i, 'm%d' % i)]),
    ('HSET', 'h:lp', 'f', 'v'),
    ('HSET', 'h:lpex', 'f', 'v', 'g', 'w'),
    ('HPEXPIREAT', 'h:lpex', 4102444800000, 'FIELDS', 1, 'f'),
    ('HSET', 'h:ht', *[part for i in range(200) for part in ('f%d' % i, 'v%d' % i)]),
    ('HSET', 'h:ht', 'long', 'x' * 100),
    ('XADD', 'x', '1-1', 'f', 'v'),
    ('XADD', 'x', '2-1', 'g', 'w'),
    ('XGROUP', 'CREATE', 'x', 'grp', 0),
    ('VADD', 'v', 'VALUES', 3, '0.1', '0.2', '0.3', 'e1'),
    ('VADD', 'v', 'VALUES', 3, '0.4', '0.5', '0.6', 'e2'),
    ('JSON.SET', 'j', '$', '{"a":[1,2,{"b":"c"}],"d":null}'),
)

EXPECTED = {
    's:int': ('string', 'int', 'int', '87bd525966d10a3c492133f6bc3ae1436d09f560', '2c5b5b9ba782916c15819260d191cf1ab4c005af214564d7aa3306cd5f486402'),
    's:emb': ('string', 'embstr', 'embstr', 'a7c115232a1b69bbfc1db9ba0c174a5443318cf5', '3dfa62c7e7a63629d11f3c992bf0a098755cc224e7cc4f5a0b16301d447da728'),
    's:int-slab': ('string', 'int', 'int', 'd8e13e809a8119a53ee60b647bf44c6ea3bcd065', 'a3f0b210fee6acfc5501bb495feacbaf171e7d4d1b6419654f7a1f55772932a4'),
    's:emb-slab': ('string', 'embstr', 'embstr', '2767cdfc3f9832ec0b007c79a0f5cb40bd793d2a', 'ff62fb93caa12d04a0498a0c583e87489dd9bcf9bd59a7e1e7f007efbeb21d48'),
    's:raw-slab': ('string', 'raw', 'raw', '5d95bb9e02f38f267d46561fe3f7cd46fdfff9e9', '49907d3984f6b189f50437e62c7934f9cf927f8276398cd98907eec22daf713e'),
    's:raw-heap': ('string', 'raw', 'raw', 'd75b762d1ad997895a0180c388da507bbbf10a9e', '8c166b04119f5c0cba559fe2520a7da5f8cdab627de7ded71bf7bf86222e06f5'),
    's:app': ('string', 'raw', 'embstr', '9288320f149cbf1d64a3a410403d2d958c3507d3', '1f90c5b73599e5793169e4b67a5b7abb5b85e89aa6c0ad3ee45b47e4f3b7c6c4'),
    'l:lp': ('list', 'listpack', 'listpack', 'c908159d431e38f472af26653957c804acd8664b', '57a21966a790d57b18b030a5013da671dbfb11a103204e95699fe9cd4691a689'),
    'l:ql': ('list', 'quicklist', 'quicklist', 'cb7ce58118eeb34834ecfde192cee5419cfa22f2', '8a5bd48795a1d1cecd906dd9244bbb5e19a634cd2b9ea31ccd5872451d0148a9'),
    'set:int': ('set', 'intset', 'intset', '9131dc3c5c6cd9f352f799df5e2fd0898a840810', '5b65e5500a355b26d2593bd61e8e3293ff69140aadf56fbbcb2ad82e0c2c1c8b'),
    'set:lp': ('set', 'listpack', 'listpack', 'd25a160ba8f431317925408d9ff7d19240988aee', '9dd33eb8c240fb5cec1a1804174458dc7e3d2d389f01651a09ac063312ae832f'),
    'set:ht': ('set', 'hashtable', 'hashtable', 'e7609b14822b9479b3a2ae15f77f791f5ce2dadf', (903, 0x02)),
    'z:lp': ('zset', 'listpack', 'listpack', '71a6f1ab6251b9ccb76378c1d6397753950a4156', 'c0235e814f30fab0716d02987e702303d2c5c893395cd81d5bc2799adee45b17'),
    'z:sl': ('zset', 'skiplist', 'skiplist', '8f0876361342d7e4c75e90bf33930067f933a3a1', '739827816d0ddc958e816aae90a1e12c527508adc665efbd7314e323c22b325f'),
    'h:lp': ('hash', 'listpack', 'listpack', 'afd55537865be2afedb12188456dcd8e87181c18', 'c013a071ee62d2cfe7b4d071639f6d4a2310810241e7e88e0deff0a1088ae9e4'),
    'h:lpex': ('hash', 'listpackex', 'listpackex', '63b4986f24c9eb5bf39cdafa4a15710a684d8c33', '3c728647836f49c3f95d64c75e1a1fac9ba8867fac1f49d391b4dd5e4ba9dd50'),
    'h:ht': ('hash', 'hashtable', 'hashtable', 'ebf803502fa10c8744903297d17ffed7f9d02372', (1811, 0x04)),
    'x': ('stream', 'stream', 'stream', '7f7daa8895b9b6b3937671816517206c7a2f4aa5', '7d02765f561b40a56ee0c74f0eecfcbf59cb476cc391225f48ebd9fcba2c0753'),
    'v': ('vectorset', 'raw', 'raw', 'ee99252fe55c8e7e7bf571fb4f0e8f0691c19776', 0x07),
    'j': ('ReJSON-RL', 'raw', 'raw', '3e1fbcfc4efb9ca89de6e92823020edd3ac35130', '6c3894dec37904c4fe84e1d4b30d3466f936f974e7938c3614d905c25f74aedc'),
}

READS = {'string': ('STRLEN',), 'list': ('LLEN',), 'set': ('SCARD',), 'zset': ('ZCARD',), 'hash': ('HLEN',), 'stream': ('XLEN',),
         'vectorset': ('VCARD',), 'ReJSON-RL': ('JSON.TYPE',)}
WRITES_OF = {'string': ('APPEND', 'y'), 'list': ('LPUSH', 'y'), 'set': ('SADD', 'y'), 'zset': ('ZADD', 1, 'y'), 'hash': ('HSET', 'f', 'y'),
             'stream': ('XADD', '*', 'f', 'y'), 'vectorset': ('VADD', 'VALUES', 3, '0.1', '0.2', '0.3', 'y'), 'ReJSON-RL': ('JSON.SET', '$', 2)}


class ValueTypes(unittest.TestCase):
    def setUp(self):
        self.server = Server(BINARY, workers=0, arguments=('--keyspace-threads', str(WORKERS), '--appendonly', 'yes'), queue_ping=WORKERS > 0)
        self.addCleanup(self.server.close)
        self.server.start()
        self.client = self.server.client()
        self.resp3 = self.server.client()
        self.resp3.call('HELLO', 3)
        for command in WRITES:
            self.client.call(*command)

    def scan(self, kind):
        cursor, found = b'0', []
        while True:
            cursor, page = self.client.call('SCAN', cursor, 'TYPE', kind, 'COUNT', 1000)
            found += [name.decode() for name in page]
            if cursor == b'0':
                return sorted(found)

    def check(self, reloaded, before=None):
        c = self.client
        self.assertEqual(sorted(name.decode() for name in c.call('KEYS', '*')), sorted(EXPECTED))
        dumps = {}
        for key, (kind, encoding, after, digest, dump) in EXPECTED.items():
            want = after if reloaded else encoding
            for client in (c, self.resp3):
                self.assertEqual(client.call('TYPE', key), kind, key)
                self.assertEqual(client.call('OBJECT', 'ENCODING', key), want.encode(), key)
            self.assertIn(' encoding:%s ' % want, c.call('DEBUG', 'OBJECT', key), key)
            self.assertEqual(c.call('DEBUG', 'DIGEST-VALUE', key), [digest], key)
            payload = c.call('DUMP', key)
            if isinstance(dump, str):
                self.assertEqual(hashlib.sha256(payload).hexdigest(), dump, key)
            elif isinstance(dump, tuple):
                self.assertEqual((len(payload), payload[0]), dump, key)
            else:
                self.assertEqual(payload[0], dump, key)
                if before is not None:
                    self.assertEqual(payload, before[key], key)
            dumps[key] = payload
        for kind in READS:
            self.assertEqual(self.scan(kind), sorted(key for key, row in EXPECTED.items() if row[0] == kind), kind)
        return dumps

    def rewrite(self, preamble):
        c = self.client
        self.assertEqual(c.call('CONFIG', 'SET', 'aof-use-rdb-preamble', preamble), 'OK')
        self.assertTrue(c.call('BGREWRITEAOF').startswith('Background append only file rewriting'))

        def finished():
            fields = info(c, 'persistence')
            return fields['aof_rewrite_in_progress'] == '0' and fields['aof_rewrite_scheduled'] == '0'

        wait_for(finished, timeout=60, label='the AOF rewrite')
        self.assertEqual(info(c, 'persistence')['aof_last_bgrewrite_status'], 'ok')
        self.assertEqual(c.call('DEBUG', 'LOADAOF'), 'OK')

    def test_tags_survive_debug_reload(self):
        before = self.check(False)
        self.assertEqual(self.client.call('DEBUG', 'RELOAD'), 'OK')
        self.check(True, before)

    def test_tags_survive_aof_rewrites_with_and_without_a_snapshot_base(self):
        before = self.check(False)
        for preamble in ('yes', 'no'):
            self.rewrite(preamble)
            self.check(True, before)

    def test_restore_keeps_type_encoding_content_and_payload(self):
        c = self.client
        before = self.check(False)
        self.assertEqual(c.call('DEBUG', 'RELOAD'), 'OK')
        for key, (kind, _, after, digest, dump) in EXPECTED.items():
            copy = 'copy:' + key
            self.assertEqual(c.call('RESTORE', copy, 0, before[key]), 'OK', key)
            self.assertEqual(c.call('TYPE', copy), kind, key)
            self.assertEqual(c.call('OBJECT', 'ENCODING', copy), after.encode(), key)
            self.assertEqual(c.call('DEBUG', 'DIGEST-VALUE', copy), [digest], key)
            payload = c.call('DUMP', copy)
            if isinstance(dump, tuple):
                self.assertEqual((len(payload), payload[0]), dump, key)
            else:
                self.assertEqual(payload, before[key], key)

    def test_every_other_type_answers_wrongtype(self):
        c = self.client
        for key, row in EXPECTED.items():
            for kind, (name, *rest) in READS.items():
                c.send(name, key, *rest)
                reply = c.reply()
                if kind == row[0]:
                    self.assertNotIsInstance(reply, ServerError, (key, name))
                else:
                    self.assertEqual(str(reply), JSON_WRONGTYPE if kind == 'ReJSON-RL' else WRONGTYPE, (key, name))
            for kind, (name, *rest) in WRITES_OF.items():
                if kind == row[0]:
                    continue
                c.send(name, key, *rest)
                reply = c.reply()
                self.assertEqual(str(reply), JSON_WRONGTYPE if kind == 'ReJSON-RL' else WRONGTYPE, (key, name))
        self.check(False)


def main():
    global BINARY, WORKERS
    parser = argparse.ArgumentParser(description='The type, encoding, content and payload of one key of every type and encoding, kept through reloads, rewrites and restores.')
    parser.add_argument('--server', type=Path, default=BINARY)
    parser.add_argument('--keyspace-threads', type=int, choices=(0, 2), default=0)
    args = parser.parse_args()
    BINARY, WORKERS = args.server.resolve(), args.keyspace_threads
    if not BINARY.is_file():
        parser.error('existing binary required')
    signal.alarm(300)
    return 0 if unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(ValueTypes)).wasSuccessful() else 1


if __name__ == '__main__':
    raise SystemExit(main())
