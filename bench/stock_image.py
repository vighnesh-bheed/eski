import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import time
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SCHEMA = 'eski-baseline-image-v2'
TAG = 'eski-baseline:local'
LIBRARY_DIR = '/usr/lib/eski'
BINARY = '/usr/local/bin/eski'
LDD_LINE = re.compile(r'^\s*(?:(\S+)\s+=>\s+)?(/\S+)\s+\(0x[0-9a-f]+\)\s*$')
DOCKERFILE = '''FROM scratch
COPY rootfs/ /
ENV LD_LIBRARY_PATH={libraries}
WORKDIR /data
USER 10001:10001
EXPOSE 6399
STOPSIGNAL SIGTERM
ENTRYPOINT ["{binary}"]
'''
DIFFERS = ('The image is an empty image that holds the qualified native release binary byte for byte and the shared libraries and loader it '
           'links on this host, copied from this host, so the eski-docker row runs the same machine code as the native row and differs from '
           'it only by the container: its cgroup with the same CPU set, memory and swap cap as the competitors, its namespaces, host '
           'networking, and the kernel memory peak of the container as its memory figure.')


CANDIDATE_DIFFERS = ('The image is the one of the release candidate, loaded from its archive and not built here. The binary the run qualified was '
                     'copied out of this image, so the correctness checks, a native row and the container row run the same machine code.')
EARLIER_DIFFERS = ('The image holds the engine of an earlier commit, compiled by tools/earlier_engine.sh with the compiler, the flags and the libraries of '
                   'the present Dockerfile, so it differs from the present engine by its sources alone.')
IMAGE_ID = re.compile(r'sha256:[0-9a-f]{64}')


def sha(path):
    value = hashlib.sha256()
    with open(path, 'rb') as handle:
        for block in iter(lambda: handle.read(1 << 20), b''):
            value.update(block)
    return value.hexdigest()


def usable(path):
    try:
        result = json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None, 'the image step left no readable result at %s' % path
    image = result.get('image_id') if isinstance(result, dict) else None
    if result.get('exit_code') != 0 or not isinstance(image, str) or not re.fullmatch(r'sha256:[0-9a-f]{64}', image):
        return None, 'the image step gave no image: %s' % (result.get('error') or result.get('note') or 'no image id')
    if result.get('same_binary') is not True:
        return None, 'the image does not hold the qualified native binary'
    return result, None


def archive_ids(path):
    with tarfile.open(path) as archive:
        index = json.loads(archive.extractfile('index.json').read())
        manifest = json.loads(archive.extractfile('manifest.json').read())
    found = [row['digest'] for row in index['manifests']] + ['sha256:' + Path(row['Config']).stem for row in manifest]
    if not found or not all(IMAGE_ID.fullmatch(value) for value in found):
        raise ValueError('%s names no image' % path)
    return found


def source_digest():
    return subprocess.run(['bash', str(ROOT / 'tools/source_digest.sh')], capture_output=True, text=True, check=True, timeout=60).stdout.strip()


def exported(folder):
    folder = Path(folder).resolve()
    image = json.loads((folder / 'image/image.json').read_text())
    archive = folder / 'image' / Path(image['archive']['path']).name
    if sha(archive) != image['archive']['sha256']:
        raise ValueError('%s differs from the hash its record names' % archive.name)
    ids = archive_ids(archive)
    if image['image_id'] not in ids:
        raise ValueError('the archive %s holds another image than %s' % (archive.name, image['image_id']))
    return dict(path=str(folder), revision=image['source_revision'], source_sha256=image['source_sha256'], image_id=image['image_id'], image_ids=ids,
                binary_sha256=image['binary']['sha256'], version=image['binary']['version'], archive=str(archive),
                archive_sha256=image['archive']['sha256'], build=image['build'], image_size_bytes=image['image_size_bytes'])


def candidate(folder):
    folder = Path(folder).resolve()
    release = json.loads((folder / 'packages/candidate.json').read_text())
    for line in (folder / 'packages/SHA256SUMS').read_text().splitlines():
        value, name = line.split()
        if sha(folder / 'packages' / Path(name).name) != value:
            raise ValueError('%s differs from the checksums of the candidate' % name)
    record = exported(folder)
    engine = release['engine']
    checks = (('image', record['image_id'], engine['image_id']), ('binary', record['binary_sha256'], engine['binary_sha256']),
              ('source digest', record['source_sha256'], engine['source_sha256']), ('commit', record['revision'], release['revision']))
    for name, one, other in checks:
        if one != other:
            raise ValueError('the records of the candidate name two values for its %s: %s and %s' % (name, one, other))
    here = source_digest()
    if here != record['source_sha256']:
        raise ValueError('the engine sources of this checkout (%s) are not those of the candidate (%s)' % (here, record['source_sha256']))
    return record


