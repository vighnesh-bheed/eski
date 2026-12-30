import contextlib
from pathlib import Path
import signal
import socket
import sys
import threading
import unittest
from unittest import mock

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/compatibility'))
import change_log as cl
import change_log_files as cf
import change_log_ship as cs
import change_log_standby as cb
import labelled_files as lf
import scoped_log as sl
import sealed_files as sf

NEW_BASE = 9
EPOCH = cl.EPOCH.hex()
SMALL = ('--change-log-segment-bytes', '4096')
PASSWORD = 'word-of-the-replay-login'
RIGHTS = {'': (), 'labels': ('clearance:*',), 'owners': ('owner-operator',), 'both': ('clearance:*', 'owner-operator')}
MAY = ('resetkeys', '+changelog|position', '+changelog|apply')
STARTS = 'the standby expects position %d of epoch %s'
ENDS = '%s: the copy cannot go on from position %d of epoch %s, so the standby needs a new base'
LOST = ('the standby closed the connection 3 times at position %d; its log and its limits proto-max-bulk-len and '
        'client-query-buffer-limit can tell why')
ASKS = b'*2\r\n$9\r\nCHANGELOG\r\n$8\r\nPOSITION\r\n'

setUpModule = cl.setUpModule


def has_ipv6():
    with contextlib.suppress(OSError):
        socket.create_server(('::1', 0), family=socket.AF_INET6).close()
        return True
    return False


class Replay(cs.Shipper):
    def __init__(self, copy, name, port, options=(), host='127.0.0.1'):
        self.path = copy.parent / (name + '-replay.txt')
        self.command = [str(cl.READER), str(copy), 'replay', host, str(port), '--poll-ms', '5', *map(str, (*cl.SEAL, *options))]
        self.process = None


class ReplayServer(cs.ShipServer, cb.StandbyServer):
    def setUp(self):
        super().setUp()
        self.login = self.login_as('password', PASSWORD)

    def login_as(self, name, text, mode=0o600, user='replay'):
        path = self.root / name
        path.write_text(text)
        path.chmod(mode)
        return '--user', user, '--password-file', path

    def shipped(self, mode='', options=()):
        folder, s, c = self.primary(mode, SMALL)
        epoch = cf.Log(folder).epoch
        shipper = self.shipper(s, folder, *options)
        self.wait_shipped(shipper, epoch, self.position(mode, c), 1)
        return epoch, folder, s, c, shipper

    def standby_with(self, mode, extra=()):
        user = ('--user', 'replay', 'on', '>' + PASSWORD, *MAY, *RIGHTS[mode])
        return self.server('standby', extra=cb.STANDBY + tuple(extra) + user, mode=mode)

    def rebased(self, mode, copy, extra=()):
        standby = self.standby_with(mode, extra)
        snapshot = standby.run.directory / cb.SNAPSHOT
        if snapshot.exists():
            snapshot.rename(self.root / 'set-aside')
        _, settings = cl.parsed(self.answers(0, '', copy, 'restore', snapshot, '--snapshot-only'))
        standby.run.arguments += [word for setting, value in settings.items() for word in ('--' + setting, value)]
        return standby, standby.up()

    def tool(self, copy, s, name='standby'):
        tool = Replay(copy, name, s.run.port, self.login)
        self.shippers.append(tool)
        return tool

    def replay(self, copy, s, name='standby'):
        tool = self.tool(copy, s, name)
        tool.start()
        return tool

    def wait_followed(self, mode, tool, c, f):
        end = self.position(mode, c)

        def reached():
            if tool.process.poll() is not None:
                raise AssertionError('the tool ended: ' + tool.said())
            return self.position(mode, f) == end
        sl.wait_for(reached, 40, 'the standby to reach position %d' % end)

    def last_words(self, tool, code):
        self.assertEqual(tool.ended(60), code, tool.said())
        return tool.said().splitlines()[-1]


