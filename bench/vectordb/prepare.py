import argparse
import hashlib
import json
import platform
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import dataset

DOWNLOADS = dataset.ROOT / '.build/downloads'
RESOLVED = dataset.DATA_ROOT / 'pins.resolved.json'
AGENT = 'eski-bench-setup'
BLOCK = 64


def status(args):
    pins = dataset.read_pins(args.pins)
    missing = dataset.dataset_missing(pins['dataset'])
    if missing:
        print('not pinned: ' + '; '.join(missing))
        return 2
    problems = dataset.prepared_problems(args.root, pins)
    if problems:
        print('not prepared: ' + '; '.join(problems))
        return 3
    print('prepared under %s and matching %s' % (dataset.folder_of(args.root, pins), args.pins))
    return 0


def source_files(source, downloads):
    paths = []
    for row in source['files']:
        path = Path(downloads) / row['local']
        if not path.is_file():
            raise ValueError('%s is missing; tools/host_setup.sh downloads fetches it' % path)
        if path.stat().st_size != row['bytes'] or dataset.sha256_file(path) != row['sha256']:
            raise ValueError('%s does not match its pinned size and sha256' % path)
        paths.append(path)
    return paths


def read_rows(paths, column, dim, total):
    import numpy
    import pyarrow.compute
    import pyarrow.parquet
    parts, have = [], 0
    for path in paths:
        names = pyarrow.parquet.ParquetFile(path).schema_arrow.names
        if column not in names:
            raise ValueError('%s has no column %s; its columns are %s' % (path, column, ', '.join(names)))
        table = pyarrow.parquet.read_table(path, columns=[column])
        for chunk in table.column(column).chunks:
            if len(chunk) == 0:
                continue
            if chunk.null_count:
                raise ValueError('%s holds %d rows without a vector' % (path, chunk.null_count))
            lengths = pyarrow.compute.list_value_length(chunk)
            low, high = pyarrow.compute.min(lengths).as_py(), pyarrow.compute.max(lengths).as_py()
            if low != dim or high != dim:
                raise ValueError('%s holds vectors of %s to %s values, not %d' % (path, low, high, dim))
            values = chunk.flatten().to_numpy(zero_copy_only=False)
            parts.append(numpy.asarray(values, dtype=numpy.float32).reshape(len(chunk), dim))
            have += len(chunk)
            if have >= total:
                break
        if have >= total:
            break
    if have < total:
        raise ValueError('the pinned files hold %d rows and the split needs %d' % (have, total))
    return numpy.concatenate(parts)[:total]


def truth(base, queries, depth, block=BLOCK):
    import numpy
    vectors = base.astype(numpy.float64)
    vectors /= numpy.linalg.norm(vectors, axis=1)[:, None]
    probes = queries.astype(numpy.float64)
    probes /= numpy.linalg.norm(probes, axis=1)[:, None]
    ids = numpy.empty((len(probes), depth), dtype='<i4')
    distances = numpy.empty((len(probes), depth), dtype='<f4')
    for start in range(0, len(probes), block):
        found = 1.0 - probes[start:start + block] @ vectors.T
        order = numpy.argsort(found, axis=1, kind='stable')[:, :depth]
        ids[start:start + block] = order
        distances[start:start + block] = numpy.take_along_axis(found, order, axis=1)
    return ids, distances


def write(path, value, dtype):
    import numpy
    numpy.ascontiguousarray(value, dtype=dtype).tofile(path)


