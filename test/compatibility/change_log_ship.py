import atexit
import hashlib
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
from unittest import mock

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/compatibility'))
import change_log as cl
import change_log_files as cf
import labelled_files as lf
import labelled_log as ll
import scoped_log as sl
import sealed_files as sf

CLAIMED = 8
EPOCH = cl.EPOCH
OTHER = cl.OTHER
FILES = {'appendonly.aof.1.base.rdb', 'appendonly.aof.1.incr.aof', cl.MANIFEST}
NAMES = b'label-levels "U,TOP SECRET"\nlabel-compartments "A"\nlabel-trust-levels "WEB"\nowners yes\n'

setUpModule = cl.setUpModule


def use_key(folder):
    path = folder / 'copy.key'
    cf.KEY = sf.Opener(sf.write_key(path))
    cl.SEAL = ('--seal-key-file', str(path))


def seal_copies(test):
    if cf.KEY is None:
        test.addCleanup(setattr, cf, 'KEY', None)
        test.addCleanup(setattr, cl, 'SEAL', ())
        use_key(test.root)


def check_tool(test, folder):
    target = cf.Target(folder)
    states = {section.epoch: section.state for section in target.sections}
    entries = [entry for _, entry, _ in target.objects()]
    covered = max((entry.forget for entry in entries if entry.kind == 'snapshot'), default=0)
    lines = ['epoch=%s state=%s from=%d to=%d' % (epoch.hex(), states[epoch], first, last) for epoch, first, last in target.ranges()]
    lines.append('files=%d bytes=%d forget=%d' % (len(entries), sum(entry.size for entry in entries), covered))
    test.assertEqual(test.answers(0, '', folder, 'status').decode().splitlines(), lines)
    test.assertEqual(test.answers(0, '', folder, 'verify'), b'files=%d damaged=0\n' % len(entries))


class Shipper:
    def __init__(self, s, source, target, options=()):
        self.target = target
        self.path = target.parent / (target.name + '.txt')
        self.command = [str(cl.READER), str(source), 'ship', str(target), '--aof-dir', str(sl.log_dir(s.run.directory)), '--poll-ms', '5']
        self.command += map(str, (*cl.SEAL, *options))
        self.process = None

    def start(self, tracer=()):
        with self.path.open('ab') as out:
            self.process = subprocess.Popen([*tracer, *self.command], stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT,
                                            start_new_session=True)

    def said(self):
        return self.path.read_text()

    def ended(self, timeout):
        code = self.process.wait(timeout)
        self.process = None
        return code

    def stop(self, signal_number=signal.SIGTERM):
        self.process.send_signal(signal_number)
        return self.ended(30)

    def kill(self):
        if self.process is not None:
            if self.process.poll() is None:
                os.killpg(self.process.pid, signal.SIGKILL)
            self.ended(30)


