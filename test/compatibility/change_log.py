import argparse
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/compatibility'))
import change_log_files as cf
import labelled_files as lf
import scoped_log as sl

BINARY = ROOT / 'bin/eski'
READER = None
KEYSPACE_THREADS = 0
EPOCH = bytes(range(1, 17))
OTHER = bytes(range(2, 18))
CORRUPT = 1
USAGE = 2
END = 3
OFFLINE = 4
CONTINUITY = 5
UNSUPPORTED = 6


def setUpModule():
    global READER
    if READER is None:
        build = tempfile.TemporaryDirectory(prefix='eski-change-log-')
        unittest.addModuleCleanup(build.cleanup)
        READER = cf.build_reader(build.name)


def reader(folder, *arguments):
    return subprocess.run([str(READER), str(folder), *map(str, arguments)], capture_output=True, timeout=60)


class Base(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='eski-change-log-')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.servers = []
        self.addCleanup(self.kill)

    def kill(self):
        for s in self.servers:
            s.kill()

    def folder(self, name):
        return cf.make_folder(self.root / name)

    def server(self, name, mirror=None, extra=(), mode=''):
        d = self.root / name
        d.mkdir(exist_ok=True)
        extra = tuple(extra)
        if mirror is not None:
            extra += ('--change-log-dir', str(mirror))
        if mode:
            s = sl.Server(BINARY, d, mode, extra, KEYSPACE_THREADS)
        else:
            s = sl.plain_server(BINARY, d, extra, KEYSPACE_THREADS)
        self.servers.append(s)
        return s

    def answers(self, code, text, folder, *arguments):
        got = reader(folder, *arguments)
        self.assertEqual((got.returncode, got.stderr.decode().strip()), (code, text), arguments)
        return got.stdout

    def export(self, folder, *arguments, ended='End', command='export'):
        got = reader(folder, command, *arguments)
        self.assertEqual(got.returncode, 0, got.stderr)
        words = got.stderr.decode().split()
        self.assertEqual(words[1:], [ended] if ended else [])
        return got.stdout, int(words[0].removeprefix('next='))

    def follow(self, name, stream, extra=(), mode=''):
        s = self.server(name, extra=extra, mode=mode)
        s.up()
        s.stop()
        sl.last_incr(s.run.directory).write_bytes(stream)
        return s, s.up()


def plain_writes(c, tag):
    commands = [
        ('SET', 's-' + tag, 'one'), ('INCRBY', 'n-' + tag, 5), ('RPUSH', 'l-' + tag, 1, 2, 3), ('LPOP', 'l-' + tag),
        ('SADD', 'set-' + tag, 'a', 'b'), ('HSET', 'h-' + tag, 'f', 'v', 'g', 'w'), ('ZADD', 'z-' + tag, 1, 'm', 2, 'n'),
        ('SET', 't-' + tag, 'timed', 'PXAT', sl.FAR), ('XADD', 'x-' + tag, '1-1', 'a', 1), ('SELECT', 2),
        ('SET', 'other-' + tag, 'db2'), ('VADD', 'v-' + tag, 'VALUES', 2, 1, 0, 'e'), ('SELECT', 0), ('DEL', 'set-' + tag),
        ('EVAL', "redis.call('SET', KEYS[1], 1) redis.call('INCR', KEYS[1]) return 1", 1, 'lua-' + tag),
    ]
    for command in commands:
        c.call(*command)
    c.call('MULTI')
    c.call('SET', 'tx-' + tag, 'in')
    c.call('INCR', 'txn-' + tag)
    c.call('EXEC')
    return len(commands) - 2 + 1