def local_image(ids):
    for value in ids:
        done = subprocess.run(['docker', 'image', 'inspect', '--format', '{{.Id}}', value], capture_output=True, text=True, timeout=60)
        if done.returncode == 0 and done.stdout.strip() in ids:
            return done.stdout.strip()
    return None


def copy_binary(image, target):
    held = subprocess.run(['docker', 'create', image], capture_output=True, text=True, timeout=60)
    if held.returncode:
        raise ValueError('docker create failed: %s' % held.stderr.strip()[-300:])
    container = held.stdout.strip()
    try:
        copied = subprocess.run(['docker', 'cp', '%s:%s' % (container, BINARY), str(target)], capture_output=True, text=True, timeout=60)
    finally:
        subprocess.run(['docker', 'rm', container], capture_output=True, timeout=60)
    if copied.returncode:
        raise ValueError('cannot copy the binary out of the image: %s' % copied.stderr.strip()[-300:])
    return sha(target)


def loaded(record):
    image = local_image(record['image_ids'])
    if image is None:
        done = subprocess.run(['docker', 'load', '--input', record['archive']], capture_output=True, text=True, timeout=600)
        image = local_image(record['image_ids']) if done.returncode == 0 else None
        if image is None:
            raise ValueError('docker load gave no image of the archive: %s' % (done.stderr or done.stdout).strip()[-300:])
    return image


def extract(record, target):
    image = loaded(record)
    got = copy_binary(image, target)
    if got != record['binary_sha256']:
        raise ValueError('the image holds the binary %s and its record names %s' % (got, record['binary_sha256']))
    version = subprocess.run([str(target), '-v'], capture_output=True, text=True, timeout=30).stdout.strip()
    if version != record['version']:
        raise ValueError('the binary prints %r on this host instead of %r' % (version, record['version']))
    print('%s %s from image %s, commit %s' % (got, target, image, record['revision']))


def libraries(binary):
    done = subprocess.run(['ldd', str(binary)], capture_output=True, text=True, timeout=60)
    if done.returncode:
        raise ValueError('ldd %s failed: %s' % (binary, (done.stderr or done.stdout).strip()[-300:]))
    found, loader = [], None
    for line in done.stdout.splitlines():
        match = LDD_LINE.match(line)
        if not match:
            continue
        name, path = match[1], match[2]
        if name is None:
            loader = path
        else:
            found.append(dict(name=name, path=path))
    if loader is None:
        raise ValueError('ldd names no program interpreter for %s' % binary)
    return found, loader


def context(out, binary, version):
    found, loader = libraries(binary)
    root = out / 'context' / 'rootfs'
    target = root / BINARY.lstrip('/')
    target.parent.mkdir(parents=True)
    shutil.copyfile(binary, target)
    target.chmod(0o755)
    rows = []
    for row in found:
        source = Path(os.path.realpath(row['path']))
        placed = root / LIBRARY_DIR.lstrip('/') / row['name']
        placed.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, placed)
        placed.chmod(0o644)
        rows.append(dict(name=row['name'], host_path=row['path'], resolved=str(source), sha256=sha(placed)))
    placed = root / loader.lstrip('/')
    placed.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(os.path.realpath(loader), placed)
    placed.chmod(0o755)
    rows.append(dict(name='loader', host_path=loader, resolved=os.path.realpath(loader), sha256=sha(placed)))
    (root / 'data').mkdir()
    (root / 'data').chmod(0o1777)
    info = root / 'usr/share/doc/eski/build-info.txt'
    info.parent.mkdir(parents=True)
    lines = ['name=eski', 'version=%s' % version, 'binary_path=%s' % BINARY, 'binary_sha256=%s' % sha(target), 'image_kind=native-binary']
    lines += ['library.%s=%s' % (row['name'], row['sha256']) for row in rows]
    info.write_text('\n'.join(lines) + '\n')
    (out / 'context' / 'Dockerfile').write_text(DOCKERFILE.format(libraries=LIBRARY_DIR, binary=BINARY))
    return rows