class ShipServer(cl.AnchorServer):
    def setUp(self):
        super().setUp()
        self.shippers = []
        self.addCleanup(self.kill_shippers)

    def kill_shippers(self):
        for shipper in self.shippers:
            shipper.kill()

    def shipper(self, s, source, *options, name='target'):
        shipper = Shipper(s, source, self.folder(name), options)
        self.shippers.append(shipper)
        shipper.start()
        return shipper

    def position(self, mode, c):
        return c.call(*cl.top(mode), 'CHANGELOG', 'POSITION')[3]

    def anchored(self, mode, c):
        return int(lf.info(c, *cl.top(mode))['change_log_anchor_position'])

    def wait_shipped(self, shipper, epoch, position, base=None):
        def shipped():
            if shipper.process.poll() is not None:
                raise AssertionError('the shipper ended: ' + shipper.said())
            if not (shipper.target / cf.SHIP_MANIFEST).exists():
                return False
            target = cf.Target(shipper.target)
            if not target.sections or target.sections[-1].epoch != epoch:
                return False
            return target.ranges()[-1][2] == position and (base is None or (epoch, base) in target.snapshots())
        sl.wait_for(shipped, 40, 'the shipper to reach position %d' % position)

    def reading(self, mode, c, renamed=False):
        if not mode:
            return {'digest': c.call('DEBUG', 'DIGEST'), 'keyspace': sl.info_lines(c, (), ('keyspace',))}
        if renamed:
            return dict(enumerate(self.digests(c, sl.top(mode))))
        return sl.state(c, mode)

    def same_reading(self, want, got, what):
        diff = sl.differences(want, got)
        self.assertEqual(diff, [], '%s differs at %r' % (what, diff[:8]))

    def restored(self, mode, target, name, *options):
        head, settings = cl.parsed(self.answers(0, '', target, 'restore', self.root / name, *options))
        words = [word for setting, value in settings.items() for word in ('--' + setting, value)]
        return head, self.server(name, extra=words, mode=mode).up()

    def holders(self, folder, *needles):
        return sorted(path.name for path in sl.tree_files(folder) if any(needle.encode() in cf.content(path) for needle in needles))

    def check_object(self, section, entry, path):
        data = path.read_bytes()
        found = (path.stat().st_mode & 0o777, len(data), hashlib.sha256(data).hexdigest())
        self.assertEqual(found, (0o600, entry.size, entry.digest), path.name)
        data = cf.opened(entry.kind, data)
        if entry.kind == 'log':
            segment = cf.Segment(section.epoch, section.flags, entry.first, data)
            self.assertFalse(segment.torn, path.name)
            self.assertEqual(entry.first + len(segment.frames), entry.last + 1, path.name)
            self.assertEqual(segment.scope['forget'] if segment.scope else 0, entry.forget, path.name)
            return [segment]
        self.assertEqual(lf.reseal(data), data, path.name)
        epoch, flags, position, scope = cf.parse_anchor(lf.aux_fields(data)[cl.ANCHOR])
        self.assertEqual((epoch, flags, position), (section.epoch, section.flags, entry.first), path.name)
        self.assertEqual(scope['forget'] if scope else 0, entry.forget, path.name)
        return []

    def check_target(self, folder, source=None):
        target = cf.Target(folder)
        listed = {cf.SHIP_MANIFEST, cf.SHIP_LOCK}
        logs = {section.epoch: [] for section in target.sections}
        for section, entry, path in target.objects():
            listed.add(path.name)
            logs[section.epoch] += self.check_object(section, entry, path)
        self.assertEqual({path.name for path in folder.iterdir()}, listed)
        check_tool(self, folder)
        if source is None:
            return target
        for epoch, segments in logs.items():
            log = cf.Log(source, epoch)
            positions = {frame[0] for segment in segments for frame in segment.frames}
            self.assertEqual([frame for segment in segments for frame in segment.frames], [frame for frame in log.frames() if frame[0] in positions])
            for segment in segments:
                self.assertEqual(segment.scope, log.scope_at(segment.first))
        return target


class ShipRestore(ShipServer):
    def rename(self, mode, c):
        c.call(*sl.top(mode), 'CONFIG', 'SET', 'label-levels', 'U,CUI,S')
        c.call(*sl.at(mode, 'CUI', ll.SCOPES[mode]['mid'][1]), 'RPUSH', 'renamed', 1, 2, 3)

    def check_mode(self, mode):
        folder, s, c = self.primary(mode, ('--change-log-segment-bytes', '4096'))
        labelled = bool(mode) and sl.MODES[mode]['labelled']
        shipper = self.shipper(s, folder, '--snapshot-after-bytes', 1)
        epoch = cf.Log(folder).epoch
        self.wait_shipped(shipper, epoch, self.position(mode, c), 1)
        bases = [1]
        points = []

        def write(name, tag, renamed=False):
            self.write(mode, s, c, name, tag)
            points.append((self.position(mode, c), renamed, self.reading(mode, c, renamed)))

        def based():
            bases.append(self.anchored(mode, c))
            self.wait_shipped(shipper, epoch, self.position(mode, c), bases[-1])

        write('low', 'one')
        self.write(mode, s, c, 'side', 'after-one')
        self.rewrite(mode, c)
        based()
        write('mid', 'two')
        self.write(mode, s, c, 'side', 'after-two')
        if labelled:
            self.rename(mode, c)
        else:
            self.rewrite(mode, c)
        based()
        write('high', 'three', labelled)
        self.write(mode, s, c, 'side', 'after-three')
        self.rewrite(mode, c)
        based()
        write('low', 'four', labelled)
        end, renamed, newest = points[-1]
        self.wait_shipped(shipper, epoch, end)
        self.assertEqual(shipper.stop(), 0)
        self.assertEqual([line for line in shipper.said().splitlines() if not line.startswith(('shipped ', 'waiting '))], [])
        target = self.check_target(shipper.target, folder)
        self.assertEqual(target.snapshots(), [(epoch, base) for base in bases])
        self.assertEqual(target.ranges(), [(epoch, 1, end)])
        self.assertEqual([(section.flags, section.state) for section in target.sections], [(cf.FLAGS[mode], 'open')])
        for i, (position, was_renamed, want) in enumerate(points):
            head, f = self.restored(mode, shipper.target, 'at-%d' % i, '--epoch', epoch.hex(), '--position', position)
            self.assertEqual((head['epoch'], head['position']), (epoch.hex(), str(position)))
            self.same_reading(want, self.reading(mode, f, was_renamed), 'the state at position %d' % position)
        section = target.sections[0]
        kept = [entry for entry in section.entries if entry.kind == 'log' or entry.first == 1]
        target.sections = [section._replace(entries=kept)]
        target.store()
        head, f = self.restored(mode, shipper.target, 'from-the-first')
        self.assertEqual((head['epoch'], head['position']), (epoch.hex(), str(end)))
        self.same_reading(newest, self.reading(mode, f, renamed), 'the newest state restored from the first snapshot')


