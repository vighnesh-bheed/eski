import argparse
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/compatibility'))
import change_log_files as cf
import kill_matrix as km
import labelled_files as lf
import labelled_log as ll
import scoped_log as sl
from support import ServerError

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
CARRIED = ('labels', 'owners', 'both')
CASES = ('case_sort_over_expired_field', 'case_refill_over_lower_copy', 'case_set_over_expired', 'case_set_nx',
         'case_store_with_expired_source', 'case_vadd_over_expired_presence', 'case_declassify_onto_expired')
TURNED_ON = ("ERR CONFIG SET failed (possibly related to argument '%s') - a label scheme or owner mode cannot be turned on "
             "while change-log-dir is configured; set it in the configuration and restart")
CRASH_WRITES = 4
FORGOTTEN = 'forgotten-user-77'
SECRET = 'FORGOTTENDATA77'
HELD = 'can still hold data that OWNERS FORGET removed, up to forget sequence %d;'
DROPPED = 'The change log no longer holds records from before OWNERS FORGET, up to forget sequence %d'
PENDING = 'eski-change-pending'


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
            s = sl.plain_server(BINARY, d, (), KEYSPACE_THREADS)
            s.run.arguments += list(extra)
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


def error_of(c, *arguments):
    try:
        value = c.call(*arguments)
    except ServerError as error:
        return str(error)
    raise AssertionError('expected an error from %r, got %r' % (arguments[:6], value))


def rows(frames):
    return [row for _, _, payload in frames for row in sl.records(payload)]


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


class ScopedServer(Base):
    def primary(self, mode, extra=(), delay=0):
        folder = self.folder('log')
        s = self.server('a', folder, ('--owners-forget-aof-delay', str(delay)) + tuple(extra), mode)
        c = s.up()
        c.call(*sl.top(mode), 'DEBUG', 'SET-ACTIVE-EXPIRE', 0)
        return folder, s, c

    def tenant(self, mode, s, c):
        c.call(*sl.top(mode), 'ACL', 'SETUSER', 'tenant', *(word for word in sl.OWNER_OPERATOR if word != 'owner-operator'))
        return s.client('tenant')

    def world(self, mode, s, c):
        pair = sl.Pair(c)
        if sl.MODES[mode]['owners']:
            pair.keeper = sl.Pair(s.client('keeper'))
        return ll.World(mode, pair)

    def settings(self, folder, epoch, position):
        lines = self.answers(0, '', folder, 'scope', epoch, position).decode().splitlines()
        flags = dict(word.split('=') for word in lines[0].split())
        return flags, {name: value.strip('"') for name, value in (line.split(' ', 1) for line in lines[1:])}

    def same_state(self, mode, c, f, what):
        diff = sl.differences(sl.state(c, mode), sl.state(f, mode))
        self.assertEqual(diff, [], '%s differ at %r' % (what, diff[:8]))
        for one in (c, f):
            self.assertIsInstance(one.call(*sl.top(mode), 'DEBUG', 'CHARGE-CHECK'), int)
        if sl.MODES[mode]['owners']:
            sequences = [lf.info(one, *sl.top(mode))['owners_forget_sequence'] for one in (c, f)]
            self.assertEqual(sequences[0], sequences[1], what)

    def rewrite(self, mode, c):
        before = sl.rewrites(c, mode)
        c.call(*sl.top(mode), 'BGREWRITEAOF')
        sl.wait_rewritten(c, mode, before)


