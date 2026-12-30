from pathlib import Path
import shutil
import sys
from types import SimpleNamespace

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/compatibility'))
import change_log as cl
import change_log_files as cf
import kill_matrix as km
import labelled_files as lf
import labelled_log as ll
import labelled_twins as lt
import scoped_log as sl

STANDBY = ('--appendonly', 'no', '--change-log-standby', 'yes')
SNAPSHOT = 'dump.rdb'
WINDOW = 64
DOCUMENTS = 120
READONLY = "READONLY You can't write against a read only standby."
ABORTED = 'EXECABORT Transaction discarded because of previous errors.'
SETTING = ("ERR CONFIG SET failed (possibly related to argument '%s') - "
           'a standby takes its data and label scheme from the change log it applies')
NEEDS_ANCHOR = 'Refusing to start: change-log-standby needs a snapshot anchored to a change-log position'
NOT_A_STANDBY = 'ERR CHANGELOG APPLY needs a server started with change-log-standby yes'
OTHER_EPOCH = 'ERR this standby follows another change-log epoch'
EXPECTS = 'ERR this standby expects position %d'
CHECKSUM = 'ERR the record does not match its checksum'
DB_RANGE = 'ERR DB index is out of range'
NOT_A_NUMBER = 'ERR value is not an integer or out of range'
OLD_FILES = 'OWNERS FORGET ran while the append-only file is off, and appendonlydir still holds files'
NEVER_HELD = 'a record names a command the log never holds'
STOPS = 'The change-log record at position %d cannot be applied, so this standby stops'

setUpModule = cl.setUpModule


class StandbyServer(cl.AnchorServer):
    def standby(self, name, base, mode='', extra=()):
        s = self.server(name, extra=STANDBY + tuple(extra), mode=mode)
        shutil.copyfile(base, s.run.directory / SNAPSHOT)
        return s

    def pair(self, mode='', extra=()):
        folder, s, c = self.primary(mode)
        base, _ = self.kept(mode, s, c, 'base')
        standby = self.standby('standby', base, mode, extra)
        return folder, s, c, standby, standby.up()

    def expected(self, mode, f):
        _, epoch, _, position = f.call(*cl.top(mode), 'CHANGELOG', 'POSITION')
        got = lf.info(f, *cl.top(mode))
        fields = [got['change_log_standby_epoch'], got['change_log_standby_next_position'], got['loading']]
        self.assertEqual(fields, [epoch.decode(), str(position), '0'])
        self.assertNotIn('change_log_status', got)
        return epoch.decode(), position

    def record(self, epoch, frame):
        position, db, payload = frame
        return 'CHANGELOG', 'APPLY', epoch, position, db, cf.crc32c(payload), payload

    def feed(self, mode, f, folder):
        epoch, position = self.expected(mode, f)
        log = cf.Log(folder)
        self.assertEqual(epoch, log.epoch.hex())
        frames = [frame for frame in log.frames() if frame[0] >= position]
        for i in range(0, len(frames), WINDOW):
            window = frames[i:i + WINDOW]
            replies = f.pipeline([cl.top(mode) + self.record(epoch, frame) for frame in window])
            self.assertEqual(replies, [frame[0] + 1 for frame in window])
        self.assertEqual(self.expected(mode, f), (epoch, log.next))
        return log

    def saved(self, standby):
        return cf.parse_anchor(lf.aux_fields((standby.run.directory / SNAPSHOT).read_bytes())[cl.ANCHOR])[2]


