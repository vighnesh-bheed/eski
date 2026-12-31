import argparse
import contextlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'tools'))
import release

REVISION = 'a' * 40


class CandidateTests(unittest.TestCase):
    def setUp(self):
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        self.folder = Path(holder.name)
        self.versions = release.versions()
        binary, licence, notices = b'program', b'licence', b'notices'
        self.info = {'binary_sha256': release.digest(binary), 'license_sha256': release.digest(licence),
                     'notices_sha256': release.digest(notices), 'lua_version': '5.1.5', 'odin_release': 'dev'}
        self.info.update({f'package.{name}': '1' for name in ('libc6', 'libssl3t64', 'libunwind8', 'liblzma5')})
        record = ''.join(f'{name}={value}\n' for name, value in self.info.items()).encode()
        self.engine = {'bin/eski': binary, 'LICENSE': licence, 'THIRD_PARTY_NOTICES.md': notices, 'ODIN-LICENSE': b'odin',
                       'build-info.txt': record, 'INSTALL.txt': b'install'}
        self.wheels = {}
        self.write()

    def write(self):
        for part, names in release.expected_files(self.versions).items():
            for name in names:
                members = self.engine if part == 'engine' else {'LICENSE': b'licence', 'code': name.encode(), **self.wheels}
                if name.endswith('.whl'):
                    with zipfile.ZipFile(self.folder / name, 'w') as archive:
                        for member, data in members.items():
                            archive.writestr(member, data)
                else:
                    packed = release.pack({f'top/{member}': (data, 0o644) for member, data in members.items()}, 0)
                    (self.folder / name).write_bytes(packed)
        self.record()

    def record(self):
        files = release.listing(self.folder)
        candidate = {'revision': REVISION, 'versions': self.versions, 'files': files,
                     'engine': {'build': self.info, 'binary_sha256': self.info['binary_sha256']}}
        (self.folder / 'candidate.json').write_text(json.dumps(candidate))
        (self.folder / 'sbom.spdx.json').write_text(json.dumps(release.inventory(self.info, self.versions, files, 0, REVISION)))
        self.seal()

    def seal(self):
        names = sorted(path.name for path in self.folder.iterdir() if path.name != 'SHA256SUMS')
        lines = [f'{release.digest((self.folder / name).read_bytes())}  {name}\n' for name in names]
        (self.folder / 'SHA256SUMS').write_text(''.join(lines))

    def verify(self, revision=None):
        with contextlib.redirect_stdout(io.StringIO()):
            release.verify(argparse.Namespace(folder=self.folder, revision=revision))

    def refused(self, text, revision=None):
        with self.assertRaisesRegex(release.ReleaseError, text):
            self.verify(revision)

    def test_a_whole_candidate_passes(self):
        self.verify()
        self.verify(REVISION)

    def test_another_revision_is_refused(self):
        self.refused('another revision', 'b' * 40)

    def test_a_changed_package_is_refused(self):
        name = release.expected_files(self.versions)['rust'][0]
        (self.folder / name).write_bytes(b'other')
        self.refused('does not match its checksum')
        self.seal()
        self.refused('records other files')

    def test_extra_and_missing_files_are_refused(self):
        (self.folder / 'extra').write_text('x')
        self.refused('lists other files')
        (self.folder / 'extra').unlink()
        (self.folder / release.expected_files(self.versions)['mcp'][0]).unlink()
        candidate = json.loads((self.folder / 'candidate.json').read_text())
        candidate['files'] = release.listing(self.folder)
        (self.folder / 'candidate.json').write_text(json.dumps(candidate))
        self.seal()
        self.refused('a package is missing')

    def test_another_engine_binary_is_refused(self):
        self.engine['bin/eski'] = b'other program'
        self.write()
        self.refused('not the one its build record names')

    def test_unexpected_engine_files_are_refused(self):
        self.engine['notes.txt'] = b'x'
        self.write()
        self.refused('other files than expected')

    def test_hidden_unlisted_and_unsafe_paths_are_refused(self):
        for name in ('.env', '.notes/plan', 'notes.md', '../outside'):
            self.wheels = {name: b'x'}
            self.write()
            self.refused('holds')

    def test_a_package_without_a_licence_is_refused(self):
        name = release.expected_files(self.versions)['typescript'][0]
        (self.folder / name).write_bytes(release.pack({'top/code': (b'x', 0o644)}, 0))
        self.record()
        self.refused('holds no licence')

    def test_packing_is_repeatable(self):
        entries = {'b': (b'2', 0o644), 'a': (b'1', 0o755)}
        self.assertEqual(release.pack(entries, 5), release.pack(dict(reversed(entries.items())), 5))


if __name__ == '__main__':
    unittest.main()