class Replay(ScopedServer):
    def check_mode(self, mode):
        folder, s, c = self.primary(mode)
        flags = cf.FLAGS[mode]
        marker = cf.marker(flags)
        world = self.world(mode, s, c)
        world.build()
        world.reap()
        first_file = sl.last_incr(s.run.directory).read_bytes()
        log = cf.Log(folder)
        self.assertEqual(log.flags, flags)
        self.assertEqual(marker + log.payload(), first_file)
        epoch = log.epoch.hex()
        head, settings = self.settings(folder, epoch, 1)
        self.assertEqual((head['version'], head['labelled'], head['owners']), ('2', str(flags & 1), str(flags >> 1)))
        wanted = dict(zip((name.removeprefix('--') for name in sl.MODES[mode]['args'][::2]), sl.MODES[mode]['args'][1::2]))
        wanted.setdefault('label-levels', 'UNCLASSIFIED')
        self.assertEqual(settings, wanted)
        stream, following = self.export(folder, epoch, 1)
        self.assertEqual((stream, following), (first_file, log.next))
        follower, f = self.follow('b', stream, mode=mode)
        self.same_state(mode, c, f, 'the primary and the replayed server')
        self.assertNotIn('owners_forget_in_change_log', lf.info(f, *sl.top(mode)))
        self.rewrite(mode, c)
        world.later()
        second_file = sl.last_incr(s.run.directory).read_bytes()
        self.assertTrue(second_file.startswith(marker))
        more, after = self.export(folder, epoch, following, command='continue')
        self.assertEqual(marker + more, second_file)
        if not flags & cf.OWNERS:
            self.assertEqual(self.export(folder, epoch, 1), (first_file + more, after))
        world.call(*world.p(world.s('high')), 'SET', 'after', 'the rewrite')
        last, _ = self.export(folder, epoch, after, command='continue')
        self.assertTrue(last.startswith(b'*2\r\n$6\r\nSELECT\r\n$1\r\n0\r\n'), last[:40])
        follower.stop()
        with sl.last_incr(follower.run.directory).open('ab') as out:
            out.write(more + last)
        self.same_state(mode, c, follower.up(), 'the primary and the extended replay')

    def check_case(self, mode, case):
        folder, s, c = self.primary(mode)
        world = self.world(mode, s, c)
        getattr(world, case)()
        world.reap()
        stream, _ = self.export(folder, cf.Log(folder).epoch.hex(), 1)
        _, f = self.follow('b', stream, mode=mode)
        self.same_state(mode, c, f, 'the primary and the replayed server')


class QuotaEviction(ScopedServer):
    def check_mode(self, mode, scope, *quota):
        folder, s, c = self.primary(mode, ('--maxmemory-policy', 'allkeys-lru'))
        p = sl.at(mode, *scope)
        beside = sl.at(mode, *ll.SCOPES[mode]['low'])
        q = sl.top(mode) + quota
        c.call(*beside, 'SET', 'stays', 'here')
        for i in range(20):
            c.call(*p, 'SET', 'k%d' % i, 'x' * 1000)
        c.call(*q, 'LIMIT', 2 * c.call(*q)[1])
        for i in range(20, 120):
            c.call(*p, 'SET', 'k%d' % i, 'x' * 1000)
        held = c.call(*p, 'KEYS', 'k*')
        self.assertLess(len(held), 100)
        log = cf.Log(folder)
        removed = [row for scoped, row in map(sl.scoped, rows(log.frames())) if scoped is not None and row[0] in (b'DEL', b'UNLINK')]
        self.assertGreaterEqual(len(removed), 120 - len(held))
        stream, _ = self.export(folder, log.epoch.hex(), 1)
        _, f = self.follow('b', stream, mode=mode)
        self.same_state(mode, c, f, 'the primary and the replayed server')
        self.assertEqual(sorted(f.call(*p, 'KEYS', 'k*')), sorted(held))


