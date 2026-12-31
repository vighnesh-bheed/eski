import argparse
import datetime
import gzip
import hashlib
import io
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tomllib
import zipfile

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
SOURCE = 'https://github.com/vighnesh-bheed/eski'
GO_MODULE = 'github.com/vighnesh-bheed/eski/sdk/go'
RECORDS = ('SHA256SUMS', 'candidate.json', 'sbom.spdx.json')
HIDDEN = ('.cargo_vcs_info.json', '.gitignore')
PAGES = ('README.md', 'THIRD_PARTY_NOTICES.md')
INSTALL = '''Eski {version} for Linux on x86-64

bin/eski is a dynamically linked program. It needs glibc 2.38 or newer, OpenSSL 3, libunwind 8 and liblzma 5.

Ubuntu 24.04: apt install libssl3t64 libunwind8 liblzma5
Debian 13:    apt install libssl3t64 libunwind8 liblzma5
Fedora:       dnf install 'libssl.so.3()(64bit)' 'libunwind.so.8()(64bit)' 'liblzma.so.5()(64bit)'

Start a local server with a data folder of its own:

    mkdir -p data
    ./bin/eski --bind 127.0.0.1 --port 6399 --dir data --appendonly yes

The server has no password until you set one. Keep it on 127.0.0.1 or configure logins first.
Documentation: {source}
'''


class ReleaseError(Exception):
    pass


def need(condition, message):
    if not condition:
        raise ReleaseError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def found(pattern, path):
    match = re.search(pattern, (ROOT / path).read_text(), re.M)
    need(match, f'{path} holds no version')
    return match[1]


def versions():
    return {
        'engine': found(r'^VERSION :: "([^"]+)"', 'src/main.odin'),
        'python': found(r'^__version__ = "([^"]+)"', 'sdk/python/src/eski/__init__.py'),
        'typescript': json.loads((ROOT / 'sdk/typescript/package.json').read_text())['version'],
        'rust': tomllib.loads((ROOT / 'sdk/rust/Cargo.toml').read_text())['package']['version'],
        'mcp': found(r'^__version__ = "([^"]+)"', 'integrations/mcp/src/eski_mcp/__init__.py'),
    }


def expected_files(version):
    return {
        'engine': [f'eski-{version["engine"]}-linux-amd64.tar.gz'],
        'python': [f'eski-{version["python"]}-py3-none-any.whl', f'eski-{version["python"]}.tar.gz'],
        'typescript': [f'eski-{version["typescript"]}.tgz'],
        'rust': [f'eski-{version["rust"]}.crate'],
        'mcp': [f'eski_mcp-{version["mcp"]}-py3-none-any.whl', f'eski_mcp-{version["mcp"]}.tar.gz'],
    }


def git(*words):
    return subprocess.run(['git', '-C', str(ROOT), *words], check=True, capture_output=True, text=True).stdout.strip()


def facts(text):
    return dict(line.split('=', 1) for line in text.splitlines() if '=' in line)


def pack(entries, stamp):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode='w', format=tarfile.PAX_FORMAT) as archive:
        for name, (data, mode) in sorted(entries.items()):
            entry = tarfile.TarInfo(name)
            entry.size, entry.mode, entry.mtime = len(data), mode, stamp
            archive.addfile(entry, io.BytesIO(data))
    return gzip.compress(raw.getvalue(), 9, mtime=0)