def finish(result, out, version):
    image = result['image_id']
    probe = subprocess.run(['docker', 'run', '--pull=never', '--rm', '--network', 'none', image, '-v'], capture_output=True, text=True, timeout=60)
    result['image_version'] = probe.stdout.strip()
    if probe.returncode or result['image_version'] != version:
        result['error'] = 'the image prints %r, the native binary %r' % (result['image_version'], version)
        return 1
    result['image_binary_sha256'] = copy_binary(image, out / 'eski-image-binary')
    (out / 'eski-image-binary').unlink()
    result['same_binary'] = result['image_binary_sha256'] == result['native_sha256']
    valid = bool(IMAGE_ID.fullmatch(image)) and result['same_binary']
    result['exit_code'] = 0 if valid else 1
    if not valid:
        result['error'] = 'the image id is malformed or the image holds another binary than the native one'
    return result['exit_code']


def main():
    parser = argparse.ArgumentParser(description='Prepare the container image of the measured server. With --candidate it is the image of a release candidate, checked against its records. Without, build it: an empty image that holds the qualified native '
                                     'release binary and the libraries it links on this host, so the eski-docker row measures the container alone; '
                                     'the build pulls and compiles nothing.')
    parser.add_argument('--out', type=Path, help='new directory for the build context, the logs and the result')
    parser.add_argument('--eski', type=Path, help='the native release binary the run qualified')
    parser.add_argument('--tag', default=TAG)
    parser.add_argument('--profile', choices=('full', 'rehearsal'))
    parser.add_argument('--candidate', type=Path, help='directory written by tools/candidate.sh; its image is checked and used, and nothing is built')
    parser.add_argument('--earlier', type=Path, help='directory written by tools/earlier_engine.sh; its image is checked and used, and its binary is '
                        'copied to eski in the output directory')
    parser.add_argument('--extract', type=Path, help='only check the candidate and copy its binary to this file')
    args = parser.parse_args()
    if args.extract:
        if args.candidate is None:
            parser.error('--extract needs --candidate')
        try:
            extract(candidate(args.candidate), args.extract)
        except (OSError, ValueError, KeyError, TypeError, tarfile.TarError, subprocess.SubprocessError) as error:
            print('stock_image.py: %s' % error, file=sys.stderr)
            return 1
        return 0
    if args.out is None or args.profile is None or (args.eski is None) == (args.earlier is None):
        parser.error('--out, --profile and one of --eski and --earlier are required')
    out = args.out.resolve()
    out.mkdir(parents=True)
    if args.earlier:
        args.eski = out / 'eski'
    result = dict(schema=SCHEMA, tag=args.tag, exit_code=1, native_binary=str(args.eski), started_at=time.time(), differs=DIFFERS,
                  profile=args.profile)
    try:
        if args.earlier:
            result['earlier'] = exported(args.earlier)
            extract(result['earlier'], args.eski)
        result['native_sha256'] = sha(args.eski)
        version = subprocess.run([str(args.eski), '-v'], capture_output=True, text=True, timeout=30).stdout.strip()
        result['native_version'] = version
        if args.candidate or args.earlier:
            if args.candidate:
                result['candidate'] = candidate(args.candidate)
            result.update(tag=None, differs=EARLIER_DIFFERS if args.earlier else CANDIDATE_DIFFERS, image_id=loaded(result.get('candidate') or result['earlier']))
            return finish(result, out, version)
        result['libraries'] = context(out, args.eski, version)
        command = ['docker', 'build', '--pull=false', '--network', 'none', '--tag', args.tag, '--iidfile', str(out / 'image.id'), str(out / 'context')]
        result['command'] = command
        with (out / 'build.log').open('wb') as log:
            done = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        result['build_exit'] = done.returncode
        if done.returncode:
            result['error'] = 'docker build exited with %d; see build.log' % done.returncode
            return 1
        result['image_id'] = (out / 'image.id').read_text().strip()
        return finish(result, out, version)
    except (OSError, ValueError, KeyError, TypeError, tarfile.TarError, subprocess.SubprocessError) as error:
        result['error'] = str(error)
        return 1
    except KeyboardInterrupt:
        result.update(error='interrupted', exit_code=130)
        return 130
    finally:
        result['finished_at'] = time.time()
        shutil.rmtree(out / 'context', ignore_errors=True)
        (out / 'result.json').write_text(json.dumps(result, indent=1, sort_keys=True) + '\n')


if __name__ == '__main__':
    sys.exit(main())