class SchemeChange(ScopedServer):
    def digests(self, c, prefix):
        return [c.call(*prefix, 'DEBUG', name) for name in ('DIGEST', 'DIGEST-SCOPES')] + [c.call(*prefix, 'CONFIG', 'GET', 'label-*')]

    def test_a_scheme_change_ends_its_segment(self):
        folder, s, c = self.primary('labels')
        old = ['U', 'C', 'S']
        new = ['U', 'CUI', 'S', 'T']
        c.call(*sl.at('labels', 'C'), 'SET', 'before', 1)
        c.call(*sl.top('labels'), 'CONFIG', 'SET', 'label-levels', ','.join(new))
        top = sl.at('labels', 'T//A/B')
        c.call(*sl.at('labels', 'CUI'), 'SET', 'between', 2)
        c.call(*top, 'SET', 'highest', 3)
        c.call(*top, 'CONFIG', 'SET', 'label-compartments', 'A,B,D', 'label-trust-levels', 'WEB,CHECKED')
        top = sl.at('labels', 'T//A/B/D')
        c.call(*sl.at('labels', 'S//D;CHECKED'), 'SET', 'after', 4)
        log = cf.Log(folder)
        self.assertEqual(len(log.segments), 3)
        self.assertEqual([seg.scope['levels'] for seg in log.segments], [old, new, new])
        self.assertEqual([seg.scope['compartments'] for seg in log.segments], [['A', 'B'], ['A', 'B'], ['A', 'B', 'D']])
        self.assertEqual([seg.scope['trusts'] for seg in log.segments], [['WEB', 'VETTED'], ['WEB', 'VETTED'], ['WEB', 'CHECKED']])
        changes = [[row[2] for row in sl.records(seg.frames[-1][2]) if row[0] == b'CONFIG'] for seg in log.segments]
        self.assertEqual([sorted(names) for names in changes], [[b'label-levels'], [b'label-compartments', b'label-trust-levels'], []])
        epoch = log.epoch.hex()
        for position in range(1, log.next + 1):
            _, settings = self.settings(folder, epoch, position)
            scope = log.scope_at(position)
            self.assertEqual([settings[name] for name in ('label-levels', 'label-compartments', 'label-trust-levels')],
                             [','.join(scope[name]) for name in ('levels', 'compartments', 'trusts')])
        stream, _ = self.export(folder, epoch, 1)
        _, f = self.follow('b', stream, mode='labels')
        self.assertEqual(self.digests(f, top), self.digests(c, top))
        self.assertEqual(f.call(*sl.at('labels', 'S//D;CHECKED'), 'GET', 'after'), b'4')

    def test_two_changes_sent_together_each_get_their_scope(self):
        folder, s, c = self.primary('labels')
        c.call(*sl.at('labels', 'C'), 'SET', 'before', 1)
        at = cf.Log(folder).next
        lists = [['U', 'ONE', 'S'], ['U', 'TWO', 'S']]
        commands = []
        for levels in lists:
            commands.append(sl.top('labels') + ('CONFIG', 'SET', 'label-levels', ','.join(levels)))
            commands.append(sl.at('labels', levels[1]) + ('SET', 'key-' + levels[1], 'v'))
        c.send_many(commands)
        self.assertEqual([c.reply() for _ in commands], ['OK'] * 4)
        log = cf.Log(folder)
        for index, levels in enumerate(lists):
            position = next(p for p, _, payload in log.frames() if ('\r\n%s\r\n' % ','.join(levels)).encode() in payload)
            self.assertGreaterEqual(position, at)
            self.assertEqual(log.scope_at(position)['levels'], [['U', 'C', 'S'], lists[0]][index])
        self.assertEqual(log.scope_at(log.next)['levels'], lists[1])
        stream, _ = self.export(folder, log.epoch.hex(), 1)
        _, f = self.follow('b', stream, mode='labels')
        self.assertEqual(self.digests(f, sl.top('labels')), self.digests(c, sl.top('labels')))


