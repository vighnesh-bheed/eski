from pathlib import Path
import signal
import sys

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/compatibility'))
import change_log as cl
import change_log_files as cf
import change_log_ship as cs
import kill_matrix as km
import scoped_log as sl

PENDING = 'eski-ship-manifest-pending'
SMALL = ('--change-log-segment-bytes', '4096')
POINTS = {
    'log-create': ('log', km.OPEN, 1),
    'log-write': ('log', 'write', 3),
    'log-sync': ('log', 'fsync', 1),
    'manifest-write': (PENDING, 'write', 1),
    'manifest-rename': (PENDING, km.RENAME, 1),
    'second-rename': (PENDING, km.RENAME, 2),
    'base-write': ('snapshot', 'write', 1),
    'removal': ('removed', 'unlinkat', 1),
}
SEALED_POINTS = {'log-write': 2, 'base-write': 2}
GONE = 'dropped %s, which is damaged or missing'

setUpModule = cl.setUpModule


class FaultServer(cs.ShipServer):
    def kill_shipper(self, shipper, name, calls, when):
        paths = ['-P', name, '-P', str(shipper.target / name)]
        shipper.start(['strace', '-f', '-qq', '-o', '/dev/null', *paths, '-e', 'trace=' + calls,
                       '-e', 'inject=%s:signal=KILL:when=%d' % (calls, when)])
        self.assertEqual(shipper.ended(60), -signal.SIGKILL, shipper.said())
        cs.check_tool(self, shipper.target)

    def damage(self, path):
        data = bytearray(path.read_bytes())
        data[len(data) // 2] ^= 1
        path.write_bytes(data)

    def check_newest(self, mode, c, shipper, name='newest'):
        head, f = self.restored(mode, shipper.target, name)
        self.assertEqual(int(head['position']), self.position(mode, c))
        self.same_state(mode, c, f, 'the primary and the server restored as ' + name)


class KilledShipper(FaultServer):
    def check_kill(self, mode, point):
        folder, s, c = self.primary(mode, SMALL)
        kind, calls, when = POINTS[point]
        if cf.KEY:
            when = SEALED_POINTS.get(point, when)
        removal = point == 'removal'
        shipper = self.shipper(s, folder, '--snapshot-after-bytes', 1, *(('--retain-bytes', 1) if removal else ()))
        epoch = cf.Log(folder).epoch
        self.write(mode, s, c, 'low', 'one')
        end = self.position(mode, c)
        self.wait_shipped(shipper, epoch, end, 1)
        self.assertEqual(shipper.stop(), 0)
        listed = cf.Target(shipper.target).sections[0].entries
        self.write(mode, s, c, 'mid', 'two')
        self.rewrite(mode, c)
        base = self.anchored(mode, c)
        self.write(mode, s, c, 'high', 'three')
        places = {'log': ('log', end), 'snapshot': ('snapshot', base), 'removed': ('snapshot', 1)}
        name = kind
        if kind in places:
            kind, first = places[kind]
            name = cf.object_name(epoch, cf.Entry(kind, first, first, 0, '', 0))
        self.kill_shipper(shipper, name, calls, when)
        target = cf.Target(shipper.target)
        [(_, first, last)] = target.ranges()
        self.assertEqual(first, base if removal else 1)
        self.assertGreaterEqual(last, end)
        if not removal:
            self.assertEqual(target.sections[0].entries[:len(listed)], listed)
        shipper.start()
        self.write(mode, s, c, 'side', 'four')
        self.wait_shipped(shipper, epoch, self.position(mode, c), base)
        self.assertEqual(shipper.stop(), 0)
        self.check_target(shipper.target, folder)
        self.check_newest(mode, c, shipper)


class DamagedCopy(FaultServer):
    def check_mode(self, mode):
        folder, s, c = self.primary(mode, SMALL)
        shipper = self.shipper(s, folder, '--snapshot-after-bytes', 1)
        epoch = cf.Log(folder).epoch
        self.write(mode, s, c, 'low', 'one')
        self.rewrite(mode, c)
        base = self.anchored(mode, c)
        self.wait_shipped(shipper, epoch, self.position(mode, c), base)
        self.write(mode, s, c, 'mid', 'two')
        self.wait_shipped(shipper, epoch, self.position(mode, c))
        self.assertEqual(shipper.stop(), 0)
        objects = self.check_target(shipper.target, folder).objects()
        whole = {path: cf.content(path) for _, _, path in objects}
        logs = [path for _, entry, path in objects if entry.kind == 'log']
        snapshot = next(path for _, entry, path in objects if (entry.kind, entry.first) == ('snapshot', base))
        self.damage(logs[0])
        self.damage(snapshot)
        logs[-1].unlink()
        text = '%s: Corrupt\n%s: Corrupt\n%s: Missing' % (logs[0].name, snapshot.name, logs[-1].name)
        self.assertEqual(self.answers(cl.CORRUPT, text, shipper.target, 'verify'), b'files=%d damaged=3\n' % len(objects))
        got = cl.reader(shipper.target, 'restore', self.root / 'refused')
        self.assertEqual(got.returncode, cl.CORRUPT)
        self.assertIn(got.stderr.decode().strip(), text.splitlines())
        self.assertFalse((self.root / 'refused').exists())
        shipper.start()
        self.write(mode, s, c, 'high', 'three')
        self.wait_shipped(shipper, epoch, self.position(mode, c), base)
        self.assertEqual(shipper.stop(), 0)
        said = shipper.said().splitlines()
        self.assertEqual([line for line in said if line.startswith('wrote ')], ['wrote %s again' % path.name for path in (logs[0], logs[-1])])
        self.assertEqual([line for line in said if line.startswith('dropped ')], [GONE % snapshot.name])
        for path, data in whole.items():
            self.assertEqual(cf.content(path), data, path.name)
        self.check_target(shipper.target, folder)
        self.check_newest(mode, c, shipper)


class LateShipper(FaultServer):
    def check_mode(self, mode):
        folder, s, c = self.primary(mode, SMALL + ('--change-log-retain-bytes', '131072'))
        shipper = self.shipper(s, folder)
        epoch = cf.Log(folder).epoch
        self.write(mode, s, c, 'low', 'one')
        end = self.position(mode, c)
        want = self.reading(mode, c)
        self.wait_shipped(shipper, epoch, end, 1)
        self.assertEqual(shipper.stop(), 0)
        while int(self.answers(0, '', folder, 'first').split()[1]) <= end:
            c.call(*cl.at(mode, 'mid'), 'SET', 'fill', 'x' * 3000)
        shipper.start()
        sl.wait_for(lambda: 'waiting for a base of epoch %s\n' % epoch.hex() in shipper.said(), 40, 'the shipper to find the hole')
        self.assertIn('cannot ship position %d of the log: Stale\n' % end, shipper.said())
        self.rewrite(mode, c)
        base = self.anchored(mode, c)
        self.write(mode, s, c, 'high', 'two')
        self.wait_shipped(shipper, epoch, self.position(mode, c), base)
        self.assertEqual(shipper.stop(), 0)
        target = self.check_target(shipper.target)
        self.assertEqual(target.ranges(), [(epoch, 1, end), (epoch, base, self.position(mode, c))])
        self.answers(cl.CONTINUITY, 'epoch %s position %d: Stale' % (epoch.hex(), base - 1), shipper.target, 'restore', self.root / 'refused',
                     '--epoch', epoch.hex(), '--position', base - 1)
        _, f = self.restored(mode, shipper.target, 'before', '--epoch', epoch.hex(), '--position', end)
        self.same_reading(want, self.reading(mode, f), 'the end of the first run')
        self.check_newest(mode, c, shipper)
        lost = next(path for _, entry, path in target.objects() if entry.kind == 'log')
        self.damage(lost)
        self.answers(cl.CORRUPT, '%s: Corrupt' % lost.name, shipper.target, 'verify')
        shipper.start()
        self.write(mode, s, c, 'mid', 'three')
        self.wait_shipped(shipper, epoch, self.position(mode, c), base)
        self.assertEqual(shipper.stop(), 0)
        self.assertIn(GONE % lost.name, shipper.said().splitlines())
        self.assertEqual(self.check_target(shipper.target).ranges(), [(epoch, 1, 1), (epoch, base, self.position(mode, c))])
        self.check_newest(mode, c, shipper, 'later')


class KilledPrimary(FaultServer):
    def follow(self, mode, folder, s, shipper, old):
        c = s.up()
        new = cf.Log(folder).epoch
        self.wait_shipped(shipper, new, self.position(mode, c), 1)
        self.assertEqual(shipper.stop(), 0)
        target = self.check_target(shipper.target, folder)
        self.assertEqual([(section.epoch, section.state) for section in target.sections], [(old, 'ended'), (new, 'open')])
        end = target.ranges()[0][2]
        self.assertEqual(end, cf.Log(folder, old).next)
        self.check_newest(mode, c, shipper)
        return target, self.restored(mode, shipper.target, 'old', '--epoch', old.hex(), '--position', end)[1]

    def check_answers(self, mode, after):
        folder, s, c = self.primary(mode)
        shipper = self.shipper(s, folder)
        epoch = cf.Log(folder).epoch
        self.wait_shipped(shipper, epoch, 1, 1)
        p = cl.at(mode, 'mid')
        acknowledged, sent = self.count_until_killed(s, c, p, after)
        target, f = self.follow(mode, folder, s, shipper, epoch)
        value = int(f.call(*p, 'GET', 'n'))
        self.assertEqual(sorted((acknowledged, value, sent)), [acknowledged, value, sent])
        stream, _ = self.export(folder, epoch.hex(), 1, ended='Ended')
        base = self.root / 'first-base'
        base.write_bytes(cf.content(shipper.target / cf.object_name(epoch, target.sections[0].entries[0])))
        self.same_state(mode, f, self.restore('exported', base, stream, mode), 'the copy and the log of the ended epoch')

    def check_rewrite(self, mode, point):
        folder, s, c = self.primary(mode)
        shipper = self.shipper(s, folder, '--snapshot-after-bytes', 1)
        epoch = cf.Log(folder).epoch
        self.write(mode, s, c, 'mid', 'one')
        self.rewrite(mode, c)
        self.write(mode, s, c, 'high', 'two')
        want = self.reading(mode, c)
        self.kill_rewrite(mode, s, c, point)
        _, f = self.follow(mode, folder, s, shipper, epoch)
        self.same_reading(want, self.reading(mode, f), 'the end of the killed epoch')


class ForgottenUser(FaultServer, cl.ForgetServer):
    def filled(self, mode):
        folder, s, c = self.primary(mode)
        shipper = self.shipper(s, folder)
        epoch = cf.Log(folder).epoch
        self.fill(mode, c, cl.FORGOTTEN, cl.SECRET)
        self.fill(mode, c, 'stays-user-5', 'kept')
        self.wait_shipped(shipper, epoch, self.position(mode, c), 1)
        return folder, s, c, shipper, epoch

    def held(self, folder):
        return self.holders(folder, cl.FORGOTTEN, cl.SECRET)

    def check_gone(self, mode, folder, c, shipper):
        self.assertEqual(self.held(shipper.target), [])
        target = self.check_target(shipper.target, folder)
        self.assertEqual({entry.forget for _, entry, _ in target.objects()}, {1})
        self.check_newest(mode, c, shipper)
        self.assertEqual(self.held(self.root / 'newest'), [])
        return target

    def check_purge(self, mode):
        folder, s, c, shipper, epoch = self.filled(mode)
        before = self.position(mode, c)
        self.assertEqual(self.forget(mode, c), 1)
        self.wait_shipped(shipper, epoch, self.position(mode, c))
        self.assertTrue(self.held(shipper.target))
        self.rewrite(mode, c)
        base = self.anchored(mode, c)

        def covered():
            got = cl.reader(shipper.target, 'verify')
            self.assertEqual((got.returncode, got.stderr), (0, b''))
            return (epoch, base) in cf.Target(shipper.target).snapshots()
        sl.wait_for(covered, 40, 'the base that covers the forget')
        self.assertEqual(shipper.stop(), 0)
        self.assertIn('dropping everything from before forget 1\n', shipper.said())
        self.check_gone(mode, folder, c, shipper)
        self.answers(cl.CONTINUITY, 'epoch %s position %d: Stale' % (epoch.hex(), before), shipper.target, 'restore', self.root / 'refused',
                     '--epoch', epoch.hex(), '--position', before)

    def check_kill(self, mode):
        folder, s, c, shipper, epoch = self.filled(mode)
        self.forget(mode, c)
        self.wait_shipped(shipper, epoch, self.position(mode, c))
        self.assertEqual(shipper.stop(), 0)
        name = self.held(shipper.target)[0]
        self.rewrite(mode, c)
        self.kill_shipper(shipper, name, 'unlinkat', 1)
        self.assertIn(name, self.held(shipper.target))
        self.assertNotIn(name, [path.name for _, _, path in cf.Target(shipper.target).objects()])
        shipper.start()
        self.fill(mode, c, 'stays-user-5', 'more')
        self.wait_shipped(shipper, epoch, self.position(mode, c), self.anchored(mode, c))
        self.assertEqual(shipper.stop(), 0)
        self.check_gone(mode, folder, c, shipper)

    def check_late(self, mode):
        folder, s, c, shipper, epoch = self.filled(mode)
        before = self.position(mode, c)
        self.assertEqual(shipper.stop(), 0)
        self.forget(mode, c)
        self.rewrite(mode, c)
        self.wait_dropped(mode, c, 1)
        self.assertTrue(self.held(shipper.target))
        shipper.start()
        self.fill(mode, c, 'stays-user-5', 'more')
        self.wait_shipped(shipper, epoch, self.position(mode, c), self.anchored(mode, c))
        self.assertEqual(shipper.stop(), 0)
        self.assertIn('cannot ship position %d of the log: Stale\n' % before, shipper.said())
        target = self.check_gone(mode, folder, c, shipper)
        self.assertEqual(target.ranges(), [(epoch, self.anchored(mode, c), self.position(mode, c))])

    def check_ended_epoch(self, mode):
        folder, s, c, shipper, epoch = self.filled(mode)
        self.assertEqual(s.stop(), 0)
        c = s.up()
        new = cf.Log(folder).epoch
        self.wait_shipped(shipper, new, self.position(mode, c), 1)
        self.assertEqual([section.epoch for section in cf.Target(shipper.target).sections], [epoch, new])
        self.assertTrue(self.held(shipper.target))
        self.forget(mode, c)
        self.rewrite(mode, c)
        self.wait_shipped(shipper, new, self.position(mode, c), self.anchored(mode, c))
        self.assertEqual(shipper.stop(), 0)
        target = self.check_gone(mode, folder, c, shipper)
        self.assertEqual([section.epoch for section in target.sections], [new])


for _index, _mode in enumerate(('',) + cl.CARRIED):
    _name = _mode or 'plain'
    setattr(DamagedCopy, 'test_a_damaged_%s_copy_is_made_whole' % _name, cl.mode_test('check_mode', _mode))
    setattr(LateShipper, 'test_a_late_shipper_of_a_%s_log_goes_on_behind_the_hole' % _name, cl.mode_test('check_mode', _mode))
    setattr(KilledPrimary, 'test_the_copy_of_a_killed_%s_epoch_holds_every_answered_write' % _name,
            cl.mode_test('check_answers', _mode, 100 + 700 * _index))
for _mode in ('', 'both'):
    for _point in POINTS:
        setattr(KilledShipper, 'test_a_kill_at_the_%s_leaves_a_whole_%s_copy' % (_point, _mode or 'plain'), cl.mode_test('check_kill', _mode, _point))
    for _point in cl.AnchorServer.POINTS:
        setattr(KilledPrimary, 'test_a_copy_follows_a_%s_primary_killed_at_the_%s' % (_mode or 'plain', _point),
                cl.mode_test('check_rewrite', _mode, _point))
for _mode in ('owners', 'both'):
    setattr(ForgottenUser, 'test_a_covered_forget_leaves_the_%s_copy' % _mode, cl.mode_test('check_purge', _mode))
    setattr(ForgottenUser, 'test_a_killed_removal_from_a_%s_copy_is_finished' % _mode, cl.mode_test('check_kill', _mode))
    setattr(ForgottenUser, 'test_a_late_shipper_drops_what_a_%s_log_forgot' % _mode, cl.mode_test('check_late', _mode))
    setattr(ForgottenUser, 'test_a_forget_reaches_an_ended_%s_epoch_of_the_copy' % _mode, cl.mode_test('check_ended_epoch', _mode))


if __name__ == '__main__':
    cs.main()