class Follow(ReplayServer):
    def check_mode(self, mode):
        epoch, folder, s, c, shipper = self.shipped(mode)
        standby, f = self.rebased(mode, shipper.target)
        tool = self.replay(shipper.target, standby)
        labelled = bool(mode) and sl.MODES[mode]['labelled']
        self.write(mode, s, c, 'low', 'one')
        self.write(mode, s, c, 'mid', 'two')
        self.rewrite(mode, c)
        if labelled:
            c.call(*sl.top(mode), 'CONFIG', 'SET', 'label-levels', 'U,CUI,S')
        self.write(mode, s, c, 'high', 'three')
        self.wait_followed(mode, tool, c, f)
        self.assertEqual(tool.stop(), -signal.SIGTERM)
        stopped = self.position(mode, f)
        self.write(mode, s, c, 'side', 'four')
        self.wait_shipped(shipper, epoch, self.position(mode, c))
        self.assertEqual(self.position(mode, f), stopped)
        tool.start()
        self.write(mode, s, c, 'low', 'five')
        self.wait_followed(mode, tool, c, f)
        self.same_reading(self.reading(mode, c, labelled), self.reading(mode, f, labelled), 'the standby')
        self.assertEqual(self.expected(mode, f), (epoch.hex(), self.position(mode, c)))
        self.assertEqual(tool.said().splitlines(), [STARTS % (position, epoch.hex()) for position in (1, stopped)])

    def test_two_tools_feed_one_standby(self):
        epoch, folder, s, c, shipper = self.shipped()
        standby, f = self.rebased('', shipper.target)
        tools = [self.replay(shipper.target, standby, name) for name in ('first', 'second')]
        for i in range(200):
            c.call('RPUSH', 'list', i)
        for tool in tools:
            self.wait_followed('', tool, c, f)
        self.same_state('', c, f, 'the primary and the standby that two tools feed')


class Killed(ReplayServer):
    def restarted(self, standby):
        with mock.patch.object(lf, 'free_port', return_value=standby.run.port):
            return standby.up()

    def check_standby(self, mode):
        epoch, folder, s, c, shipper = self.shipped(mode)
        standby, f = self.rebased(mode, shipper.target)
        tool = self.replay(shipper.target, standby)
        saved = None
        for tag in ('one', 'two', 'three'):
            self.write(mode, s, c, 'mid', tag)
            standby.kill()
            self.write(mode, s, c, 'low', 'down-' + tag)
            f = self.restarted(standby)
            self.write(mode, s, c, 'high', 'up-' + tag)
            self.wait_followed(mode, tool, c, f)
            self.same_state(mode, c, f, 'the primary and the standby after the kill in round ' + tag)
            if saved is None:
                self.assertEqual(f.call(*cl.top(mode), 'SAVE'), 'OK')
                saved = self.position(mode, f)
        said = tool.said().splitlines()
        self.assertIn(STARTS % (saved, epoch.hex()), said)
        self.assertGreaterEqual(len([line for line in said if line.endswith('; trying again')]), 3)

    def check_tool(self, mode):
        epoch, folder, s, c, shipper = self.shipped(mode)
        standby, f = self.rebased(mode, shipper.target)
        tool = self.tool(shipper.target, standby)
        for i, call in enumerate(('sendto', 'recvfrom', 'recvfrom', 'sendto')):
            self.write(mode, s, c, 'mid', 'round-%d' % i)
            self.wait_shipped(shipper, epoch, self.position(mode, c))
            before = self.position(mode, f)
            tool.start(['strace', '-qq', '-o', '/dev/null', '-e', 'trace=' + call, '-e', 'inject=%s:signal=KILL:when=3' % call])
            self.assertEqual(tool.ended(60), -signal.SIGKILL, tool.said())
            if call == 'sendto':
                self.assertEqual(self.position(mode, f), before)
        tool.start()
        self.write(mode, s, c, 'low', 'last')
        self.wait_followed(mode, tool, c, f)
        self.same_state(mode, c, f, 'the primary and the standby after its tool was killed')