def engine(arguments):
    image = json.loads(arguments.manifest.read_text())['image_id']
    version = versions()['engine']
    holder = subprocess.run(['docker', 'create', image], check=True, capture_output=True, text=True).stdout.strip()
    try:
        def take(path):
            stream = subprocess.run(['docker', 'cp', f'{holder}:{path}', '-'], check=True, capture_output=True).stdout
            with tarfile.open(fileobj=io.BytesIO(stream)) as archive:
                return archive.extractfile(archive.next()).read()
        entries = {'bin/eski': (take('/usr/local/bin/eski'), 0o755)}
        for name in ('LICENSE', 'THIRD_PARTY_NOTICES.md', 'ODIN-LICENSE', 'build-info.txt'):
            entries[name] = (take(f'/usr/share/doc/eski/{name}'), 0o644)
    finally:
        subprocess.run(['docker', 'rm', holder], check=True, capture_output=True)
    entries['INSTALL.txt'] = (INSTALL.format(version=version, source=SOURCE).encode(), 0o644)
    folder = f'eski-{version}-linux-amd64'
    arguments.output.mkdir(parents=True, exist_ok=True)
    target = arguments.output / f'{folder}.tar.gz'
    target.write_bytes(pack({f'{folder}/{name}': entry for name, entry in entries.items()}, int(git('log', '-1', '--format=%ct'))))
    print(f'{digest(target.read_bytes())}  {target.name}')


def engine_facts(path):
    with tarfile.open(path) as archive:
        members = {member.name.split('/', 1)[1]: archive.extractfile(member).read() for member in archive if member.isfile()}
    need(set(members) == {'bin/eski', 'LICENSE', 'THIRD_PARTY_NOTICES.md', 'ODIN-LICENSE', 'build-info.txt', 'INSTALL.txt'},
         f'{path.name} holds other files than expected')
    info = facts(members['build-info.txt'].decode())
    need(info['binary_sha256'] == digest(members['bin/eski']), 'the engine binary is not the one its build record names')
    need(info['license_sha256'] == digest(members['LICENSE']), 'the licence is not the one the build record names')
    need(info['notices_sha256'] == digest(members['THIRD_PARTY_NOTICES.md']), 'the notices are not the ones the build record names')
    return info


def package(name, version, licence, purl, **extra):
    identifier = 'SPDXRef-' + re.sub(r'[^A-Za-z0-9.-]', '-', f'{purl.split("/")[0].removeprefix("pkg:")}-{name}-{version}')
    return {'SPDXID': identifier, 'name': name, 'versionInfo': version, 'downloadLocation': 'NOASSERTION', 'filesAnalyzed': False,
            'licenseConcluded': 'NOASSERTION', 'licenseDeclared': licence, 'copyrightText': 'NOASSERTION',
            'externalRefs': [{'referenceCategory': 'PACKAGE-MANAGER', 'referenceType': 'purl', 'referenceLocator': purl}], **extra}