class Refusals(ScopedServer):
    def refused(self, name, text, extra=(), mode=''):
        s = self.server(name, self.folder(name + '-log'), extra, mode)
        code, log = s.refused()
        self.assertEqual(code, 1, log[-500:])
        self.assertIn(text, log)
        self.assertEqual(list((self.root / (name + '-log')).iterdir()), [])

    def test_a_start_with_an_unsupported_combination_is_refused(self):
        key = self.root / 'key'
        key.write_text('0123456789abcdef' * 4 + '\n')
        key.chmod(0o600)
        encrypted = 'change-log-dir is incompatible with encrypted persistence'
        for i, extra in enumerate((('--encryption-key-file', str(key)), ('--encryption-key-file-previous', str(key)),
                                   ('--encryption-key-file', str(key), '--encryption-adopt-plain', 'yes'))):
            self.refused('key%d' % i, encrypted, extra)
            self.refused('scoped-key%d' % i, encrypted, extra, 'labels')
        self.refused('off', 'change-log-dir requires appendonly yes', ('--appendonly', 'no'))
        self.refused('scoped-off', 'change-log-dir requires appendonly yes', ('--appendonly', 'no'), 'labels')
        self.refused('owner-key', encrypted, ('--encryption-key-file', str(key)), 'owners')
        self.refused('owner-off', 'change-log-dir requires appendonly yes', ('--appendonly', 'no'), 'owners')

    def test_a_mode_cannot_be_turned_on_beside_the_log(self):
        folder = self.folder('log')
        s = self.server('a', folder)
        c = s.up()
        c.call('SET', 'k', 1)
        c.call('DEL', 'k')
        turned_on = [('label-levels', 'U,S'), ('label-compartments', 'A'), ('label-trust-levels', 'WEB,VETTED'), ('owners', 'yes')]
        for name, value in turned_on:
            old = c.call('CONFIG', 'GET', name)
            self.assertEqual(error_of(c, 'CONFIG', 'SET', name, value), TURNED_ON % name)
            self.assertEqual(c.call('CONFIG', 'GET', name), old)
        c.call('SET', 'k', 2)
        log = cf.Log(folder)
        self.assertIsNone(log.flags)
        self.assertEqual(rows(log.frames())[-1], [b'SET', b'k', b'2'])
        self.assertEqual(c.call('CONFIG', 'SET', 'label-levels', 'PLAIN'), 'OK')
        self.assertEqual(cf.Log(folder).frames(), log.frames())

    def test_owner_mode_cannot_be_turned_on_beside_a_labelled_log(self):
        folder, s, c = self.primary('labels')
        self.assertEqual(error_of(c, *sl.top('labels'), 'CONFIG', 'SET', 'owners', 'yes'), TURNED_ON % 'owners')
        c.call(*sl.at('labels', 'C'), 'SET', 'k', 1)
        self.assertEqual(rows(cf.Log(folder).frames())[-1], [b'LABEL', b'AS', b'C', b'SET', b'k', b'1'])

    def test_labels_cannot_be_turned_on_beside_an_owner_log(self):
        folder, s, c = self.primary('owners')
        self.assertEqual(error_of(c, *sl.top('owners'), 'CONFIG', 'SET', 'label-levels', 'U,S'), TURNED_ON % 'label-levels')
        self.assertEqual(c.call(*sl.top('owners'), 'CONFIG', 'SET', 'label-levels', 'PLAIN'), 'OK')
        c.call('LABEL', 'AS', 'PLAIN', 'OWNER', 'u1', 'SET', 'k', 1)
        log = cf.Log(folder)
        self.assertEqual([segment.scope['levels'] for segment in log.segments], [['UNCLASSIFIED'], ['PLAIN']])
        self.assertEqual(rows(log.frames())[-1], [b'LABEL', b'AS', b'PLAIN', b'OWNER', b'u1', b'SET', b'k', b'1'])

    def test_what_would_part_the_log_from_the_data_stays_refused(self):
        for mode in ('',) + CARRIED:
            with self.subTest(mode=mode):
                folder = self.folder('log-' + mode)
                s = self.server('a-' + mode, folder, (), mode)
                c = s.up()
                p = sl.top(mode) if mode else ()
                reload_text = 'ERR DEBUG reload is incompatible with change-log-dir'
                self.assertEqual(error_of(c, *p, 'DEBUG', 'RELOAD'), reload_text)
                self.assertEqual(error_of(c, *p, 'DEBUG', 'LOADAOF'), reload_text)
                self.assertIn('change-log-dir requires appendonly yes', error_of(c, *p, 'CONFIG', 'SET', 'appendonly', 'no'))
                self.assertIn('dir cannot change while change-log-dir is configured', error_of(c, *p, 'CONFIG', 'SET', 'dir', str(self.root)))

    def test_a_stream_is_refused_by_a_server_of_another_mode_or_scheme(self):
        modes = ('',) + CARRIED
        for mode in modes:
            folder = self.folder('log-' + mode)
            c = self.server('a-' + mode, folder, (), mode).up()
            c.call(*(sl.at(mode, *ll.SCOPES[mode]['high']) if mode else ()), 'SET', 'k', 1)
            stream, _ = self.export(folder, cf.Log(folder).epoch.hex(), 1)
            others = [(other, ()) for other in modes if other != mode]
            if mode and sl.MODES[mode]['labelled']:
                others.append((mode, ('--label-compartments', 'X,Y')))
            for i, (other, extra) in enumerate(others):
                with self.subTest(stream=mode, server=other, extra=extra):
                    s = self.server('b-%s-%d' % (mode, i), extra=extra, mode=other)
                    s.up()
                    s.stop()
                    sl.last_incr(s.run.directory).write_bytes(stream)
                    code, text = s.refused()
                    self.assertEqual(code, 1)
                    self.assertIn(sl.REFUSED, text)