class Follow(StandbyServer):
    def check_mode(self, mode):
        folder, s, c, standby, f = self.pair(mode)
        world = self.world(mode, s, c) if mode else None
        if mode:
            world.build()
            world.reap()
        else:
            cl.plain_writes(c, 'one')
        log = self.feed(mode, f, folder)
        self.same_state(mode, c, f, 'the primary and the standby')
        self.assertEqual(f.call(*cl.top(mode), 'SAVE'), 'OK')
        saved = self.expected(mode, f)
        self.check_anchor(log, standby.run.directory / SNAPSHOT, saved[1], log.scope_at(saved[1]), cl.mode_settings(mode))
        self.rewrite(mode, c)
        if mode:
            world.later()
        else:
            cl.plain_writes(c, 'two')
        self.feed(mode, f, folder)
        self.same_state(mode, c, f, 'the primary and the standby after a rewrite of the primary')
        standby.kill()
        f = standby.up()
        self.assertEqual(self.expected(mode, f), saved)
        self.feed(mode, f, folder)
        self.same_state(mode, c, f, 'the primary and the restarted standby')

    def check_rename(self, mode):
        folder, s, c, standby, f = self.pair(mode)
        owner = ll.SCOPES[mode]['mid'][1]
        renamed = ('label-levels', 'U,CUI,S')
        c.call(*sl.at(mode, 'C', owner), 'RPUSH', 'list', 1)
        c.call(*sl.top(mode), 'CONFIG', 'SET', *renamed)
        c.call(*sl.at(mode, 'CUI', owner), 'RPUSH', 'list', 2)
        log = self.feed(mode, f, folder)
        want = self.digests(c, sl.top(mode))
        self.assertEqual(self.digests(f, sl.top(mode)), want)
        change = next(position for position, _, payload in log.frames() if b'label-levels' in payload)
        sl.wait_for(lambda: self.saved(standby) > change, 20, 'the standby to save a snapshot with the new names')
        standby.kill()
        standby.run.arguments += ['--' + renamed[0], renamed[1]]
        f = standby.up()
        self.feed(mode, f, folder)
        self.assertEqual(self.digests(f, sl.top(mode)), want)
        self.assertEqual(f.call(*sl.at(mode, 'CUI', owner), 'LRANGE', 'list', 0, -1), [b'1', b'2'])

    def test_save_points_and_a_shutdown_keep_the_position(self):
        folder, s, c, standby, f = self.pair(extra=('--save', '1 1'))
        c.call('SET', 'k', 1)
        end = self.feed('', f, folder).next
        sl.wait_for(lambda: self.saved(standby) == end, 20, 'a save point of the standby')
        c.call('SET', 'k', 2)
        end = self.feed('', f, folder).next
        self.assertEqual(standby.stop(), 0)
        self.assertEqual(self.saved(standby), end)
        f = standby.up()
        self.assertEqual(self.expected('', f)[1], end)
        self.assertEqual(f.call('GET', 'k'), b'2')

    def test_an_encrypted_snapshot_keeps_the_position(self):
        key = self.root / 'key'
        key.write_text('5a' * 32)
        key.chmod(0o600)
        folder, s, c, standby, f = self.pair(extra=('--encryption-key-file', str(key), '--encryption-adopt-plain', 'yes'))
        c.call('SET', 'k', 1)
        self.feed('', f, folder)
        self.assertEqual(f.call('SAVE'), 'OK')
        saved = self.expected('', f)
        standby.kill()
        self.assertEqual((standby.run.directory / SNAPSHOT).read_bytes()[:8], b'ESKIENC1')
        del standby.run.arguments[-2:]
        f = standby.up()
        self.assertEqual(self.expected('', f), saved)
        self.assertEqual(f.call('GET', 'k'), b'1')