class NewBase(ReplayServer, cl.ForgetServer):
    def check_epoch(self, mode):
        epoch, folder, s, c, shipper = self.shipped(mode)
        standby, f = self.rebased(mode, shipper.target)
        tool = self.replay(shipper.target, standby)
        self.write(mode, s, c, 'mid', 'one')
        end, want = self.position(mode, c), self.reading(mode, c)
        s.kill()
        c = s.up()
        self.assertEqual(self.last_words(tool, NEW_BASE), ENDS % ('Ended', end, epoch.hex()))
        self.assertEqual(self.expected(mode, f), (epoch.hex(), end))
        self.same_reading(want, self.reading(mode, f), 'the standby at the end of the old epoch')
        self.wait_shipped(shipper, cf.Log(folder).epoch, self.position(mode, c), 1)
        self.follow_again(mode, s, c, shipper, standby)

    def follow_again(self, mode, s, c, shipper, standby):
        self.assertEqual(standby.stop(), 0)
        standby, f = self.rebased(mode, shipper.target)
        tool = self.replay(shipper.target, standby)
        self.write(mode, s, c, 'low', 'again')
        self.wait_followed(mode, tool, c, f)
        self.same_state(mode, c, f, 'the primary and the standby with a new base')

    def check_forget(self, mode):
        epoch, folder, s, c, shipper = self.shipped(mode)
        self.fill(mode, c, cl.FORGOTTEN, cl.SECRET)
        self.fill(mode, c, 'kept-user', 'stays')
        standby, f = self.rebased(mode, shipper.target, ('--owners-forget-snapshot-delay', '1'))
        tool = self.replay(shipper.target, standby)
        number = self.forget(mode, c)
        self.wait_followed(mode, tool, c, f)
        self.rewrite(mode, c)
        self.fill(mode, c, 'kept-user', 'more')
        self.wait_followed(mode, tool, c, f)
        self.wait_shipped(shipper, epoch, self.position(mode, c), self.anchored(mode, c))
        self.same_state(mode, c, f, 'the primary and the standby after a forget')
        sl.wait_for(lambda: int(lf.info(f, *sl.top(mode))['owners_forget_in_snapshot']) == number, 20, 'the standby to replace its snapshot')
        self.assertEqual(tool.stop(), -signal.SIGTERM)
        self.assertEqual(shipper.stop(), 0)
        for place in (standby.run.directory, shipper.target):
            self.assertEqual(self.holders(place, cl.FORGOTTEN, cl.SECRET), [])
        shipper.start()
        behind = self.position(mode, f)
        self.fill(mode, c, 'later-user', 'gone')
        self.forget(mode, c, 'later-user')
        self.rewrite(mode, c)
        self.wait_shipped(shipper, epoch, self.position(mode, c), self.anchored(mode, c))
        tool.start()
        self.assertEqual(self.last_words(tool, NEW_BASE), ENDS % ('Stale', behind, epoch.hex()))
        self.assertEqual(self.position(mode, f), behind)
        self.follow_again(mode, s, c, shipper, standby)

    def test_a_copy_that_dropped_the_next_record_asks_for_a_new_base(self):
        epoch, folder, s, c, shipper = self.shipped(options=('--snapshot-after-bytes', 1, '--retain-bytes', 1))
        standby, f = self.rebased('', shipper.target)
        for i in range(8):
            self.write('', s, c, 'low', 'round-%d' % i)
        self.rewrite('', c)
        self.wait_shipped(shipper, epoch, self.position('', c), self.anchored('', c))
        tool = self.replay(shipper.target, standby)
        self.assertEqual(self.last_words(tool, NEW_BASE), ENDS % ('Stale', 1, epoch.hex()))
        self.assertEqual(f.call('DBSIZE'), 0)
        self.follow_again('', s, c, shipper, standby)