class ScopedRestart(ScopedServer):
    def check_mode(self, mode):
        folder, s, c = self.primary(mode)
        world = self.world(mode, s, c)
        world.ordinary(world.s('low'), 'one')
        world.declassify()
        old = cf.Log(folder)
        stream, _ = self.export(folder, old.epoch.hex(), 1)
        follower, f = self.follow('b', stream, mode=mode)
        self.same_state(mode, c, f, 'the primary and the replayed server')
        follower.stop()
        s.stop()
        copy = self.root / 'copy'
        copy.mkdir()
        shutil.copytree(sl.log_dir(s.run.directory), sl.log_dir(copy))
        c = s.up()
        log = cf.Log(folder)
        self.assertNotEqual(log.epoch, old.epoch)
        self.assertEqual((log.flags, log.others, log.next, len(log.segments)), (old.flags, [], 1, 1))
        self.answers(CONTINUITY, 'Wrong_Epoch', folder, 'read', old.epoch.hex(), 1)
        self.world(mode, s, c).ordinary(ll.SCOPES[mode]['high'], 'two')
        more, _ = self.export(folder, log.epoch.hex(), 1, command='continue')
        for name in ('b', 'copy'):
            with sl.last_incr(self.root / name).open('ab') as out:
                out.write(more)
            self.same_state(mode, c, self.server(name, mode=mode).up(), 'the primary and the replay in ' + name)


class ScopedStream(ScopedServer):
    def check_order(self, mode):
        folder, s, c = self.primary(mode)
        p = sl.at(mode, *ll.SCOPES[mode]['mid'])
        writes = [p + ('SET', 'key-%d' % (i % 50), 'value-%d' % i) for i in range(500)]
        c.send_many(writes)
        self.assertEqual([c.reply() for _ in writes], ['OK'] * len(writes))
        frames = cf.Log(folder).frames()
        self.assertLessEqual(len(frames), len(writes))
        got = [row for row in rows(frames) if b'SET' in row]
        self.assertEqual(got, [[word.encode() for word in write] for write in writes])

    def check_small_segments(self, mode):
        folder, s, c = self.primary(mode, ('--change-log-segment-bytes', '65', '--change-log-retain-bytes', '1500'))
        p = sl.at(mode, *ll.SCOPES[mode]['mid'])
        for i in range(40):
            c.call(*p, 'SET', 'k%d' % i, 'v' * 40)
        log = cf.Log(folder)
        self.assertEqual([len(segment.frames) for segment in log.segments], [1] * len(log.segments))
        self.assertGreater(log.segments[0].first, 1)
        self.assertGreater(len(log.segments), 2)
        epoch = log.epoch.hex()
        self.answers(CONTINUITY, 'Stale', folder, 'export', epoch, log.segments[0].first - 1)
        for segment in log.segments:
            self.assertEqual(self.settings(folder, epoch, segment.first), self.settings(folder, epoch, log.next))
        s.stop()
        self.assertEqual(self.export(folder, epoch, log.segments[0].first, ended='Offline')[1], log.next)
        s.up()
        self.assertNotEqual(cf.Log(folder).epoch, log.epoch)


class ForgetServer(ScopedServer):
    def user(self, mode, name):
        return sl.at(mode, sl.MODES[mode]['low'], name)

    def fill(self, mode, c, name, value):
        p = self.user(mode, name)
        c.call(*p, 'SET', 'key', value)
        c.call(*p, 'RPUSH', 'list', value, 'two')
        c.call(*p, 'VADD', 'vectors', 'VALUES', 3, 1, 2, 3, value)

    def forget(self, mode, c, name=FORGOTTEN):
        return c.call(*sl.top(mode), 'OWNERS', 'FORGET', name)[-1]

    def forgets(self, mode, c):
        got = lf.info(c, *sl.top(mode))
        return int(got['owners_forget_sequence']), int(got['owners_forget_in_change_log'])

    def wait_dropped(self, mode, c, number):
        sl.wait_for(lambda: self.forgets(mode, c) == (number, number), 20, 'the change log to drop what was forgotten')

    def assert_gone(self, s, folder, *needles):
        sl.wait_history_gone(s.run.directory)
        for place in (folder, s.run.directory):
            for needle in needles or (FORGOTTEN, SECRET):
                self.assertEqual(sl.holding(place, needle), [])