class ReadOnly(StandbyServer):
    def write_commands(self, f, mode):
        left_out = {'ft.config', 'migrate' if mode else 'owners'}
        out = []
        for entry in f.call(*cl.top(mode), 'COMMAND'):
            for name, arity, flags in [entry[:3]] + [sub[:3] for sub in entry[9]]:
                words = name.decode().split('|')
                if 'write' in flags and words[0].lower() not in left_out:
                    out.append(words + ['1'] * (abs(arity) - len(words)))
        self.assertGreater(len(out), 120)
        return out

    def check_writes(self, mode):
        folder, s, c, standby, f = self.pair(mode)
        p, t = cl.at(mode, 'low'), cl.top(mode)
        c.call(*p, 'SET', 'k', 1)
        c.call(*t, 'FUNCTION', 'LOAD', ll.LIBRARY)
        self.feed(mode, f, folder)
        before = f.call(*t, 'DEBUG', 'DIGEST')
        answers = {' '.join(words): cl.error_of(f, *t, *words) for words in self.write_commands(f, mode)}
        self.assertEqual({name: text for name, text in answers.items() if text != READONLY}, {})
        for words in (('EVAL', "return redis.call('SET', KEYS[1], 2)", 1, 'k'), ('EVAL', '#!lua\nreturn 1', 0),
                      ('FCALL', 'touch', 1, 'k', 2), ('DEBUG', 'POPULATE', 5), ('DEBUG', 'RELOAD'), ('DEBUG', 'LOADAOF')):
            self.assertIn(READONLY, cl.error_of(f, *t, *words))
        for words in ((('LABEL', 'QUOTA', 'C', 'LIMIT', 9), ('LABEL', 'QUOTA', 'C', 'TRUST', 'WEB', 'LIMIT', 9),
                       ('LABEL', 'QUOTA', 'C', 'LIMIT', 9, 'TRUST', 'WEB'), ('OWNERS', 'QUOTA', 'u1', 'LIMIT', 9)) if mode else ()):
            self.assertEqual(cl.error_of(f, *t, *words), READONLY, words)
            self.assertEqual(f.call(*t, *words[:3]), c.call(*t, *words[:3]))
        read = "#!lua flags=no-writes\nreturn redis.call('GET', KEYS[1])"
        self.assertEqual(f.call(*t, 'EVAL', read, 1, 'k'), b'1')
        self.assertEqual(f.call(*t, 'MULTI'), 'OK')
        self.assertEqual(cl.error_of(f, 'SET', 'k', 2), READONLY)
        self.assertEqual(f.call('GET', 'k'), 'QUEUED')
        self.assertEqual(cl.error_of(f, 'EXEC'), ABORTED)
        self.assertEqual(f.call(*t, 'MULTI'), 'OK')
        self.assertEqual(f.call('GET', 'k'), 'QUEUED')
        self.assertEqual(f.call('EXEC'), [b'1'])
        for name, value in (('label-levels', 'U,S'), ('label-compartments', 'A'), ('label-trust-levels', 'WEB,VETTED'),
                            ('owners', 'yes'), ('appendonly', 'yes')):
            self.assertEqual(cl.error_of(f, *t, 'CONFIG', 'SET', name, value), SETTING % name)
        self.assertIn('immutable', cl.error_of(f, *t, 'CONFIG', 'SET', 'change-log-standby', 'no'))
        self.assertEqual(f.call(*t, 'DEBUG', 'DIGEST'), before)
        self.assertEqual(f.call(*t, 'CONFIG', 'SET', 'maxmemory', 1, 'maxmemory-policy', 'allkeys-random'), 'OK')
        c.call(*p, 'SET', 'k', 3)
        self.feed(mode, f, folder)
        self.same_state(mode, c, f, 'the primary and a standby above its memory limit')
        self.assertEqual(lf.info(f, *t, section='stats')['evicted_keys'], '0')

    def check_expired(self, mode):
        folder, s, c, standby, f = self.pair(mode)
        p, t = cl.at(mode, 'mid'), cl.top(mode)
        deadline = ll.server_ms(c, mode) + 1500
        c.call(*p, 'SET', 'stays', 1)
        c.call(*p, 'SET', 'gone', 1, 'PXAT', deadline)
        c.call(*p, 'HSET', 'h', 'f', 1, 'g', 2)
        self.assertEqual(c.call(*p, 'HPEXPIREAT', 'h', deadline, 'FIELDS', 1, 'f'), [1])
        self.feed(mode, f, folder)
        sl.wait_for(lambda: ll.server_ms(f, mode) > deadline + 500, 20, 'the deadlines to pass')
        held = f.call(*t, 'DEBUG', 'DIGEST')
        for words, want in ((('GET', 'gone'), None), (('EXISTS', 'gone'), 0), (('PTTL', 'gone'), -2),
                            (('HGET', 'h', 'f'), None), (('HGETALL', 'h'), [b'g', b'2'])):
            self.assertEqual(f.call(*p, *words), want, words)
        self.assertEqual(sl.full_scan(f, p), [b'h', b'stays'])
        self.assertEqual(sorted(f.call(*p, 'KEYS', '*')), [b'h', b'stays'])
        self.assertNotIn(b'gone', [f.call(*p, 'RANDOMKEY') for _ in range(50)])
        self.assertEqual((f.call(*p, 'DBSIZE'), f.call(*p, 'HLEN', 'h'), f.call(*t, 'DEBUG', 'DIGEST')), (3, 2, held))
        self.assertEqual(c.call(*p, 'EXISTS', 'gone'), 0)
        c.call(*t, 'DEBUG', 'SET-ACTIVE-EXPIRE', 1)
        sl.wait_for(lambda: c.call(*p, 'HLEN', 'h') == 1, 20, 'the primary to remove the field')
        self.feed(mode, f, folder)
        self.same_state(mode, c, f, 'the primary and the standby after the deletions')
        self.assertEqual(lf.info(f, *t, section='stats')['expired_keys'], '0')