def inventory(info, version, files, stamp, revision):
    def own(part, purl):
        sums = [{'algorithm': 'SHA256', 'checksumValue': files[name]['sha256']} for name in expected_files(version)[part]]
        return package(f'eski-{part}', version[part], 'Apache-2.0', purl, checksums=sums[:1], downloadLocation=SOURCE)

    def debian(name, licence):
        return package(name, info[f'package.{name}'], licence, f'pkg:deb/ubuntu/{name}@{info[f"package.{name}"]}?arch=amd64')
    lock = json.loads((ROOT / 'sdk/typescript/package-lock.json').read_text())['packages']
    crates = tomllib.loads((ROOT / 'sdk/rust/Cargo.lock').read_text())['package']
    modules = re.findall(r'^\s*(?:require )?([\w./-]+\.[\w./-]+) (v[\w.+-]+)', (ROOT / 'sdk/go/go.mod').read_text(), re.M)

    def python(path):
        listed = tomllib.loads((ROOT / path / 'pyproject.toml').read_text())['project']['dependencies']
        split = [re.match(r'([A-Za-z0-9_-]+)(.*)', item).groups() for item in listed]
        return [package(name, limits, 'NOASSERTION', f'pkg:pypi/{name}') for name, limits in split if name != 'eski']
    parts = {
        'engine': (own('engine', f'pkg:github/vighnesh-bheed/eski@{revision}'), [
            package('lua', info['lua_version'], 'MIT', f'pkg:generic/lua@{info["lua_version"]}'),
            package('odin', info['odin_release'], 'Zlib', f'pkg:github/odin-lang/Odin@{info["odin_release"]}'),
            debian('libc6', 'LGPL-2.1-or-later'), debian('libssl3t64', 'Apache-2.0'), debian('libunwind8', 'MIT'),
            debian('liblzma5', '0BSD')]),
        'python': (own('python', f'pkg:pypi/eski@{version["python"]}'), python('sdk/python')),
        'mcp': (own('mcp', f'pkg:pypi/eski-mcp@{version["mcp"]}'), python('integrations/mcp')),
        'typescript': (own('typescript', f'pkg:npm/eski@{version["typescript"]}'), [
            package(name.removeprefix('node_modules/'), item['version'], item.get('license', 'NOASSERTION'),
                    f'pkg:npm/{name.removeprefix("node_modules/").replace("@", "%40")}@{item["version"]}')
            for name, item in lock.items() if name and not item.get('dev')]),
        'rust': (own('rust', f'pkg:cargo/eski@{version["rust"]}'), [
            package(item['name'], item['version'], 'NOASSERTION', f'pkg:cargo/{item["name"]}@{item["version"]}')
            for item in crates if item['name'] != 'eski']),
        'go': (package('eski-go', revision[:12], 'Apache-2.0', f'pkg:golang/{GO_MODULE}@{revision[:12]}', downloadLocation=SOURCE), [
            package(name, number, 'NOASSERTION', f'pkg:golang/{name}@{number}') for name, number in modules]),
    }
    packages, relations = {}, []
    for main, needed in parts.values():
        packages[main['SPDXID']] = main
        relations.append({'spdxElementId': 'SPDXRef-DOCUMENT', 'relationshipType': 'DESCRIBES', 'relatedSpdxElement': main['SPDXID']})
        for item in needed:
            packages[item['SPDXID']] = item
            relations.append({'spdxElementId': main['SPDXID'], 'relationshipType': 'DEPENDS_ON', 'relatedSpdxElement': item['SPDXID']})
    created = datetime.datetime.fromtimestamp(stamp, datetime.UTC).strftime('%Y-%m-%dT%H:%M:%SZ')
    return {'spdxVersion': 'SPDX-2.3', 'dataLicense': 'CC0-1.0', 'SPDXID': 'SPDXRef-DOCUMENT', 'name': f'eski-{version["engine"]}',
            'documentNamespace': f'{SOURCE}/sbom/{revision}', 'creationInfo': {'created': created, 'creators': ['Tool: eski-release']},
            'packages': [packages[name] for name in sorted(packages)], 'relationships': relations}


def listing(folder):
    return {path.name: {'sha256': digest(path.read_bytes()), 'size': path.stat().st_size}
            for path in sorted(folder.iterdir()) if path.name not in RECORDS}


def collect(arguments):
    folder, version, image = arguments.folder, versions(), json.loads(arguments.manifest.read_text())
    need(not git('status', '--porcelain'), 'the checkout has changes that are not committed')
    revision, stamp = git('rev-parse', 'HEAD'), int(git('log', '-1', '--format=%ct'))
    files = listing(folder)
    wanted = sorted(name for names in expected_files(version).values() for name in names)
    need(sorted(files) == wanted, f'the folder holds {sorted(files)}, expected {wanted}')
    info = engine_facts(folder / expected_files(version)['engine'][0])
    need(info['binary_sha256'] == image['binary']['sha256'], 'the archive and the image hold different engine binaries')
    source = subprocess.run(['bash', str(ROOT / 'tools/source_digest.sh')], check=True, capture_output=True, text=True).stdout.strip()
    need(info['source_sha256'] == source, 'the engine was not built from the sources of this checkout')
    candidate = {
        'format': 1, 'revision': revision, 'versions': version,
        'engine': {'source_sha256': source, 'binary_sha256': info['binary_sha256'], 'image_id': image['image_id'],
                   'image_size_bytes': image['image_size_bytes'], 'build': info},
        'go': {'module': GO_MODULE, 'tag': f'sdk/go/v{version["engine"]}'}, 'files': files}
    records = {'candidate.json': candidate, 'sbom.spdx.json': inventory(info, version, files, stamp, revision)}
    for name, record in records.items():
        (folder / name).write_text(json.dumps(record, indent=1, sort_keys=True) + '\n')
    names = sorted([*files, *records])
    (folder / 'SHA256SUMS').write_text(''.join(f'{digest((folder / name).read_bytes())}  {name}\n' for name in names))
    print(f'candidate {revision} with {len(files)} packages')


