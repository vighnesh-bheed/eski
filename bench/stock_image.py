import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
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


def main():
    parser = argparse.ArgumentParser(description='Build the container image of the stock comparison: an empty image that holds the qualified native '
                                     'release binary and the libraries it links on this host, so the eski-docker row measures the container alone; '
                                     'the build pulls and compiles nothing.')
    parser.add_argument('--out', type=Path, required=True, help='new directory for the build context, the logs and the result')
    parser.add_argument('--eski', type=Path, required=True, help='the native release binary the run qualified')
    parser.add_argument('--tag', default=TAG)
    parser.add_argument('--profile', choices=('full', 'rehearsal'), required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True)
    result = dict(schema=SCHEMA, tag=args.tag, exit_code=1, native_binary=str(args.eski), started_at=time.time(), differs=DIFFERS,
                  native_sha256=sha(args.eski) if args.eski.is_file() else None, profile=args.profile)
    try:
        version = subprocess.run([str(args.eski), '-v'], capture_output=True, text=True, timeout=30).stdout.strip()
        result['native_version'] = version
        result['libraries'] = context(out, args.eski, version)
        command = ['docker', 'build', '--pull=false', '--network', 'none', '--tag', args.tag, '--iidfile', str(out / 'image.id'), str(out / 'context')]
        result['command'] = command
        with (out / 'build.log').open('wb') as log:
            done = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        result['build_exit'] = done.returncode
        if done.returncode:
            result['error'] = 'docker build exited with %d; see build.log' % done.returncode
            return 1
        image = (out / 'image.id').read_text().strip()
        result['image_id'] = image
        probe = subprocess.run(['docker', 'run', '--pull=never', '--rm', '--network', 'none', image, '-v'], capture_output=True, text=True, timeout=60)
        result['image_version'] = probe.stdout.strip()
        if probe.returncode or result['image_version'] != version:
            result['error'] = 'the image prints %r, the native binary %r' % (result['image_version'], version)
            return 1
        held = subprocess.run(['docker', 'create', image], capture_output=True, text=True, timeout=60)
        if held.returncode:
            result['error'] = 'docker create failed: %s' % held.stderr.strip()[-300:]
            return 1
        container = held.stdout.strip()
        try:
            copied = subprocess.run(['docker', 'cp', '%s:%s' % (container, BINARY), str(out / 'eski-image-binary')], capture_output=True, text=True, timeout=60)
        finally:
            subprocess.run(['docker', 'rm', container], capture_output=True, timeout=60)
        if copied.returncode:
            result['error'] = 'cannot copy the binary out of the image: %s' % copied.stderr.strip()[-300:]
            return 1
        result['image_binary_sha256'] = sha(out / 'eski-image-binary')
        (out / 'eski-image-binary').unlink()
        result['same_binary'] = result['image_binary_sha256'] == result['native_sha256']
        valid = bool(re.fullmatch(r'sha256:[0-9a-f]{64}', image)) and result['same_binary']
        result['exit_code'] = 0 if valid else 1
        if not valid:
            result['error'] = 'the image id is malformed or the image holds another binary than the native one'
        return result['exit_code']
    except (OSError, ValueError, subprocess.SubprocessError) as error:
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