def build(args):
    pins = dataset.read_pins(args.pins)
    source = pins['dataset']
    missing = dataset.dataset_missing(source)
    if missing:
        raise ValueError('; '.join(missing) + '; tools/host_setup.sh vectordb-pin resolves the pins')
    import numpy
    import pyarrow
    paths = source_files(source, args.downloads)
    total = source['base'] + source['queries']
    started = time.time()
    rows = read_rows(paths, source['column'], source['dim'], total)
    if not numpy.isfinite(rows).all():
        raise ValueError('the vectors hold values that are not finite')
    norms = numpy.linalg.norm(rows.astype(numpy.float64), axis=1)
    if not (norms > 0).all():
        raise ValueError('%d vectors have no length' % int((norms <= 0).sum()))
    chosen = numpy.zeros(total, dtype=bool)
    chosen[dataset.query_positions(total, source['queries'])] = True
    queries, base = rows[chosen], rows[~chosen]
    folder = dataset.folder_of(args.root, pins)
    pending = folder.with_name(folder.name + '.part')
    shutil.rmtree(pending, ignore_errors=True)
    pending.mkdir(parents=True)
    write(pending / 'base.f32', base, '<f4')
    write(pending / 'queries.f32', queries, '<f4')
    subsets = {}
    for size in sorted(set(source['subsets'])):
        if not dataset.DEPTH <= size <= len(base):
            raise ValueError('a subset of %d vectors does not fit %d base vectors with %d neighbours each' % (size, len(base), dataset.DEPTH))
        ids, distances = truth(base[:size], queries, dataset.DEPTH)
        names = dict(ids='truth-%d-ids.i32' % size, distances='truth-%d-distances.f32' % size)
        write(pending / names['ids'], ids, '<i4')
        write(pending / names['distances'], distances, '<f4')
        subsets[str(size)] = names
    files = {path.name: dict(bytes=path.stat().st_size, sha256=dataset.sha256_file(path)) for path in sorted(pending.iterdir())}
    manifest = dict(schema=dataset.MANIFEST_SCHEMA, source=source, name=source['name'], dim=source['dim'], metric=source['metric'],
                    base=source['base'], queries=source['queries'], depth=dataset.DEPTH, split=dataset.SPLIT, truth=dataset.TRUTH,
                    recall=dataset.RECALL, subsets=subsets, files=files,
                    software=dict(python=platform.python_version(), numpy=numpy.__version__, pyarrow=pyarrow.__version__))
    (pending / 'manifest.json').write_text(json.dumps(manifest, indent=1, sort_keys=True) + '\n')
    shutil.rmtree(folder, ignore_errors=True)
    pending.replace(folder)
    print('prepared %d base vectors and %d queries of %d dimensions under %s in %.1f s' % (len(base), len(queries), source['dim'], folder,
                                                                                         time.time() - started))
    return 0


def fetch(url, target=None):
    request = urllib.request.Request(url, headers={'User-Agent': AGENT})
    with urllib.request.urlopen(request, timeout=120) as response:
        if target is None:
            return response.read()
        digest, size = hashlib.sha256(), 0
        pending = Path(str(target) + '.part')
        with open(pending, 'wb') as handle:
            for block in iter(lambda: response.read(1 << 22), b''):
                handle.write(block)
                digest.update(block)
                size += len(block)
    pending.replace(target)
    return size, digest.hexdigest()


def resolve_image(entry, tag):
    if tag:
        entry['tag'] = tag
    name = '%s:%s' % (entry['repository'], entry['tag'])
    pulled = subprocess.run(['docker', 'pull', '--quiet', name], capture_output=True, text=True, timeout=1800)
    if pulled.returncode:
        raise ValueError('docker pull %s failed: %s' % (name, pulled.stderr.strip()[-500:]))
    inspected = subprocess.run(['docker', 'image', 'inspect', '--format', '{{json .RepoDigests}}', name], capture_output=True, text=True, timeout=60)
    if inspected.returncode:
        raise ValueError('docker image inspect %s failed: %s' % (name, inspected.stderr.strip()[-500:]))
    short = entry['repository'][len('docker.io/'):] if entry['repository'].startswith('docker.io/') else entry['repository']
    found = sorted({item.split('@', 1)[1] for item in json.loads(inspected.stdout) or [] if '@' in item and item.split('@', 1)[0] in (entry['repository'], short)})
    if len(found) != 1 or not dataset.DIGEST.fullmatch(found[0]):
        raise ValueError('%s carries %d repository digests: %s' % (name, len(found), ', '.join(found) or 'none'))
    entry['digest'] = found[0]
    print('resolved %s to %s' % (name, found[0]), file=sys.stderr)