class Forget(ForgetServer):
    def check_purge(self, mode):
        folder, s, c = self.primary(mode)
        self.fill(mode, c, FORGOTTEN, SECRET)
        self.fill(mode, c, 'stays-user-5', 'kept')
        self.assertEqual(self.forgets(mode, c), (0, 0))
        self.assertEqual(self.forget(mode, c), 1)
        self.fill(mode, c, FORGOTTEN, 'NEWDATA78')
        self.assertEqual(self.forgets(mode, c), (1, 0))
        self.assertNotIn('owners_forget_in_change_log', lf.info(self.tenant(mode, s, c), *self.user(mode, 'stays-user-5')))
        whole = cf.Log(folder)
        self.assertEqual([segment.scope['forget'] for segment in whole.segments], [0, 1])
        self.assertEqual(sl.scoped(rows(whole.segments[0].frames)[-1])[1], [b'OWNERS', b'FORGET', FORGOTTEN.encode()])
        self.assertTrue(sl.holding(folder, SECRET))
        self.rewrite(mode, c)
        self.wait_dropped(mode, c, 1)
        self.assertIn(DROPPED % 1, s.run.log())
        log = cf.Log(folder)
        first = whole.segments[1].first
        self.assertEqual((log.epoch, log.segments[0].first), (whole.epoch, first))
        self.answers(CONTINUITY, 'Stale', folder, 'export', log.epoch.hex(), first - 1)
        self.assertEqual(self.export(folder, log.epoch.hex(), first, command='continue')[1], log.next)
        self.assert_gone(s, folder, SECRET)
        for name, value in ((FORGOTTEN, b'NEWDATA78'), ('stays-user-5', b'kept')):
            self.assertEqual(c.call(*self.user(mode, name), 'GET', 'key'), value)
        self.assertTrue(sl.holding(folder, 'NEWDATA78'))

    def check_transaction(self, mode):
        folder, s, c = self.primary(mode)
        write = self.user(mode, 'stays-user-5') + ('SET', 'earlier', 1)
        other = sl.top(mode) + ('OWNERS', 'FORGET', 'another-user')
        for number, earlier in ((1, write), (3, other)):
            self.fill(mode, c, FORGOTTEN, SECRET)
            replies = c.pipeline([earlier, sl.top(mode) + ('MULTI',), ('OWNERS', 'FORGET', FORGOTTEN), ('WAITAOF', 1, 0, 0), ('EXEC',)])
            self.assertEqual(replies[1:4], ['OK', 'QUEUED', 'QUEUED'])
            self.assertEqual((replies[4][0][-1], replies[4][1][0]), (number, 1))
            log = cf.Log(folder)
            self.assertEqual([segment.scope['forget'] for segment in log.segments[-2:]], [number - 1, number])
            self.assertIn(FORGOTTEN.encode(), log.segments[-2].frames[-1][2])
            self.assertEqual(log.segments[-1].frames, [])
            self.rewrite(mode, c)
            self.wait_dropped(mode, c, number)
            self.assert_gone(s, folder)

    def check_timer(self, mode):
        folder, s, c = self.primary(mode, delay=1)
        self.fill(mode, c, FORGOTTEN, SECRET)
        before = sl.rewrites(c, mode)
        self.forget(mode, c)
        self.wait_dropped(mode, c, 1)
        self.assertEqual(sl.rewrites(c, mode), before + 1)
        self.assert_gone(s, folder)

    def check_shutdown(self, mode):
        folder, s, c = self.primary(mode)
        self.fill(mode, c, FORGOTTEN, SECRET)
        self.forget(mode, c)
        self.assertTrue(sl.holding(folder, SECRET))
        self.assertEqual(s.stop(), 0)
        self.assert_gone(s, folder)
        self.assertEqual([segment.scope['forget'] for segment in cf.Log(folder).segments], [1])
        self.assertNotIn('can still hold data', s.run.log())

    def check_shutdown_without_a_save(self, mode):
        folder, s, c = self.primary(mode)
        self.fill(mode, c, FORGOTTEN, SECRET)
        self.forget(mode, c)
        try:
            c.call(*sl.top(mode), 'SHUTDOWN', 'NOSAVE')
        except (ServerError, EOFError, OSError):
            pass
        self.assertEqual(km.died(s.run), 0)
        self.assertIn(HELD % 1, s.run.log())
        self.assertTrue(sl.holding(folder, SECRET))
        c = s.up()
        self.assertEqual(self.forgets(mode, c), (1, 1))
        self.assertEqual(sl.holding(folder, SECRET), [])
        self.assertEqual(sl.holding(folder, FORGOTTEN), [])

    def check_stopped_log(self, mode):
        folder, s, c = self.primary(mode)
        self.fill(mode, c, FORGOTTEN, SECRET)
        (folder / PENDING).mkdir()
        self.forget(mode, c)
        self.assertIn('Change log stopped', s.run.log())
        self.assertEqual(self.forget(mode, c, 'another-user'), 2)
        self.assertEqual([s.run.log().count(HELD % number) for number in (1, 2)], [1, 1])
        self.rewrite(mode, c)
        sl.wait_for(lambda: lf.info(c, *sl.top(mode))['owners_forget_in_aof'] == '2', 20, 'the rewrite to cover both forgets')
        self.assertEqual(self.forgets(mode, c), (2, 0))
        self.assertTrue(sl.holding(folder, SECRET))
        self.assertEqual(s.stop(), 0)
        self.assertEqual([s.run.log().count(HELD % number) for number in (1, 2)], [1, 2])
        (folder / PENDING).rmdir()
        self.assertEqual(self.forgets(mode, s.up()), (2, 2))
        self.assert_gone(s, folder)