class PlainServer(Base):
    def test_the_log_holds_the_append_only_bytes_and_replays(self):
        folder = self.folder('log')
        s = self.server('a', folder)
        c = s.up()
        writes = plain_writes(c, 'one')
        first_file = sl.last_incr(s.run.directory).read_bytes()
        c.call('BGREWRITEAOF')
        sl.wait_rewritten(c, '', 0)
        writes += plain_writes(c, 'two')
        second_file = sl.last_incr(s.run.directory).read_bytes()
        log = cf.Log(folder)
        self.assertIsNone(log.flags)
        frames = log.frames()
        size, switch = 0, 0
        while size < len(first_file):
            size += len(frames[switch][2])
            switch += 1
        self.assertEqual(b''.join(f[2] for f in frames[:switch]), first_file)
        self.assertEqual(b''.join(f[2] for f in frames[switch:]), second_file)
        self.assertEqual((frames[0][1], frames[switch][1]), (-1, -1))
        self.assertEqual(sum(any(row[0] != sl.SEED for row in sl.records(f[2])) for f in frames), writes)
        self.assertNotIn(b'ESKI-ACCESS', log.payload())
        epoch = log.epoch.hex()
        self.assertEqual(self.answers(0, '', folder, 'first'), b'%s 1\n' % epoch.encode())
        for position, db, payload in frames:
            self.assertEqual(self.answers(0, 'db=%d next=%d' % (db, position + 1), folder, 'read', epoch, position), payload)
        self.assertEqual(self.answers(0, '', folder, 'scope', epoch, 5), b'version=1 labelled=0 owners=0 forget=0\n')
        stream, following = self.export(folder, epoch, 1)
        self.assertEqual((stream, following), (log.payload(), log.next))
        middle = next(position for position, db, _ in frames if db == 2)
        part, following = self.export(folder, epoch, middle, 2, ended='')
        self.assertEqual(part, b'*2\r\n$6\r\nSELECT\r\n$1\r\n2\r\n' + frames[middle - 1][2] + frames[middle][2])
        self.assertEqual(following, middle + 2)
        self.assertEqual(self.export(folder, epoch, log.next), (b'', log.next))
        follower, f = self.follow('b', stream)
        self.assertEqual(f.call('DEBUG', 'DIGEST'), c.call('DEBUG', 'DIGEST'))
        self.assertEqual(f.call('GET', 'txn-two'), b'1')
        plain_writes(c, 'three')
        more, following = self.export(folder, epoch, log.next, command='continue')
        self.assertEqual(following, cf.Log(folder).next)
        follower.stop()
        with sl.last_incr(follower.run.directory).open('ab') as out:
            out.write(more)
        self.assertEqual(follower.up().call('DEBUG', 'DIGEST'), c.call('DEBUG', 'DIGEST'))

    def test_a_cursor_says_why_it_cannot_continue(self):
        folder = self.folder('log')
        extra = ('--change-log-segment-bytes', '400', '--change-log-retain-bytes', '1200')
        s = self.server('a', folder, extra)
        c = s.up()
        for i in range(40):
            c.call('SET', 'k%d' % i, 'v' * 40)
        log = cf.Log(folder)
        epoch = log.epoch.hex()
        first = log.segments[0].first
        self.assertGreater(first, 1)
        self.assertGreater(len(log.segments), 1)
        for command in ('read', 'scope', 'export', 'continue'):
            self.answers(CONTINUITY, 'Stale', folder, command, epoch, first - 1)
            self.answers(CONTINUITY, 'Ahead', folder, command, epoch, log.next + 1)
            self.answers(CONTINUITY, 'Wrong_Epoch', folder, command, OTHER.hex(), first)
            self.answers(CORRUPT, 'Invalid', folder, command, epoch, 0)
            self.answers(CORRUPT, 'Invalid', folder, command, epoch[1:], first)
        self.answers(END, 'End', folder, 'read', epoch, log.next)
        self.assertEqual(self.export(folder, epoch, first), (b'*2\r\n$6\r\nSELECT\r\n$1\r\n0\r\n' + log.payload(first), log.next))
        s.stop()
        self.answers(OFFLINE, 'Offline', folder, 'read', epoch, log.next)
        self.assertEqual(self.export(folder, epoch, log.next, ended='Offline'), (b'', log.next))
        s.up()
        self.answers(CONTINUITY, 'Wrong_Epoch', folder, 'read', epoch, first)
        self.assertNotEqual(cf.Log(folder).epoch, log.epoch)