def resolve_dataset(source, revision, downloads):
    import pyarrow.parquet
    info = json.loads(fetch('https://huggingface.co/api/datasets/%s/revision/%s' % (source['repository'], revision)))
    commit = info.get('sha') if isinstance(info, dict) else None
    if not dataset.REVISION.fullmatch(str(commit or '')):
        raise ValueError('the dataset API named no commit for %s at %s' % (source['repository'], revision))
    listed = [str(item.get('rfilename')) for item in info.get('siblings') or [] if isinstance(item, dict)]
    names = sorted(name for name in listed if name.startswith(source['prefix']) and name.endswith('.parquet'))
    if not names:
        raise ValueError('no parquet file under %s in %s at %s; the repository holds %s' % (source['prefix'], source['repository'], commit,
                                                                                         ', '.join(listed[:20])))
    needed = source['base'] + source['queries']
    Path(downloads).mkdir(parents=True, exist_ok=True)
    rows, have = [], 0
    for number, name in enumerate(names):
        local = '%s-%02d.parquet' % (source['name'], number)
        size, digest = fetch(dataset.download_url(dict(source, revision=commit), dict(path=name)), Path(downloads) / local)
        count = pyarrow.parquet.ParquetFile(Path(downloads) / local).metadata.num_rows
        rows.append(dict(path=name, local=local, bytes=size, sha256=digest, rows=count))
        have += count
        print('fetched %s: %d bytes, %d rows' % (name, size, count), file=sys.stderr)
        if have >= needed:
            break
    if have < needed:
        raise ValueError('%s at %s holds %d rows under %s and the split needs %d' % (source['repository'], commit, have, source['prefix'], needed))
    source['revision'] = commit
    source['files'] = rows


def pin(args):
    pins = dataset.read_pins(args.pins)
    for key, tag in (('qdrant', args.qdrant_tag), ('pgvector', args.pgvector_tag)):
        resolve_image(pins['images'][key], tag)
    resolve_dataset(pins['dataset'], args.revision, args.downloads)
    text = json.dumps(pins, indent=1) + '\n'
    RESOLVED.parent.mkdir(parents=True, exist_ok=True)
    RESOLVED.write_text(text)
    print(text, end='')
    print('written to %s; compare it with bench/vectordb/pins.json, which must hold the same values apart from the row count of each file, '
          'and commit it in its place only when a pin has to change' % RESOLVED, file=sys.stderr)
    return 0


def main():
    parser = argparse.ArgumentParser(description='The data of the vector-databases step. status says whether the prepared data matches the pins '
                                     '(0), the pins are not filled (2) or the data is missing or stale (3); build checks the pinned downloads by '
                                     'size and SHA-256, splits them into base vectors and queries, computes the exact neighbours of every subset '
                                     'and writes them with a manifest of checksums; pin resolves the image tags to digests and the dataset to a '
                                     'commit and its files, downloads and checks them, and prints the filled pins file.')
    parser.add_argument('mode', choices=('status', 'build', 'pin'))
    parser.add_argument('--pins', type=Path, default=dataset.PINS)
    parser.add_argument('--root', type=Path, default=dataset.DATA_ROOT)
    parser.add_argument('--downloads', type=Path, default=DOWNLOADS)
    parser.add_argument('--revision', default='main', help='pin: the dataset branch or commit to resolve')
    parser.add_argument('--qdrant-tag', help='pin: another Qdrant tag than the pins name')
    parser.add_argument('--pgvector-tag', help='pin: another pgvector tag than the pins name')
    args = parser.parse_args()
    try:
        return dict(status=status, build=build, pin=pin)[args.mode](args)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError, urllib.error.URLError) as error:
        print('vector dataset %s failed: %s' % (args.mode, error), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