class Epochs(ShipServer):
    def check_mode(self, mode):
        folder, s, c = self.primary(mode)
        shipper = self.shipper(s, folder)
        old = cf.Log(folder).epoch
        self.write(mode, s, c, 'mid', 'one')
        self.wait_shipped(shipper, old, self.position(mode, c), 1)
        self.assertEqual(shipper.stop(signal.SIGINT), 0)
        listed = cf.Target(shipper.target).sections[0].entries
        self.write(mode, s, c, 'high', 'two')
        end = self.position(mode, c)
        want = self.reading(mode, c)
        self.assertEqual(s.stop(), 0)
        c = s.up()
        new = cf.Log(folder).epoch
        self.assertNotEqual(new, old)
        shipper.start()
        self.write(mode, s, c, 'low', 'three')
        self.wait_shipped(shipper, new, self.position(mode, c), 1)
        self.assertEqual(shipper.stop(), 0)
        self.assertIn('epoch %s ended before position %d\n' % (old.hex(), end), shipper.said())
        target = self.check_target(shipper.target, folder)
        self.assertEqual([(section.epoch, section.state) for section in target.sections], [(old, 'ended'), (new, 'open')])
        self.assertEqual(target.sections[0].entries[:len(listed)], listed)
        self.assertEqual(target.ranges(), [(old, 1, end), (new, 1, self.position(mode, c))])
        _, f = self.restored(mode, shipper.target, 'old', '--epoch', old.hex(), '--position', end)
        self.same_reading(want, self.reading(mode, f), 'the end of the earlier epoch')
        head, f = self.restored(mode, shipper.target, 'new')
        self.assertEqual(head['epoch'], new.hex())
        self.same_state(mode, c, f, 'the primary and the newest position')


class SingleWriter(ShipServer):
    def test_a_second_shipper_is_refused(self):
        folder, s, c = self.primary('')
        first = self.shipper(s, folder)
        epoch = cf.Log(folder).epoch
        c.call('SET', 'k', 1)
        self.wait_shipped(first, epoch, self.position('', c), 1)
        second = subprocess.run(first.command, capture_output=True, timeout=30)
        self.assertEqual((second.returncode, second.stderr.decode()), (CLAIMED, '%s: Claimed\n' % first.target))
        c.call('SET', 'k', 2)
        self.wait_shipped(first, epoch, self.position('', c))
        self.assertEqual(first.stop(), 0)
        c.call('SET', 'k', 3)
        first.start()
        self.wait_shipped(first, epoch, self.position('', c))
        self.assertEqual(first.stop(), 0)
        logs = [(entry.first, entry.last) for entry in cf.Target(first.target).sections[0].entries if entry.kind == 'log']
        self.assertEqual(logs, [(1, 2), (3, 3)])