class Records(StandbyServer):
    def test_a_record_is_checked_before_it_is_applied(self):
        folder, s, c, standby, f = self.pair()
        c.call('SET', 'k', 1)
        c.call('SET', 'k', 2)
        log = cf.Log(folder)
        epoch = log.epoch.hex()
        first, second = log.frames()
        position, payload = first[0], first[2]
        good = self.record(epoch, first)
        for place, value, text in ((2, cl.OTHER.hex(), OTHER_EPOCH), (2, 'x', OTHER_EPOCH), (3, position + 1, EXPECTS % position),
                                   (3, 0, EXPECTS % position), (3, 'x', NOT_A_NUMBER), (4, -2, DB_RANGE), (4, 16, DB_RANGE),
                                   (5, good[5] ^ 1, CHECKSUM), (6, payload + b' ', CHECKSUM), (6, b'', 'ERR syntax error')):
            words = list(good)
            words[place] = value
            self.assertEqual(cl.error_of(f, *words), text)
        self.assertIn("wrong number of arguments for 'changelog|apply'", cl.error_of(f, *good[:-1]))
        f.call('MULTI')
        self.assertEqual(cl.error_of(f, *good), cl.IN_MULTI)
        f.call('DISCARD')
        script = "return redis.call('CHANGELOG', 'APPLY', unpack(ARGV))"
        self.assertIn('not allowed from script', cl.error_of(f, 'EVAL', script, 0, *good[2:]))
        for rules in (('+@all', '-@dangerous'), ('+@write', '+@read')):
            f.call('ACL', 'SETUSER', 'other', 'reset', 'on', 'nopass', '~*', '&*', *rules)
            self.assertTrue(cl.error_of(standby.client('other'), *good).startswith('NOPERM'))
        self.assertEqual(self.expected('', f), (epoch, position))
        self.assertEqual(f.call('EXISTS', 'k'), 0)
        self.assertEqual(f.call(*good), position + 1)
        self.assertEqual(cl.error_of(f, *good), EXPECTS % (position + 1))
        self.assertEqual(f.call('GET', 'k'), b'1')
        self.assertEqual(f.call(*self.record(epoch, second)), position + 2)
        self.assertEqual(f.call('GET', 'k'), b'2')
        self.assertEqual(cl.error_of(c, *good), NOT_A_STANDBY)

    def check_failure(self, mode):
        folder, s, c, standby, f = self.pair(mode)
        c.call(*cl.at(mode, 'low'), 'SET', 'text', 'abc')
        self.feed(mode, f, folder)
        self.assertEqual(f.call(*cl.top(mode), 'SAVE'), 'OK')
        epoch, position = self.expected(mode, f)
        p = cl.at(mode, 'low')
        half = p + ('SET', 'half', 1)
        broken = [[half, p + ('INCR', 'text')], [('MULTI',), half], [half, p + ('NO-SUCH-COMMAND',)]]
        if mode:
            broken += [[half, ('SET', 'unscoped', 1)], [half, sl.at(mode, 'NOWHERE', 'u1') + ('SET', 'k', 1)]]
        for i, rows in enumerate(broken):
            f.send(*cl.top(mode), *self.record(epoch, (position, 0, sl.encode_records(rows))))
            self.assertEqual(km.died(standby.run), 1, rows)
            self.assertEqual(standby.run.log().count(STOPS % position), i + 1)
            f = standby.up()
            self.assertEqual(self.expected(mode, f), (epoch, position))
            self.assertEqual(f.call(*p, 'EXISTS', 'half', 'text'), 1)
        whole = self.record(epoch, (position, 0, sl.encode_records([('MULTI',), half, ('EXEC',)])))
        self.assertEqual(f.call(*cl.top(mode), *whole), position + 1)
        self.assertEqual(f.call(*p, 'GET', 'half'), b'1')

    def test_a_plain_standby_applies_nothing_but_records_of_a_log(self):
        folder, s, c, standby, f = self.pair()
        c.call('SET', 'k', 1)
        self.feed('', f, folder)
        self.assertEqual(f.call('SAVE'), 'OK')
        epoch, position = self.expected('', f)
        half = ('SET', 'half', 1)
        nested = self.record(epoch, (position, 0, sl.encode_records([half])))
        for i, words in enumerate((('ACL', 'SETUSER', 'replay', 'on', 'nopass', '~*', '+@all'), nested, ('SHUTDOWN', 'NOSAVE'),
                                   ('CONFIG', 'SET', 'maxclients', 77), ('DEBUG', 'RELOAD'), ('EVAL', 'return 1', 0),
                                   ('FUNCTION', 'KILL'), ('GET', 'k'), ('CLIENT', 'KILL', 'TYPE', 'normal'))):
            f.send(*self.record(epoch, (position, 0, sl.encode_records([half, words]))))
            self.assertEqual(km.died(standby.run), 1, words)
            self.assertEqual(standby.run.log().count(STOPS % position), i + 1, words)
            self.assertEqual(standby.run.log().count(NEVER_HELD), i + 1, words)
            f = standby.up()
        whole = [half, ('FUNCTION', 'LOAD', ll.LIBRARY), ('SWAPDB', 0, 1), ('PFADD', 'p', 'a'), ('PFCOUNT', 'p'),
                 ('FT.CREATE', 'i', 'SCHEMA', 'f', 'TEXT'), ('MULTI',), half, ('EXEC',)]
        self.assertEqual(f.call(*self.record(epoch, (position, 0, sl.encode_records(whole)))), position + 1)
        self.assertEqual((f.call('GET', 'half'), f.call('PFCOUNT', 'p')), (b'1', 1))

    def test_a_write_pause_holds_a_record(self):
        folder, s, c, standby, f = self.pair()
        c.call('SET', 'k', 1)
        log = cf.Log(folder)
        [frame] = log.frames()
        other = standby.client()
        self.assertEqual(f.call('CLIENT', 'PAUSE', 60000, 'WRITE'), 'OK')
        other.send(*self.record(log.epoch.hex(), frame))
        self.assertFalse(other.available(0.3))
        self.assertEqual(self.expected('', f)[1], frame[0])
        self.assertEqual(f.call('CLIENT', 'UNPAUSE'), 'OK')
        self.assertEqual(other.reply(), frame[0] + 1)