class ForgetCrash(ForgetServer):
    def killed(self, s):
        code = km.died(s.run)
        km.reap_tracers()
        self.assertEqual(code, -signal.SIGKILL)

    def check_kill_while_a_forget_ends_its_segment(self, mode):
        folder, s, c = self.primary(mode)
        self.fill(mode, c, FORGOTTEN, SECRET)
        before = cf.Log(folder)
        km.attach(s.run.process.pid, ['-P', str(folder)], 'renameat', 1)
        with self.assertRaises((EOFError, OSError)):
            self.forget(mode, c)
        self.killed(s)
        log = cf.Log(folder)
        self.assertEqual((len(log.segments), log.next), (1, before.next + 1))
        self.assertTrue((folder / PENDING).is_file())
        self.assertTrue(sl.holding(folder, SECRET))
        c = s.up()
        self.assertEqual(self.forgets(mode, c), (1, 1))
        self.assertIsNone(c.call(*self.user(mode, FORGOTTEN), 'GET', 'key'))
        self.assertEqual(sl.holding(folder, SECRET), [])
        self.assertEqual(sl.holding(folder, FORGOTTEN), [])
        self.assertEqual((cf.Log(folder).others, (folder / PENDING).exists()), ([], False))

    def check_kill_while_segments_are_dropped(self, mode, unlink):
        folder, s, c = self.primary(mode)
        for i in range(3):
            self.fill(mode, c, 'user-%d' % i, 'SECRET-%d' % i)
            self.assertEqual(self.forget(mode, c, 'user-%d' % i), i + 1)
        c.call(*self.user(mode, 'stays-user-5'), 'SET', 'key', 'kept')
        whole = cf.Log(folder)
        self.assertEqual([segment.scope['forget'] for segment in whole.segments], [0, 1, 2, 3])
        km.attach(s.run.process.pid, ['-P', str(folder)], 'unlinkat', unlink)
        c.call(*sl.top(mode), 'BGREWRITEAOF')
        self.killed(s)
        log = cf.Log(folder)
        firsts = [segment.first for segment in whole.segments]
        self.assertEqual([segment.first for segment in log.segments], firsts[unlink - 1:])
        self.assertEqual([f for f in log.frames() if f[0] < whole.next], [f for f in whole.frames() if f[0] >= firsts[unlink - 1]])
        c = s.up()
        self.assertEqual(self.forgets(mode, c), (3, 3))
        self.assertEqual(c.call(*self.user(mode, 'stays-user-5'), 'GET', 'key'), b'kept')
        self.assertEqual(sl.holding(folder, 'SECRET-'), [])