class ScopedFiles(Base):
    def sample(self, flags=3):
        folder = self.folder('log-%d' % flags)
        owners = flags & cf.OWNERS != 0
        levels = ['U', 'TOP SECRET'] if flags & cf.LABELLED else ['UNCLASSIFIED']
        before = cf.scope_record(flags, 0, levels, ['A', 'B-2'] if flags & cf.LABELLED else [], ['WEB'])
        after = cf.scope_record(flags, 4 if owners else 0, levels, ['A', 'B-2'] if flags & cf.LABELLED else [], ['CHECKED'])
        segments = [(5, [(-1, b'five'), (0, b'six')], before), (7, [(0, b'seven'), (3, b'eight')], after)]
        cf.write_log(folder, EPOCH, segments, flags)
        return folder

    def test_the_reader_reads_files_of_an_independent_writer(self):
        folder = self.sample()
        epoch = EPOCH.hex()
        self.assertEqual(self.answers(0, '', folder, 'first'), b'%s 5\n' % epoch.encode())
        for position, db, payload in cf.Log(folder).frames():
            self.assertEqual(self.answers(0, 'db=%d next=%d' % (db, position + 1), folder, 'read', epoch, position), payload)
        self.answers(OFFLINE, 'Offline', folder, 'read', epoch, 9)
        names = b'label-levels "U,TOP SECRET"\nlabel-compartments "A,B-2"\nlabel-trust-levels "%s"\nowners yes\n'
        self.assertEqual(self.answers(0, '', folder, 'scope', epoch, 6), b'version=2 labelled=1 owners=1 forget=0\n' + names % b'WEB')
        for position in (7, 8, 9):
            self.assertEqual(self.answers(0, '', folder, 'scope', epoch, position), b'version=2 labelled=1 owners=1 forget=4\n' + names % b'CHECKED')
        self.assertEqual(self.export(folder, epoch, 5, ended='Offline'), (cf.marker(3) + b'fivesixseveneight', 9))
        self.assertEqual(self.export(folder, epoch, 8, 1, ended=''), (cf.marker(3) + b'*2\r\n$6\r\nSELECT\r\n$1\r\n3\r\neight', 9))
        self.assertEqual(self.export(folder, epoch, 6, 2, ended='', command='continue'), (b'*2\r\n$6\r\nSELECT\r\n$1\r\n0\r\nsixseven', 8))

    def test_each_mode_has_its_own_marker_and_settings(self):
        for flags, words, lines in ((1, b'labelled=1 owners=0 forget=0\n', b'label-levels "U,TOP SECRET"\nlabel-compartments "A,B-2"\nlabel-trust-levels "WEB"\n'),
                                    (2, b'labelled=0 owners=1 forget=0\n', b'label-levels "UNCLASSIFIED"\nlabel-trust-levels "WEB"\nowners yes\n')):
            folder = self.sample(flags)
            self.assertEqual(self.answers(0, '', folder, 'scope', EPOCH.hex(), 5), b'version=2 ' + words + lines)
            self.assertEqual(self.export(folder, EPOCH.hex(), 5, 1, ended='')[0], cf.marker(flags) + b'five')

    def test_damaged_and_unknown_files_are_refused(self):
        folder = self.sample()
        epoch = EPOCH.hex()
        epoch_path = folder / 'eski-change-epoch'
        segment_path = folder / cf.segment_name(EPOCH, 7)
        epoch_bytes = epoch_path.read_bytes()
        segment_bytes = segment_path.read_bytes()

        def refused(path, data, code, text, *arguments):
            old = path.read_bytes()
            path.write_bytes(data)
            self.answers(code, text, folder, *arguments)
            path.write_bytes(old)

        for command in (('first',), ('read', epoch, 7), ('scope', epoch, 7), ('export', epoch, 7)):
            refused(epoch_path, b'ESKICE03' + epoch_bytes[8:], UNSUPPORTED, 'Unsupported', *command)
            refused(epoch_path, b'ESKICX02' + epoch_bytes[8:], CORRUPT, 'Corrupt', *command)
            refused(epoch_path, epoch_bytes + b'x', CORRUPT, 'Corrupt', *command)
            refused(epoch_path, epoch_bytes[:-1], CORRUPT, 'Corrupt', *command)
        plain = cf.segment_file(EPOCH, 7, [(0, b'seven')])
        other = cf.segment_file(EPOCH, 7, [(0, b'seven')], cf.scope_record(1, 0, ['U', 'S']))
        for command in (('read', epoch, 7), ('scope', epoch, 7), ('export', epoch, 7)):
            refused(segment_path, b'ESKICS03' + segment_bytes[8:], UNSUPPORTED, 'Unsupported', *command)
            refused(segment_path, plain, CORRUPT, 'Corrupt', *command)
            refused(segment_path, other, CORRUPT, 'Corrupt', *command)
            for at in (20, 33, 38, 41, 45, 60):
                damaged = bytearray(segment_bytes)
                damaged[at] ^= 1
                refused(segment_path, bytes(damaged), CORRUPT, 'Corrupt', *command)
        refused(segment_path, segment_bytes[:-1], CORRUPT, 'Incomplete', 'read', epoch, 8)
        segment_path.write_bytes(segment_bytes[:-1])
        self.assertEqual(self.export(folder, epoch, 5, ended='Incomplete'), (cf.marker(3) + b'fivesixseven', 8))
        folder.chmod(0o755)
        self.answers(CORRUPT, 'Invalid', folder, 'first')

    def test_wrong_arguments_print_the_usage(self):
        folder = self.sample()
        epoch = EPOCH.hex()
        for arguments in ((), ('first', epoch), ('read', epoch), ('scope', epoch, 5, 1), ('export', epoch), ('export', epoch, 5, 1, 1), ('other', epoch, 5)):
            got = reader(folder, *arguments)
            self.assertEqual(got.returncode, USAGE)
            self.assertTrue(got.stderr.startswith(b'usage: eski-change-log DIRECTORY first\n'))
        self.answers(CORRUPT, 'Invalid', folder, 'export', epoch, 5, 0)


def main():
    global BINARY, KEYSPACE_THREADS, READER
    parser = argparse.ArgumentParser()
    parser.add_argument('--server', default=str(BINARY))
    parser.add_argument('--reader', type=lambda name: Path(name).resolve(), help='use this build of tools/change_log instead of building one')
    parser.add_argument('--keyspace-threads', type=int, default=0)
    parser.add_argument('--ports', default='')
    args, rest = parser.parse_known_args()
    BINARY = Path(args.server).resolve()
    READER = args.reader
    KEYSPACE_THREADS = args.keyspace_threads
    if args.ports:
        sl.use_ports(args.ports)
    unittest.main(argv=[sys.argv[0]] + rest)


if __name__ == '__main__':
    main()