class Start(StandbyServer):
    def refused(self, standby, text):
        code, log = standby.refused()
        self.assertEqual(code, 1, log[-500:])
        self.assertIn(text, log)

    def snapshot(self, name, *anchors):
        fields = b''.join(b'\xfa' + lf.string(cl.ANCHOR) + lf.string(anchor) for anchor in anchors)
        path = self.root / (name + '.rdb')
        path.write_bytes(lf.seal(lf.aux_head() + fields + lf.select(0) + lf.string_key('k', 'v')))
        return path

    def test_other_ways_to_write_are_refused_beside_a_standby(self):
        base = self.snapshot('base', cf.anchor_record(cl.EPOCH, 7))
        for name, value, text in (('appendonly', 'yes', 'requires appendonly no'),
                                  ('change-log-dir', str(self.folder('log')), 'is incompatible with change-log-dir'),
                                  ('memcached-port', str(sl.pick_port()), 'is incompatible with memcached-port')):
            self.refused(self.standby(name, base, '', ('--' + name, value)), 'change-log-standby ' + text)

    def test_a_start_needs_one_whole_anchor_of_its_mode(self):
        good = cf.anchor_record(cl.EPOCH, 7)
        other = cf.anchor_record(cl.OTHER, 7)
        damaged = good[:20] + bytes([good[20] ^ 1]) + good[21:]
        scoped = cf.anchor_record(cl.EPOCH, 7, cf.scope_record(cf.LABELLED, 0, ['UNCLASSIFIED']))
        for i, anchors in enumerate(((), (good, other), (damaged,), (scoped,))):
            self.refused(self.standby('s%d' % i, self.snapshot('base-%d' % i, *anchors)), NEEDS_ANCHOR)
        self.refused(self.server('empty', extra=STANDBY), NEEDS_ANCHOR)
        f = self.standby('good', self.snapshot('base', good)).up()
        self.assertEqual(self.expected('', f), (cl.EPOCH.hex(), 7))
        self.assertEqual(f.call('GET', 'k'), b'v')
        self.assertEqual(f.call(*self.record(cl.EPOCH.hex(), (7, 3, sl.encode_records([('SET', 'k', 'three')])))), 8)
        f.call('SELECT', 3)
        self.assertEqual(f.call('GET', 'k'), b'three')