class Crash(ScopedServer):
    def check_mode(self, mode):
        for write in range(1, 2 * CRASH_WRITES + 1):
            with self.subTest(write=write):
                self.check_kill(mode, write)

    def check_kill(self, mode, write):
        folder = self.folder('log-%d' % write)
        s = self.server('a-%d' % write, folder, (), mode)
        c = s.up()
        p = sl.at(mode, *ll.SCOPES[mode]['mid']) if mode else ()
        epoch = cf.Log(folder).epoch
        path = folder / cf.segment_name(epoch, 1)
        km.attach(s.run.process.pid, ['-P', str(path)], 'pwrite64', write)
        acknowledged = 0
        try:
            for i in range(CRASH_WRITES):
                self.assertEqual(c.call(*p, 'SET', 'k%d' % i, 'v%d' % i), 'OK')
                acknowledged += 1
        except (EOFError, OSError):
            pass
        code = km.died(s.run)
        km.reap_tracers()
        self.assertEqual(code, -signal.SIGKILL)
        self.assertEqual(acknowledged, (write - 1) // 2)
        log = cf.Log(folder)
        self.assertEqual(log.next, acknowledged + 1)
        self.assertEqual(log.segments[-1].torn, write % 2 == 0)
        ended = 'Incomplete' if log.segments[-1].torn else 'Offline'
        stream, following = self.export(folder, epoch.hex(), 1, ended=ended)
        self.assertEqual(following, log.next)
        _, f = self.follow('b-%d' % write, stream, mode=mode)
        for i in range(CRASH_WRITES):
            self.assertEqual(f.call(*p, 'GET', 'k%d' % i), b'v%d' % i if i < acknowledged else None)
        c = s.up()
        again = cf.Log(folder)
        self.assertNotEqual(again.epoch, epoch)
        self.assertEqual((again.others, again.next), ([], 1))
        for i in range(acknowledged):
            self.assertEqual(c.call(*p, 'GET', 'k%d' % i), b'v%d' % i)


def mode_test(method, *arguments):
    def test(self):
        getattr(self, method)(*arguments)
    return test


for _mode in CARRIED:
    setattr(Replay, 'test_a_replayed_%s_log_reaches_the_running_state' % _mode, mode_test('check_mode', _mode))
    for _case in CASES:
        if _case != 'case_declassify_onto_expired' or sl.MODES[_mode]['labelled']:
            setattr(Replay, 'test_%s_%s' % (_case.removeprefix('case_'), _mode), mode_test('check_case', _mode, _case))
    setattr(ScopedRestart, 'test_a_restart_starts_a_%s_epoch_that_continues_the_state' % _mode, mode_test('check_mode', _mode))
    setattr(ScopedStream, 'test_pipelined_%s_writes_keep_their_order_and_heads' % _mode, mode_test('check_order', _mode))
    setattr(ScopedStream, 'test_small_%s_segments_each_hold_a_scope_and_a_record' % _mode, mode_test('check_small_segments', _mode))
    if sl.MODES[_mode]['labelled']:
        setattr(QuotaEviction, 'test_label_quota_evictions_replay_%s' % _mode,
                mode_test('check_mode', _mode, ('C', ''), 'LABEL', 'QUOTA', 'C'))
    if sl.MODES[_mode]['owners']:
        setattr(QuotaEviction, 'test_owner_quota_evictions_replay_%s' % _mode,
                mode_test('check_mode', _mode, ll.SCOPES[_mode]['mid'], 'OWNERS', 'QUOTA', ll.SCOPES[_mode]['mid'][1]))
        setattr(Forget, 'test_a_covered_forget_leaves_the_%s_log' % _mode, mode_test('check_purge', _mode))
        setattr(Forget, 'test_a_forget_in_a_transaction_ends_its_%s_segment' % _mode, mode_test('check_transaction', _mode))
        setattr(Forget, 'test_the_forget_timer_reaches_the_%s_log' % _mode, mode_test('check_timer', _mode))
        setattr(Forget, 'test_a_clean_shutdown_empties_the_%s_log_of_a_forgotten_user' % _mode, mode_test('check_shutdown', _mode))
        setattr(Forget, 'test_a_shutdown_without_a_save_warns_about_the_%s_log' % _mode, mode_test('check_shutdown_without_a_save', _mode))
        setattr(Forget, 'test_a_stopped_%s_log_warns_at_each_forget' % _mode, mode_test('check_stopped_log', _mode))
setattr(ForgetCrash, 'test_a_kill_while_a_forget_ends_its_segment', mode_test('check_kill_while_a_forget_ends_its_segment', 'both'))
for _unlink in (1, 2, 3):
    setattr(ForgetCrash, 'test_a_kill_before_segment_%d_is_dropped' % _unlink, mode_test('check_kill_while_segments_are_dropped', 'both', _unlink))
for _mode in ('',) + CARRIED:
    setattr(Crash, 'test_a_kill_at_each_write_of_a_%s_log' % (_mode or 'plain'), mode_test('check_mode', _mode))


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
