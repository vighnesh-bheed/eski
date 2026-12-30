from pathlib import Path
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/compatibility'))
import change_log as cl
import change_log_files as cf
import labelled_files as lf
import scoped_log as sl

EPOCH = cl.EPOCH
OTHER = cl.OTHER
FILES = {'appendonly.aof.1.base.rdb', 'appendonly.aof.1.incr.aof', cl.MANIFEST}
NAMES = b'label-levels "U,TOP SECRET"\nlabel-compartments "A"\nlabel-trust-levels "WEB"\nowners yes\n'

setUpModule = cl.setUpModule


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
                     cl.READER, folder, 'restore', out, *options]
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
                for position in needed:
                    self.refused(cl.CORRUPT, '%s: %s' % (path.name, text), folder, *self.at(position))
                for position in {1, 2, 3, 4, 7, 8, 9, 10} - set(range(needed[0], needed[-1] + 1)):
                    out = self.root / ('%s-%d-%s-%d' % (entry.kind, entry.first, 'gone' if damage is None else len(damage), position))
                    self.answers(0, '', folder, 'restore', out, *self.at(position))
                    shutil.rmtree(out)
            cf.put_file(path, whole + b'an unlisted tail')
            self.answers(0, '', folder, 'restore', self.root / 'with-tail', *self.at(needed[-1]))
            shutil.rmtree(self.root / 'with-tail')
            cf.put_file(path, whole)
        section = target.sections[0]
        moved = section.entries[0]._replace(first=2, last=2)
        cf.put_file(folder / cf.object_name(EPOCH, moved), data['snapshot', 1])
        target.sections = [section._replace(entries=[section.entries[1], moved] + section.entries[2:])]
        target.store()
        self.refused(cl.CORRUPT, '%s: Corrupt' % cf.object_name(EPOCH, moved), folder, *self.at(2))

    def test_a_damaged_manifest_is_refused(self):
        folder, _ = self.sample()
        path = folder / cf.SHIP_MANIFEST
        whole = path.read_bytes()
        cases = [(b'', 'Corrupt'), (whole[:-1], 'Corrupt'), (whole + b'\n', 'Corrupt'), (whole.replace(b'state open', b'state lost'), 'Corrupt'),
                 (whole.replace(b'eski-ship 1', b'eski-ship 2'), 'Unsupported')]
        for data, text in cases:
            path.write_bytes(data)
            self.refused(cl.UNSUPPORTED if text == 'Unsupported' else cl.CORRUPT, '%s: %s' % (folder, text), folder)
        path.write_bytes(cf.manifest_text([]))
        self.refused(cl.CORRUPT, '%s holds no snapshot yet' % folder, folder)
        path.chmod(0o644)
        self.refused(cl.CORRUPT, '%s: Invalid' % folder, folder)
        path.unlink()
        self.refused(cl.CORRUPT, '%s: Missing' % folder, folder)
        folder.chmod(0o750)
        self.refused(cl.CORRUPT, '%s: Invalid' % folder, folder)

    def test_wrong_arguments_print_the_usage(self):
        folder, _ = self.sample()
        out = self.root / 'out'
        cases = [('restore',), ('restore', out, '--epoch', EPOCH.hex()), ('restore', out, '--position', 1), ('restore', out, '--position'),
                 ('restore', out, '--other', 1)]
        for arguments in cases:
            got = cl.reader(folder, *arguments)
            self.assertEqual(got.returncode, cl.USAGE, arguments)
            self.assertTrue(got.stderr.startswith(b'usage: eski-change-log DIRECTORY first\n'), arguments)
        self.assertFalse(out.exists())


if __name__ == '__main__':
    cl.main()