class Hooks(StandbyServer):
    def session(self, standby, mode, name):
        c = standby.client()
        c.call('HELLO', 3)
        if not mode:
            return c, ()
        label, owner = ll.SCOPES[mode][name]
        if sl.MODES[mode]['labelled']:
            c.call('LABEL', 'SESSION', label)
        if not sl.MODES[mode]['owners']:
            return c, ()
        return c, ('LABEL', 'AS', 'OWNER', owner) if owner else ('LABEL', 'AS', 'SHARED')

    def pushed(self, c, kind):
        while c.available(0.3):
            c.pushes.append(c.read())
        return [push[1:] for push in c.pushes if push[0] == kind]

    def check_mode(self, mode):
        folder, s, c, standby, f = self.pair(mode)
        p, hidden, t = cl.at(mode, 'mid'), cl.at(mode, 'high'), cl.top(mode)
        deadline = ll.server_ms(c, mode) + 500
        c.call(*p, 'SET', 'k', 1)
        c.call(*p, 'SET', 'w', 1)
        c.call(*p, 'SET', 'gone', 1, 'PXAT', deadline)
        self.feed(mode, f, folder)
        sl.wait_for(lambda: min(ll.server_ms(one, mode) for one in (c, f)) > deadline, 20, 'the deadline to pass')
        f.call(*t, 'CONFIG', 'SET', 'notify-keyspace-events', 'KEA')
        listener, own = self.session(standby, mode, 'mid')
        listener.send(*own, 'PSUBSCRIBE', '__keyevent@0__:*')
        self.assertEqual(listener.read()[0], b'psubscribe')
        tracker, own = self.session(standby, mode, 'mid')
        self.assertEqual(tracker.call(*own, 'CLIENT', 'TRACKING', 'ON'), 'OK')
        self.assertEqual([tracker.call(*own, 'GET', key) for key in ('k', 'gone', 'secret')], [b'1', None, None])
        watchers = {key: standby.client() for key in ('w', 'secret')}
        for key, watcher in watchers.items():
            self.assertEqual(watcher.call(*p, 'WATCH', key), 'OK')
        waiter = standby.client()
        waiter.send(*p, 'XREAD', 'BLOCK', 0, 'STREAMS', 'x', '$')
        sl.wait_for(lambda: lf.info(f, *t, section='clients')['blocked_clients'] == '1', 20, 'the reader to block')
        c.call(*p, 'SET', 'k', 2)
        if mode:
            c.call(*hidden, 'SET', 'secret', 1)
        c.call(*p, 'SET', 'w', 2)
        self.assertEqual(c.call(*p, 'EXISTS', 'gone'), 0)
        c.call(*p, 'XADD', 'x', '1-1', 'a', 1)
        self.feed(mode, f, folder)
        self.assertEqual(waiter.reply(), [[b'x', [[b'1-1', [b'a', b'1']]]]])
        as_value = b'$7\r\nRESTORE\r\n$1\r\nx\r\n' in cf.Log(folder).payload()
        self.assertEqual(as_value, bool(cl.KEYSPACE_THREADS and not mode))
        events = [(b'set', b'k'), (b'set', b'w'), (b'del', b'gone'), (b'restore' if as_value else b'xadd', b'x')]
        self.assertEqual([(channel.split(b':')[1], key) for _, channel, key in self.pushed(listener, b'pmessage')], events)
        self.assertEqual(self.pushed(tracker, b'invalidate'), [[[b'k']], [[b'gone']]])
        for key, watcher in watchers.items():
            self.assertEqual(watcher.call(*p, 'MULTI'), 'OK')
            self.assertEqual(watcher.call('GET', 'k'), 'QUEUED')
            self.assertEqual(watcher.call('EXEC'), None if key == 'w' else [b'2'], key)

    def test_a_monitor_shows_only_what_clients_send(self):
        folder, s, c, standby, f = self.pair()
        monitor = standby.client()
        self.assertEqual(monitor.call('MONITOR'), 'OK')
        c.call('SET', 'applied-key', 1)
        self.feed('', f, folder)
        f.call('PING', 'the-mark')
        lines = []
        while not lines or 'the-mark' not in lines[-1]:
            lines.append(monitor.read())
        self.assertTrue(any('INFO' in line for line in lines))
        self.assertEqual([line for line in lines if 'applied-key' in line or 'changelog' in line.lower()], [])