def contents(path):
    if path.suffix == '.whl':
        with zipfile.ZipFile(path) as archive:
            return {name: archive.read(name) for name in archive.namelist()}
    with tarfile.open(path) as archive:
        members = list(archive)
        need(all(member.isfile() or member.isdir() for member in members), f'{path.name} holds links or devices')
        return {member.name: archive.extractfile(member).read() for member in members if member.isfile()}


def verify(arguments):
    folder = arguments.folder
    sums = dict(reversed(line.split('  ', 1)) for line in (folder / 'SHA256SUMS').read_text().splitlines())
    present = {path.name for path in folder.iterdir()} - {'SHA256SUMS'}
    need(set(sums) == present, f'SHA256SUMS lists other files than the folder holds: {sorted(set(sums) ^ present)}')
    for name, value in sums.items():
        need(digest((folder / name).read_bytes()) == value, f'{name} does not match its checksum')
    candidate = json.loads((folder / 'candidate.json').read_text())
    need(candidate['files'] == listing(folder), 'candidate.json records other files than the folder holds')
    need(arguments.revision in (None, candidate['revision']), 'the candidate was built from another revision')
    version = candidate['versions']
    need(sorted(candidate['files']) == sorted(name for names in expected_files(version).values() for name in names), 'a package is missing')
    info = engine_facts(folder / expected_files(version)['engine'][0])
    need(info == candidate['engine']['build'] and info['binary_sha256'] == candidate['engine']['binary_sha256'], 'the engine record differs')
    for name in candidate['files']:
        members = contents(folder / name)
        for member in members:
            parts = Path(member).parts
            hidden = [part for part in parts if part.startswith('.') and part not in HIDDEN]
            page = member.lower().endswith('.md') and parts[-1] not in PAGES
            need(not member.startswith('/') and not hidden and not page, f'{name} holds {member}')
        need(any(Path(member).name == 'LICENSE' for member in members), f'{name} holds no licence')
    described = json.loads((folder / 'sbom.spdx.json').read_text())
    need(described['documentNamespace'].endswith(candidate['revision']), 'the inventory belongs to another revision')
    known = {item['SPDXID'] for item in described['packages']} | {'SPDXRef-DOCUMENT'}
    need(all({item['spdxElementId'], item['relatedSpdxElement']} <= known for item in described['relationships']), 'the inventory is incomplete')
    print(f'verified {len(candidate["files"])} packages of {candidate["revision"]}')


def show(arguments):
    print(json.dumps(versions(), sort_keys=True))


def main():
    parser = argparse.ArgumentParser(description='Package the engine, record a release candidate and verify one.')
    commands = parser.add_subparsers(dest='command', required=True)
    command = commands.add_parser('engine', help='make the Linux archive from a built image')
    command.add_argument('--manifest', type=Path, default=ROOT / 'bench/image.json')
    command.add_argument('--output', type=Path, required=True)
    command.set_defaults(action=engine)
    command = commands.add_parser('collect', help='record the packages in a folder as one candidate')
    command.add_argument('--manifest', type=Path, default=ROOT / 'bench/image.json')
    command.add_argument('folder', type=Path)
    command.set_defaults(action=collect)
    command = commands.add_parser('verify', help='check a candidate folder against its records')
    command.add_argument('--revision')
    command.add_argument('folder', type=Path)
    command.set_defaults(action=verify)
    commands.add_parser('versions', help='print the version of every package').set_defaults(action=show)
    arguments = parser.parse_args()
    try:
        arguments.action(arguments)
    except ReleaseError as error:
        print(f'release.py: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