class Refused(ReplayServer):
    def test_a_damaged_file_is_named_and_followed_after_its_repair(self):
        epoch, folder, s, c, shipper = self.shipped()
        standby, f = self.rebased('', shipper.target)
        for i in range(8):
            self.write('', s, c, 'low', 'round-%d' % i)
        self.wait_shipped(shipper, epoch, self.position('', c))
        self.assertEqual(shipper.stop(), 0)
        logs = [(entry.first, path) for _, entry, path in cf.Target(shipper.target).objects() if entry.kind == 'log']
        self.assertGreater(len(logs), 1)
        first, path = logs[-1]
        data = bytearray(path.read_bytes())
        data[len(data) // 2] ^= 1
        path.write_bytes(data)
        tool = self.replay(shipper.target, standby)
        self.assertEqual(self.last_words(tool, cl.CORRUPT), '%s: Corrupt' % path.name)
        self.assertEqual(self.position('', f), first)
        shipper.start()
        self.write('', s, c, 'low', 'later')
        self.wait_shipped(shipper, epoch, self.position('', c))
        tool.start()
        self.wait_followed('', tool, c, f)
        self.same_state('', c, f, 'the primary and the standby after the repair of the copy')

    def test_a_record_above_a_limit_of_the_standby_is_named(self):
        epoch, folder, s, c, shipper = self.shipped()
        standby, f = self.rebased('', shipper.target, ('--proto-max-bulk-len', '1mb'))
        tool = self.replay(shipper.target, standby)
        c.call('SET', 'small', 1)
        self.wait_followed('', tool, c, f)
        end = self.position('', c)
        c.call('SET', 'large', 'x' * (2 << 20))
        words = self.last_words(tool, 1)
        self.assertRegex(words, r'\A(position %d: .*invalid bulk length|.* 3 times at position %d; .*proto-max-bulk-len.*)\Z' % (end, end))
        self.assertEqual(self.position('', f), end)
        f.call('CONFIG', 'SET', 'proto-max-bulk-len', '512mb')
        tool.start()
        c.call('SET', 'after', 1)
        self.wait_followed('', tool, c, f)
        self.same_state('', c, f, 'the primary and the standby with a higher limit')

    def test_a_server_that_is_no_standby_is_refused(self):
        epoch, folder, s, c, shipper = self.shipped()
        self.login = ()
        other = self.server('other')
        other.up()
        words = self.last_words(self.replay(shipper.target, other, 'other'), 1)
        self.assertEqual(words, 'the standby answers: ERR CHANGELOG POSITION needs change-log-dir')
        end = self.position('', c)
        tool = self.replay(shipper.target, s, 'primary')
        sl.wait_for(lambda: STARTS % (end, epoch.hex()) in tool.said(), 20, 'the tool to ask the primary')
        c.call('SET', 'k', 1)
        self.assertEqual(self.last_words(tool, 1), 'position %d: the standby answers: %s' % (end, cb.NOT_A_STANDBY))

    def check_login(self, mode):
        epoch, folder, s, c, shipper = self.shipped(mode)
        standby, f = self.rebased(mode, shipper.target)
        self.write(mode, s, c, 'low', 'one')
        f.call(*cl.top(mode), 'CONFIG', 'SET', 'requirepass', 'word-of-the-default-login')
        f.call(*cl.top(mode), 'ACL', 'SETUSER', 'asks-only', 'on', '>' + PASSWORD, *MAY[:2], *RIGHTS[mode])
        cases = [
            ((), 'the standby answers: NOAUTH Authentication required.'),
            (self.login_as('wrong', 'wrong-' + PASSWORD), 'the standby answers: WRONGPASS invalid username-password pair or user is disabled.'),
            (self.login_as('open', PASSWORD, 0o640), '%s can be read or written by its group or by other users'),
            (self.login_as('empty', '\n'), '%s must hold a password of 1 to 4096 bytes, optionally followed by one newline'),
            (('--password-file', self.root / 'absent'), '%s cannot be opened: ENOENT'),
            (self.login_as('asks', PASSWORD, user='asks-only'), 'position 1: the standby answers: NOPERM'),
        ]
        if mode:
            f.call(*cl.top(mode), 'ACL', 'SETUSER', 'below', 'on', '>' + PASSWORD, *MAY, *RIGHTS[mode][:-1])
            text = cl.NEEDS_OPERATOR if sl.MODES[mode]['owners'] else cl.NEEDS_TOP
            cases.append((self.login_as('below', PASSWORD, user='below'), 'the standby answers: ' + text))
        right = self.login
        for i, (login, text) in enumerate(cases):
            self.login = login
            words = self.last_words(self.replay(shipper.target, standby, 'case-%d' % i), 1)
            want = text % login[-1] if '%s' in text else text
            self.assertEqual(words[:len(want)], want)
            self.assertNotIn(PASSWORD, words)
        self.assertEqual(self.position(mode, f), 1)
        self.login = right
        self.wait_followed(mode, self.replay(shipper.target, standby), c, f)
        self.same_state(mode, c, f, 'the primary and the standby with a login for the tool')


class Sealed(ReplayServer):
    def check_mode(self, mode):
        cs.seal_copies(self)
        epoch, folder, s, c, shipper = self.shipped(mode)
        _, _, path = cf.Target(shipper.target).objects()[0]
        standby = self.standby_with(mode, ('--encryption-key-file', cl.SEAL[1]))
        cf.put_file(standby.run.directory / cb.SNAPSHOT, path.read_bytes())
        f = standby.up()
        self.assertEqual(self.expected(mode, f), (epoch.hex(), 1))
        tool = self.replay(shipper.target, standby)
        for name in ('low', 'mid', 'high'):
            self.write(mode, s, c, name, 'sealed-' + name)
        self.wait_followed(mode, tool, c, f)
        self.same_state(mode, c, f, 'the primary and the standby that began with the sealed snapshot')
        self.assertEqual(f.call(*cl.top(mode), 'SAVE'), 'OK')
        saved = (standby.run.directory / cb.SNAPSHOT).read_bytes()
        self.assertTrue(sf.sealed(saved) and saved != path.read_bytes())


class Fake(threading.Thread):
    def __init__(self, scripts, host='127.0.0.1'):
        super().__init__(daemon=True)
        family = socket.AF_INET6 if ':' in host else socket.AF_INET
        self.listener = socket.create_server((host, 0), family=family)
        self.port = self.listener.getsockname()[1]
        self.scripts = scripts
        self.requests = []
        self.start()

    def run(self):
        for script in self.scripts:
            connection, _ = self.listener.accept()
            with connection:
                connection.settimeout(30)
                connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                with contextlib.suppress(OSError):
                    for reply in script:
                        self.requests.append(connection.recv(1 << 16))
                        for i in range(len(reply)):
                            connection.sendall(reply[i:i + 1])


class Protocol(cb.StandbyServer):
    def setUp(self):
        super().setUp()
        self.frames = [(1, -1, b'one'), (2, 0, b't\r\nwo'), (3, 5, b'three')]
        self.copy = self.crafted('target')

    def crafted(self, name):
        folder = self.folder(name)
        data = cf.segment_file(cl.EPOCH, 1, [frame[1:] for frame in self.frames])
        cf.write_target(folder, cl.EPOCH, None, [('snapshot', 1, 1, 0, b'a base'), ('log', 1, 3, 0, data)])
        return folder

    def at(self, position):
        return b'*4\r\n$5\r\nepoch\r\n$32\r\n%s\r\n$4\r\nnext\r\n:%d\r\n' % (EPOCH.encode(), position)

    def sends(self, first):
        out = b''
        for frame in self.frames[first - 1:]:
            words = [word if isinstance(word, bytes) else str(word).encode() for word in self.record(EPOCH, frame)]
            out += b'*%d\r\n' % len(words) + b''.join(b'$%d\r\n%s\r\n' % (len(word), word) for word in words)
        return out

    def talk(self, scripts, host='127.0.0.1', name=None):
        fake = Fake(scripts, host)
        self.addCleanup(fake.listener.close)
        tool = Replay(self.copy, 'fake-%d' % fake.port, fake.port, host=name or host)
        self.addCleanup(tool.kill)
        tool.start()
        return fake, tool

    def check_talk(self, host, name=None):
        fake, tool = self.talk([[self.at(2), b':3\r\n:4\r\n']], host, name)
        sl.wait_for(lambda: tool.said().endswith('; trying again\n'), 20, 'the tool to notice the closed connection')
        self.assertEqual(fake.requests, [ASKS, self.sends(2)])
        self.assertEqual(tool.said().splitlines(), [STARTS % (2, EPOCH), 'the standby closed the connection; trying again'])
        self.assertIsNone(tool.process.poll())

    def test_records_are_sent_as_the_log_holds_them(self):
        self.check_talk('127.0.0.1')
        self.check_talk('127.0.0.1', 'localhost')

    @unittest.skipUnless(has_ipv6(), 'this host has no IPv6')
    def test_records_are_sent_over_ipv6(self):
        self.check_talk('::1')

    def test_a_standby_that_is_not_ready_is_asked_again(self):
        waits = b'-LOADING Eski is loading the dataset in memory\r\n', b'-ERR max number of clients reached\r\n'
        late = b'-ERR this standby expects position 4\r\n'
        fake, tool = self.talk([[waits[0]], [waits[1]], [self.at(3), late], [self.at(4)]])
        sl.wait_for(lambda: tool.said().count('; trying again\n') == 3, 20, 'the tool to come back')
        self.assertEqual(fake.requests, [ASKS, ASKS, ASKS, self.sends(3), ASKS])
        self.assertEqual(tool.said().splitlines(), [
            'the standby answers: LOADING Eski is loading the dataset in memory; trying again', STARTS % (3, EPOCH),
            'the standby answers: ERR this standby expects position 4; trying again', STARTS % (4, EPOCH),
            'the standby closed the connection; trying again'])

    def test_a_record_that_always_ends_the_connection_stops_the_tool(self):
        fake, tool = self.talk([[self.at(1), b':2\r\n'], [self.at(2), b''], [self.at(1), b':2\r\n']])
        self.assertEqual(tool.ended(30), 1)
        self.assertEqual(tool.said().splitlines()[-1], LOST % 2)
        self.assertEqual(fake.requests, [ASKS, self.sends(1), ASKS, self.sends(2), ASKS, self.sends(1)])

    def test_answers_that_make_no_sense_stop_the_tool(self):
        kind, position, reply = 'a reply of another kind', 'a position this tool does not understand', 'a reply this tool does not understand'
        right = self.at(1)
        cases = [(b'?\r\n', reply), (b':1\r\n', kind), (b'-NOPERM no\r\n', 'NOPERM no'), (right.replace(b'*4', b'*3'), position),
                 (right.replace(b'epoch', b'epoxy'), position), (right.replace(EPOCH[:2].encode(), b'xy', 1), position),
                 (right.replace(b'$32', b'$31'), reply)]
        for answer, text in cases:
            _, tool = self.talk([[answer]])
            self.assertEqual((tool.ended(30), tool.said()), (1, 'the standby answers: %s\n' % text), answer)
        for answer, text in ((b':1\r\n', '1'), (b':3\r\n', '3'), (b'+OK\r\n', kind), (b'-ERR no\r\n', 'ERR no'), (b'$-1\r\n', reply)):
            _, tool = self.talk([[right, answer]])
            self.assertEqual((tool.ended(30), tool.said().splitlines()[-1]), (1, 'position 1: the standby answers: ' + text), answer)

    def test_positions_the_copy_cannot_serve(self):
        fake, tool = self.talk([[self.at(4)]])
        sl.wait_for(lambda: '; trying again\n' in tool.said(), 20, 'the tool to wait for more records')
        self.assertEqual(fake.requests, [ASKS])
        _, tool = self.talk([[self.at(1).replace(EPOCH.encode(), cl.OTHER.hex().encode())]])
        self.assertEqual((tool.ended(30), tool.said().splitlines()[-1]), (NEW_BASE, ENDS % ('Wrong_Epoch', 1, cl.OTHER.hex())))
        (self.copy / cf.SHIP_MANIFEST).unlink()
        _, tool = self.talk([[self.at(1)]])
        self.assertEqual((tool.ended(30), tool.said().splitlines()[-1]), (1, '%s: Missing' % self.copy))

    def test_a_sealed_copy_needs_its_key(self):
        cs.seal_copies(self)
        self.copy = self.crafted('sealed')
        fake, tool = self.talk([[self.at(1), b':2\r\n:3\r\n:4\r\n']])
        sl.wait_for(lambda: '; trying again\n' in tool.said(), 20, 'the tool to send every record')
        self.assertEqual(fake.requests, [ASKS, self.sends(1)])
        with mock.patch.object(cl, 'SEAL', ()):
            _, tool = self.talk([[self.at(1)]])
        words = '%s is sealed; name its key file with --seal-key-file' % self.copy
        self.assertEqual((tool.ended(30), tool.said().splitlines()[-1]), (1, words))

    def test_wrong_arguments_print_the_usage(self):
        there = '127.0.0.1', '6379'
        for words in ((), there[:1], (there[0], '0'), (there[0], '65536'), (there[0], '7x'), (*there, '--poll-ms'), (*there, '--poll-ms', '0'),
                      (*there, '--user', 'replay'), (*there, '--other', '1')):
            got = cl.reader(self.copy, 'replay', *words)
            self.assertEqual((got.returncode, got.stdout, got.stderr[:7]), (cl.USAGE, b'', b'usage: '), words)


for _mode in ('',) + cl.CARRIED:
    _name = _mode or 'plain'
    setattr(Follow, 'test_a_%s_standby_follows_through_the_copy' % _name, cl.mode_test('check_mode', _mode))
    if _mode and sl.MODES[_mode]['owners']:
        setattr(NewBase, 'test_a_%s_standby_follows_a_forget_or_needs_a_new_base' % _name, cl.mode_test('check_forget', _mode))
for _mode in ('', 'both'):
    _name = _mode or 'plain'
    setattr(Sealed, 'test_a_%s_standby_starts_from_the_sealed_snapshot' % _name, cl.mode_test('check_mode', _mode))
    setattr(Killed, 'test_a_killed_%s_standby_catches_up' % _name, cl.mode_test('check_standby', _mode))
    setattr(Killed, 'test_a_killed_tool_of_a_%s_standby_goes_on' % _name, cl.mode_test('check_tool', _mode))
    setattr(NewBase, 'test_a_new_%s_epoch_asks_for_a_new_base' % _name, cl.mode_test('check_epoch', _mode))
    setattr(Refused, 'test_the_tool_needs_a_login_of_its_own_on_a_%s_standby' % _name, cl.mode_test('check_login', _mode))


if __name__ == '__main__':
    cs.main()