class Workers(StandbyServer):
    def check_mode(self, mode):
        folder, s, c, standby, f = self.pair(mode, ('--compute-threads', '2'))
        p, t = cl.at(mode, 'low'), cl.top(mode)
        asked = p + ('FT.SEARCH', 'words', 'common', 'SORTBY', 'n', 'RETURN', 1, 'n', 'LIMIT', 0, DOCUMENTS)
        self.assertEqual(c.call(*p, 'FT.CREATE', 'words', 'PREFIX', 1, 'w:', 'SCHEMA', 't', 'TEXT', 'n', 'NUMERIC'), 'OK')
        documents = [p + ('HSET', 'w:%d' % i, 't', 'common', 'n', i) for i in range(DOCUMENTS)]
        self.assertEqual(c.pipeline(documents), [2] * DOCUMENTS)
        self.feed(mode, f, folder)
        readers = [standby.client() for _ in range(4)]
        for words in (('HSET', 'w:3', 'n', 1000), ('DEL', 'w:5'), ('HSET', 'w:new', 't', 'common', 'n', 500), ('HDEL', 'w:7', 't'),
                      ('SET', 'w:9', 'a string'), ('RENAME', 'w:11', 'elsewhere')):
            before = c.call(*asked)
            c.call(*p, *words)
            after = c.call(*asked)
            self.assertNotEqual(before, after)
            for reader in readers:
                reader.send_many([asked] * 3)
            self.feed(mode, f, folder)
            for reader in readers:
                replies = [reader.reply() for _ in range(3)] + [reader.call(*asked)]
                self.assertIn(after, replies)
                turn = replies.index(after)
                self.assertEqual(replies, [before] * turn + [after] * (len(replies) - turn), words)
        got = lf.info(f, *t, section='server')
        self.assertGreater(int(got['compute_jobs_submitted']), 0)
        self.assertEqual((got['compute_jobs_pending'], got['compute_memory_reserved']), ('0', '0'))
        self.same_state(mode, c, f, 'the primary and a standby that searched on workers')


class HiddenTwins(StandbyServer):
    def reader(self, mode, standby, f):
        if not sl.MODES[mode]['owners']:
            return f
        f.call(*sl.top(mode), 'ACL', 'SETUSER', 'tenant', *(word for word in sl.OWNER_OPERATOR if word not in ('owner-shared', 'owner-operator')))
        return standby.client('tenant')

    def corpora(self, mode, standby, f):
        reader = self.reader(mode, standby, f)
        where = sl.at(mode, *lt.READERS[mode][0])
        frame = 1, 0, b'x'
        text = cl.NEEDS_OPERATOR if mode == 'owners' else cl.NEEDS_TOP
        for words in (('CHANGELOG', 'POSITION'), self.record(cl.EPOCH.hex(), frame)):
            self.assertEqual(cl.error_of(reader, *where, *words), text)
        self.assertEqual(cl.error_of(reader, *where, 'SET', 'k', 1), READONLY)
        return {scope: sl.corpus(reader, mode, *scope) for scope in lt.READERS[mode]}

    def check_mode(self, mode):
        root = self.root
        seen, positions = [], []
        for variant in ('a', 'b'):
            self.root = root / variant
            self.root.mkdir()
            folder, s, c, standby, f = self.pair(mode)
            rig = SimpleNamespace(mode=mode, world=lambda s=s, c=c: self.world(mode, s, c))
            lt.visible_workload(rig, 'base')
            lt.hidden_workload(rig, variant)
            self.feed(mode, f, folder)
            first = self.corpora(mode, standby, f)
            self.assertEqual(f.call(*sl.top(mode), 'SAVE'), 'OK')
            positions.append(self.expected(mode, f)[1])
            standby.kill()
            f = standby.up()
            seen.append({'following': first, 'restarted': self.corpora(mode, standby, f)})
        self.assertNotEqual(*positions)
        diff = sl.differences(*seen)
        self.assertEqual(diff, [], 'a reader sees the hidden data at %r' % diff[:8])