class CraftedTarget(cl.Base):
    def scope(self, forget=0):
        return cf.scope_record(3, forget, ['U', 'TOP SECRET'], ['A'], ['WEB'])

    def snapshot(self, position):
        anchor = b'\xfa' + lf.string(cl.ANCHOR) + lf.string(cf.anchor_record(EPOCH, position, self.scope()))
        return 'snapshot', position, position, 0, lf.seal(lf.aux_head() + anchor + lf.select(0) + lf.string_key('k', str(position)))

    def log(self, first, *frames):
        return 'log', first, first + len(frames) - 1, 0, cf.segment_file(EPOCH, first, frames, self.scope())

    def sample(self, name='target'):
        folder = self.folder(name)
        objects = [self.snapshot(1), self.log(1, (-1, b'one'), (0, b'two'), (0, b'three')), self.snapshot(3),
                   self.snapshot(7), self.log(7, (0, b'seven'), (2, b'eight')), self.log(9, (2, b'nine'))]
        cf.write_target(folder, EPOCH, 3, objects)
        return folder, {(kind, first): data for kind, first, _, _, data in objects}

    def refused(self, code, text, folder, *options, out='refused'):
        self.answers(code, text, folder, 'restore', self.root / out, *options)
        self.assertFalse((self.root / out).exists())

    def at(self, position, epoch=EPOCH):
        return '--epoch', epoch.hex(), '--position', position

    def test_every_position_restores_from_an_independent_writer(self):
        folder, data = self.sample()
        select = b'*2\r\n$6\r\nSELECT\r\n$1\r\n0\r\n'
        cases = {1: (1, b''), 2: (1, b'one'), 3: (3, b''), 4: (3, select + b'three'), 7: (7, b''), 8: (7, select + b'seven'),
                 9: (7, select + b'seveneight'), 10: (7, select + b'seveneightnine')}
        self.assertEqual(cf.Target(folder).ranges(), [(EPOCH, 1, 4), (EPOCH, 7, 10)])
        check_tool(self, folder)
        for position, (base, stream) in cases.items():
            out = self.root / ('out-%d' % position)
            words = b'version=2 labelled=1 owners=1 forget=0 epoch=%s position=' % EPOCH.hex().encode()
            self.assertEqual(self.answers(0, '', folder, 'restore', out, *self.at(position)), words + b'%d\n' % position + NAMES)
            written = {path.name: path for path in sl.log_dir(out).iterdir()}
            self.assertEqual(set(written), FILES)
            self.assertEqual([path.name for path in out.iterdir()], [sl.log_dir(out).name])
            self.assertEqual({path.stat().st_mode & 0o777 for path in written.values()}, {0o600})
            self.assertEqual({path.stat().st_mode & 0o777 for path in (out, sl.log_dir(out))}, {0o700})
            self.assertEqual(cl.base_file(out).read_bytes(), data['snapshot', base])
            self.assertEqual(sl.last_incr(out).read_bytes(), cf.marker(3) + stream)
            alone = self.root / ('alone-%d' % position)
            self.assertEqual(self.answers(0, '', folder, 'restore', alone, *self.at(position), '--snapshot-only'), words + b'%d\n' % base + NAMES)
            self.assertEqual((alone.read_bytes(), alone.stat().st_mode & 0o777), (data['snapshot', base], 0o600))
        newest = self.root / 'newest'
        self.answers(0, '', folder, 'restore', newest)
        self.assertEqual(sl.last_incr(newest).read_bytes(), cf.marker(3) + cases[10][1])

    def test_a_result_is_named_on_disk_before_the_tool_answers(self):
        folder, _ = self.sample()
        place = self.folder('place')
        for options in ((), ('--snapshot-only',)):
            out = place / 'out'
            words = ['strace', '-f', '-qq', '-o', '/dev/null', '-P', place, '-e', 'trace=fsync', '-e', 'inject=fsync:error=EIO',
                     cl.READER, folder, 'restore', out, *options, *cl.SEAL]
            got = subprocess.run([*map(str, words)], capture_output=True, timeout=60)
            self.assertEqual((got.returncode, got.stdout), (cl.CORRUPT, b''), got.stderr)
            self.assertIn('%s: IO' % out, got.stderr.decode())
            self.assertEqual(list(place.iterdir()), [])

    def test_positions_without_a_snapshot_before_them_are_refused(self):
        folder, _ = self.sample()
        epoch = EPOCH.hex()
        for position, text in ((5, 'Stale'), (6, 'Stale'), (11, 'Ahead'), ((1 << 64) - 1, 'Ahead')):
            self.refused(cl.CONTINUITY, 'epoch %s position %d: %s' % (epoch, position, text), folder, *self.at(position))
        self.refused(cl.CONTINUITY, 'epoch %s position 1: Wrong_Epoch' % OTHER.hex(), folder, *self.at(1, OTHER))
        for position in ('0', '-1', '1x', str(1 << 64)):
            self.refused(cl.CORRUPT, 'Invalid', folder, *self.at(position))
        self.refused(cl.CORRUPT, 'Invalid', folder, '--epoch', epoch[1:], '--position', 1)
        kept = self.root / 'kept'
        kept.write_text('stays')
        self.answers(cl.CORRUPT, '%s exists' % kept, folder, 'restore', kept)
        self.assertEqual(kept.read_text(), 'stays')

    def test_damaged_and_missing_objects_are_named(self):
        folder, data = self.sample()
        target = cf.Target(folder)
        for _, entry, path in target.objects():
            covered = {('snapshot', 1): (1, 2), ('log', 1): (2, 4), ('snapshot', 3): (3, 4), ('snapshot', 7): (7, 10), ('log', 7): (8, 10), ('log', 9): (10,)}
            needed = covered[entry.kind, entry.first]
            whole = path.read_bytes()
            for damage, text in ((whole[:-1], 'Corrupt'), (whole[:40] + bytes([whole[40] ^ 1]) + whole[41:], 'Corrupt'), (None, 'Missing')):
                if damage is None:
                    path.unlink()
                else:
                    path.write_bytes(damage)
                self.assertEqual(self.answers(cl.CORRUPT, '%s: %s' % (path.name, text), folder, 'verify'), b'files=6 damaged=1\n')
                for position in needed:
                    self.refused(cl.CORRUPT, '%s: %s' % (path.name, text), folder, *self.at(position))
                for position in {1, 2, 3, 4, 7, 8, 9, 10} - set(range(needed[0], needed[-1] + 1)):
                    out = self.root / ('%s-%d-%s-%d' % (entry.kind, entry.first, 'gone' if damage is None else len(damage), position))
                    self.answers(0, '', folder, 'restore', out, *self.at(position))
                    shutil.rmtree(out)
            cf.put_file(path, whole + b'an unlisted tail')
            check_tool(self, folder)
            self.answers(0, '', folder, 'restore', self.root / 'with-tail', *self.at(needed[-1]))
            shutil.rmtree(self.root / 'with-tail')
            cf.put_file(path, whole)
        section = target.sections[0]
        moved = section.entries[0]._replace(first=2, last=2)
        cf.put_file(folder / cf.object_name(EPOCH, moved), target.objects()[0][2].read_bytes())
        target.sections = [section._replace(entries=[section.entries[1], moved] + section.entries[2:])]
        target.store()
        self.refused(cl.CORRUPT, '%s: Corrupt' % cf.object_name(EPOCH, moved), folder, *self.at(2))
        self.answers(cl.CORRUPT, '%s: Corrupt' % cf.object_name(EPOCH, moved), folder, 'verify')

    def test_verify_reads_every_record_of_a_log_file(self):
        frames = ((-1, b'one'), (0, b'two'), (0, b'three'))
        kind, first, last, forget, whole = self.log(1, *frames)
        cases = [whole[:-1] + b'x', whole[:-1], whole + b'x', whole + cf.frame(4, 0, b'four'), self.log(1, *frames[:2])[4], self.log(2, *frames)[4],
                 cf.segment_file(EPOCH, 1, frames), cf.segment_file(OTHER, 1, frames, self.scope())]
        for i, data in enumerate(cases):
            folder = self.folder('target-%d' % i)
            cf.write_target(folder, EPOCH, 3, [self.snapshot(1), (kind, first, last, forget, data)])
            name = cf.object_name(EPOCH, cf.Target(folder).sections[0].entries[1])
            self.assertEqual(self.answers(cl.CORRUPT, '%s: Corrupt' % name, folder, 'verify'), b'files=2 damaged=1\n')

    def test_a_damaged_manifest_is_refused(self):
        folder, _ = self.sample()
        path = folder / cf.SHIP_MANIFEST
        whole = cf.content(path)
        cases = [(b'', 'Corrupt'), (whole[:-1], 'Corrupt'), (whole + b'\n', 'Corrupt'), (whole.replace(b'state open', b'state lost'), 'Corrupt'),
                 (whole.replace(b'eski-ship 1', b'eski-ship 2'), 'Unsupported')]
        for data, text in cases:
            path.write_bytes(cf.stored('manifest', data))
            code = cl.UNSUPPORTED if text == 'Unsupported' else cl.CORRUPT
            self.refused(code, '%s: %s' % (folder, text), folder)
            for command in ('status', 'verify'):
                self.answers(code, '%s: %s' % (folder, text), folder, command)
        path.write_bytes(cf.stored('manifest', cf.manifest_text([])))
        check_tool(self, folder)
        self.refused(cl.CORRUPT, '%s holds no snapshot yet' % folder, folder)
        path.chmod(0o644)
        self.refused(cl.CORRUPT, '%s: Invalid' % folder, folder)
        path.unlink()
        self.refused(cl.CORRUPT, '%s: Missing' % folder, folder)
        folder.chmod(0o750)
        self.refused(cl.CORRUPT, '%s: Invalid' % folder, folder)

    def test_a_shipper_refuses_what_it_cannot_continue(self):
        folder, _ = self.sample()
        source, aof = self.folder('source'), self.folder('aof')
        options = ('--aof-dir', aof)
        self.answers(cl.CORRUPT, 'Missing', source, 'ship', self.folder('empty'), *options)
        self.assertEqual(cf.content(self.root / 'empty' / cf.SHIP_MANIFEST), cf.manifest_text([]))
        self.answers(cl.CORRUPT, '%s: Missing' % (self.root / 'nothing'), source, 'ship', folder, '--aof-dir', self.root / 'nothing')
        path = folder / cf.SHIP_MANIFEST
        whole = path.read_bytes()
        path.write_bytes(cf.stored('manifest', cf.content(path).replace(b'eski-ship 1', b'eski-ship 2')))
        self.answers(cl.UNSUPPORTED, 'Unsupported', source, 'ship', folder, *options)
        path.write_bytes(whole)
        section, entry, log = next(row for row in cf.Target(folder).objects() if row[1].kind == 'log')
        log.write_bytes(log.read_bytes()[:-1])
        self.answers(cl.CORRUPT, 'cannot read %s or write it again\nMissing' % log.name, source, 'ship', folder, *options)
        path.unlink()
        before = sorted(item.name for item in folder.iterdir())
        got = cl.reader(source, 'ship', folder, *options)
        self.assertEqual(got.returncode, cl.CORRUPT)
        self.assertRegex(got.stderr.decode(), r'\Aeski-ship-(log|snapshot)-[0-9a-f-]+\.(log|rdb) has no manifest beside it\nMissing\n\Z')
        self.assertEqual(sorted(item.name for item in folder.iterdir()), before)
        folder.chmod(0o750)
        self.answers(cl.CORRUPT, '%s: Invalid' % folder, source, 'ship', folder, *options)

    def test_a_copy_is_sealed_with_one_key_or_plain(self):
        seal_copies(self)
        other = self.root / 'other.key'
        sf.write_key(other)
        sealed, _ = self.sample('sealed')
        with mock.patch.object(cf, 'KEY', None):
            plain, _ = self.sample('plain')
        source, aof = self.folder('source'), self.folder('aof')
        refused = self.root / 'refused'
        for folder, words, text in ((sealed, (), 'is sealed; name its key file with --seal-key-file'),
                                    (sealed, ('--seal-key-file', other), 'is sealed with another key'),
                                    (plain, cl.SEAL, 'is not sealed, so it takes no --seal-key-file')):
            before = {path.name: path.read_bytes() for path in folder.iterdir()}
            with mock.patch.object(cl, 'SEAL', words):
                for command in (('status',), ('verify',), ('restore', refused)):
                    self.answers(cl.CORRUPT, '%s %s' % (folder, text), folder, *command)
                self.answers(cl.CORRUPT, '%s %s' % (folder, text), source, 'ship', folder, '--aof-dir', aof)
            self.assertFalse(refused.exists())
            (folder / cf.SHIP_LOCK).unlink()
            self.assertEqual({path.name: path.read_bytes() for path in folder.iterdir()}, before)

    def test_a_damaged_sealed_manifest_is_refused(self):
        seal_copies(self)
        folder, _ = self.sample()
        path = folder / cf.SHIP_MANIFEST
        whole = path.read_bytes()
        cases = [(at, ': Corrupt') for at in (8, 9, 30, 58, 70, len(whole) - 1)] + [(10, ' is sealed with another key')]
        damaged = [(whole[:at] + bytes([whole[at] ^ 1]) + whole[at + 1:], text) for at, text in cases]
        damaged += [(data, ': Corrupt') for data in (b'', whole[:5], whole[:50], whole[:-1], whole + b'x', cf.stored('log', cf.manifest_text([])))]
        for data, text in damaged:
            path.write_bytes(data)
            for command in ('status', 'verify'):
                self.answers(cl.CORRUPT, '%s%s' % (folder, text), folder, command)
        path.write_bytes(whole)
        check_tool(self, folder)

    def test_a_key_file_follows_the_rules_of_the_server(self):
        folder, _ = self.sample()
        text = 'ab' * 32
        cases = [('absent', None, 0, 'cannot be opened: ENOENT'), ('short', text[1:], 0o600, 'must hold exactly 64 hexadecimal characters'),
                 ('long', text + '\n\n', 0o600, 'must hold exactly 64 hexadecimal characters'),
                 ('open', text, 0o640, 'can be read or written by its group or by other users'), ('target', None, 0, 'is not a regular file')]
        for name, data, mode, words in cases:
            path = self.root / name
            if data:
                path.write_text(data)
                path.chmod(mode)
            for command in (('status',), ('verify',), ('restore', self.root / 'refused'), ('ship', folder, '--aof-dir', folder)):
                with mock.patch.object(cl, 'SEAL', ('--seal-key-file', path)):
                    got = cl.reader(folder, *command)
                self.assertEqual((got.returncode, got.stdout), (cl.CORRUPT, b''), words)
                self.assertTrue(got.stderr.decode().startswith('%s %s' % (path, words)), got.stderr)
                self.assertNotIn(text[1:], got.stderr.decode())
        self.assertFalse((self.root / 'refused').exists())

    def test_wrong_arguments_print_the_usage(self):
        folder, _ = self.sample()
        out = self.root / 'out'
        cases = [('ship',), ('ship', folder), ('ship', folder, '--aof-dir'), ('ship', folder, '--aof-dir', folder, '--other', 1),
                 ('ship', folder, '--aof-dir', folder, '--poll-ms', 'x'), ('ship', folder, '--aof-dir', folder, '--poll-ms', 0),
                 ('ship', folder, '--aof-dir', folder, '--retain-bytes', '-1'),
                 ('restore',), ('restore', out, '--epoch', EPOCH.hex()), ('restore', out, '--position', 1), ('restore', out, '--position'),
                 ('restore', out, '--other', 1), ('status', 1), ('verify', 1), ('status', '--seal-key-file'), ('verify', '--other', folder)]
        for arguments in cases:
            got = cl.reader(folder, *arguments)
            self.assertEqual(got.returncode, cl.USAGE, arguments)
            self.assertTrue(got.stderr.startswith(b'usage: eski-change-log DIRECTORY first\n'), arguments)
        self.assertFalse(out.exists())


for _mode in ('',) + cl.CARRIED:
    _name = _mode or 'plain'
    setattr(ShipRestore, 'test_every_%s_position_restores_from_its_target' % _name, cl.mode_test('check_mode', _mode))
    setattr(Epochs, 'test_a_%s_target_follows_a_restarted_primary' % _name, cl.mode_test('check_mode', _mode))


def main():
    if '--sealed' in sys.argv:
        sys.argv.remove('--sealed')
        folder = tempfile.mkdtemp(prefix='eski-copy-key-')
        atexit.register(shutil.rmtree, folder, True)
        use_key(Path(folder))
    cl.main()


if __name__ == '__main__':
    main()