class ForgetOnStandby(cl.ForgetServer, StandbyServer):
    def check_mode(self, mode):
        folder, s, c = self.primary(mode)
        for name, value in ((cl.FORGOTTEN, cl.SECRET), ('kept-user', 'stays')):
            self.fill(mode, c, name, value)
        self.rewrite(mode, c)
        base, _ = self.kept(mode, s, c, 'base')
        standby = self.standby('standby', base, mode, ('--owners-forget-snapshot-delay', '1'))
        f = standby.up()
        f.call(*sl.top(mode), 'ACL', 'SETUSER', 'tenant', 'on', 'nopass', '~*', '+@all', 'clearance:*', 'owner:' + cl.FORGOTTEN)
        tenant = standby.client('tenant')
        self.assertEqual(tenant.call('LABEL', 'AS', sl.MODES[mode]['low'], 'GET', 'key'), cl.SECRET.encode())
        bound = standby.client('tenant')
        self.assertEqual(bound.call('LABEL', 'AS', sl.MODES[mode]['low'], 'WATCH', 'key'), 'OK')
        self.assertEqual(sl.holding(standby.run.directory, cl.SECRET), [SNAPSHOT])
        (standby.run.directory / 'appendonlydir').mkdir()
        (standby.run.directory / 'appendonlydir/appendonly.aof.1.incr.aof').touch()
        number = self.forget(mode, c)
        self.feed(mode, f, folder)
        with self.assertRaises((EOFError, OSError)):
            bound.call('PING')
        self.assertEqual(tenant.call('PING'), 'PONG')
        self.assertEqual(standby.run.log().count(OLD_FILES), 1)
        self.same_state(mode, c, f, 'the primary and the standby after a forget')

        def covered():
            got = lf.info(f, *sl.top(mode))
            return (int(got['owners_forget_sequence']), int(got['owners_forget_in_snapshot'])) == (number, number)
        sl.wait_for(covered, 20, 'the snapshot of the standby to cover the forget')
        for needle in (cl.FORGOTTEN, cl.SECRET):
            self.assertEqual(sl.holding(standby.run.directory, needle), [])
        self.assertEqual(self.saved(standby), self.expected(mode, f)[1])


for _mode in cl.CARRIED:
    if sl.MODES[_mode]['labelled']:
        setattr(Follow, 'test_a_%s_standby_takes_over_a_renamed_scheme' % _mode, cl.mode_test('check_rename', _mode))
    if sl.MODES[_mode]['owners']:
        setattr(ForgetOnStandby, 'test_a_%s_standby_forgets_with_its_primary' % _mode, cl.mode_test('check_mode', _mode))
    setattr(HiddenTwins, 'test_%s_twins_show_a_reader_nothing_of_hidden_data' % _mode, cl.mode_test('check_mode', _mode))
for _mode in ('',) + cl.CARRIED:
    _name = _mode or 'plain'
    setattr(Follow, 'test_a_%s_standby_reaches_the_state_of_its_primary' % _name, cl.mode_test('check_mode', _mode))
    setattr(ReadOnly, 'test_a_%s_standby_keeps_what_expired_until_the_log_removes_it' % _name, cl.mode_test('check_expired', _mode))
    setattr(Hooks, 'test_applied_%s_records_reach_waiting_clients' % _name, cl.mode_test('check_mode', _mode))
    setattr(Workers, 'test_a_%s_standby_searches_on_workers_while_it_applies_records' % _name, cl.mode_test('check_mode', _mode))
for _mode in ('', 'both'):
    _name = _mode or 'plain'
    setattr(ReadOnly, 'test_every_write_is_refused_on_a_%s_standby' % _name, cl.mode_test('check_writes', _mode))
    setattr(Records, 'test_a_%s_record_that_fails_stops_the_standby' % _name, cl.mode_test('check_failure', _mode))


if __name__ == '__main__':
    cl.main()
