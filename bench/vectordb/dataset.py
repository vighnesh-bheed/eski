import array
import hashlib
import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PINS = HERE / 'pins.json'
DATA_ROOT = ROOT / '.build/vectordb'
PINS_SCHEMA = 'eski-vector-databases-pins-v1'
MANIFEST_SCHEMA = 'eski-vector-dataset-v1'
STEP = 'vector-databases'
DEPTH = 100
TIE = 1e-5
DIGEST = re.compile(r'sha256:[0-9a-f]{64}')
SHA256 = re.compile(r'[0-9a-f]{64}')
REVISION = re.compile(r'[0-9a-f]{40}')
LOCAL = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]*')
SPLIT = ('the first base plus queries rows of the pinned files, read in their pinned order, are numbered from 0; with T rows and Q queries, '
         'row (2j+1)*T//(2Q) is query j for every j below Q, and every other row is a base vector, in order')
TRUTH = ('the exact cosine distance 1 - q.x/(|q| |x|), computed in float64 from the float32 vectors, between every query and each of the first N '
         'base vectors; the %d nearest in ascending distance, equal distances by the lower id' % DEPTH)
RECALL = ('recall@k counts the returned ids, at most k, whose exact distance lies within %g of the exact distance of the k-th nearest '
          'neighbour, divided by k; the tolerance absorbs float32 rounding in each engine and exact duplicates in the data' % TIE)


def sha256_file(path):
    value = hashlib.sha256()
    with open(path, 'rb') as handle:
        for block in iter(lambda: handle.read(1 << 22), b''):
            value.update(block)
    return value.hexdigest()


def read_pins(path=PINS):
    value = json.loads(Path(path).read_text())
    if not isinstance(value, dict) or value.get('schema') != PINS_SCHEMA:
        raise ValueError('%s is not a %s file' % (path, PINS_SCHEMA))
    if not isinstance(value.get('images'), dict) or not isinstance(value.get('dataset'), dict):
        raise ValueError('%s needs an images and a dataset entry' % path)
    return value


def image_reference(entry):
    if not isinstance(entry, dict) or not DIGEST.fullmatch(str(entry.get('digest') or '')):
        return None
    return '%s:%s@%s' % (entry['repository'], entry['tag'], entry['digest'])


def file_pinned(row):
    return (isinstance(row, dict) and isinstance(row.get('path'), str) and bool(row['path']) and isinstance(row.get('local'), str)
            and bool(LOCAL.fullmatch(row['local'])) and isinstance(row.get('bytes'), int) and not isinstance(row.get('bytes'), bool)
            and row['bytes'] > 0 and bool(SHA256.fullmatch(str(row.get('sha256') or ''))))


def dataset_missing(dataset):
    missing = []
    if not REVISION.fullmatch(str(dataset.get('revision') or '')):
        missing.append('the revision of the dataset %s is not pinned' % dataset.get('repository'))
    files = dataset.get('files')
    if not isinstance(files, list) or not files:
        missing.append('the files of the dataset %s are not pinned' % dataset.get('repository'))
    else:
        missing += ['the dataset file %r lacks its path, local name, byte count or sha256' % (row.get('path') if isinstance(row, dict) else row,)
                    for row in files if not file_pinned(row)]
    return missing


def missing_pins(pins):
    missing = ['the %s image %s:%s has no digest' % (key, entry.get('repository'), entry.get('tag'))
               for key, entry in sorted(pins['images'].items()) if image_reference(entry) is None]
    return missing + dataset_missing(pins['dataset'])


def download_url(dataset, row):
    return 'https://huggingface.co/datasets/%s/resolve/%s/%s' % (dataset['repository'], dataset['revision'], row['path'])


def download_rows(pins):
    dataset = pins['dataset']
    if dataset_missing(dataset):
        return []
    return [dict(name='%s, %s' % (dataset['title'], row['path']), url=download_url(dataset, row), sha256=row['sha256'],
                 path='.build/downloads/' + row['local'], steps=(STEP,)) for row in dataset['files']]


def query_positions(total, queries):
    if not 0 < queries <= total:
        raise ValueError('cannot take %d queries from %d rows' % (queries, total))
    return [(2 * index + 1) * total // (2 * queries) for index in range(queries)]


def folder_of(root, pins):
    return Path(root) / pins['dataset']['name']


def manifest_problems(manifest, dataset):
    if not isinstance(manifest, dict) or manifest.get('schema') != MANIFEST_SCHEMA:
        return ['the manifest is not a %s file' % MANIFEST_SCHEMA]
    problems = []
    if manifest.get('source') != dataset:
        problems.append('the prepared data comes from other pins than bench/vectordb/pins.json holds now')
    for key in ('name', 'dim', 'metric', 'base', 'queries'):
        if manifest.get(key) != dataset.get(key):
            problems.append('the prepared %s is %r and the pins say %r' % (key, manifest.get(key), dataset.get(key)))
    for size in dataset.get('subsets') or []:
        if str(size) not in (manifest.get('subsets') or {}):
            problems.append('the prepared data holds no exact neighbours for %s vectors' % size)
    return problems


def prepared_problems(root, pins, verify=True):
    folder = folder_of(root, pins)
    path = folder / 'manifest.json'
    if not path.is_file():
        return ['%s is missing' % path]
    try:
        manifest = json.loads(path.read_text())
    except ValueError as error:
        return ['%s is unreadable: %s' % (path, error)]
    problems = manifest_problems(manifest, pins['dataset'])
    if problems:
        return problems
    for name, row in sorted((manifest.get('files') or {}).items()):
        target = folder / name
        if not target.is_file() or target.stat().st_size != row.get('bytes'):
            problems.append('%s is missing or has another size than its manifest says' % target)
        elif verify and sha256_file(target) != row.get('sha256'):
            problems.append('%s does not match its sha256 in the manifest' % target)
    return problems


def relevant(ids, distances, k, tie=TIE):
    if len(ids) < k or len(distances) != len(ids):
        raise ValueError('a row of exact neighbours needs at least %d ids, each with its distance' % k)
    bound = distances[k - 1] + tie
    return frozenset(int(item) for item, distance in zip(ids, distances) if distance <= bound)


def hits(returned, wanted, k):
    return len(set(returned[:k]) & wanted)


def check_ids(ids, k, count):
    if (not isinstance(ids, list) or len(ids) > k
            or not all(isinstance(item, int) and not isinstance(item, bool) and 0 <= item < count for item in ids) or len(set(ids)) != len(ids)):
        raise ValueError('a reply must hold at most %d distinct ids below %d: %r' % (k, count, ids[:20] if isinstance(ids, list) else ids))
    return ids


def read_prefix(path, size):
    with open(path, 'rb') as handle:
        found = handle.read(size)
    if len(found) != size:
        raise ValueError('%s holds %d bytes, fewer than the %d this run reads' % (path, len(found), size))
    return found


class Dataset:
    def __init__(self, root, pins, vectors, queries, k):
        if sys.byteorder != 'little' or array.array('f').itemsize != 4 or array.array('i').itemsize != 4:
            raise ValueError('the prepared files hold little-endian 32-bit values, which this interpreter cannot read as they are')
        source = pins['dataset']
        self.folder = folder_of(root, pins)
        problems = prepared_problems(root, pins, verify=True)
        if problems:
            raise ValueError('the vector dataset is not ready: %s; tools/host_setup.sh user prepares it once bench/vectordb/pins.json is filled'
                             % '; '.join(problems))
        manifest_bytes = (self.folder / 'manifest.json').read_bytes()
        manifest = json.loads(manifest_bytes)
        subset = manifest['subsets'].get(str(vectors))
        if subset is None:
            raise ValueError('the prepared dataset holds exact neighbours for %s vectors, not for %d'
                             % (', '.join(sorted(manifest['subsets'], key=int)), vectors))
        depth = manifest['depth']
        if not 0 < queries <= manifest['queries'] or not 0 < k <= depth:
            raise ValueError('%d queries and k %d do not fit the prepared %d queries with %d neighbours each' % (queries, k, manifest['queries'], depth))
        self.manifest = manifest
        self.manifest_sha256 = hashlib.sha256(manifest_bytes).hexdigest()
        self.name, self.title, self.metric, self.dim = source['name'], source['title'], manifest['metric'], manifest['dim']
        self.count, self.query_count, self.k = vectors, queries, k
        self.stride = self.dim * 4
        self.base = read_prefix(self.folder / 'base.f32', vectors * self.stride)
        self.queries = read_prefix(self.folder / 'queries.f32', queries * self.stride)
        ids = array.array('i')
        ids.frombytes(read_prefix(self.folder / subset['ids'], queries * depth * 4))
        distances = array.array('f')
        distances.frombytes(read_prefix(self.folder / subset['distances'], queries * depth * 4))
        self.relevant = [relevant(ids[row * depth:(row + 1) * depth], distances[row * depth:(row + 1) * depth], k) for row in range(queries)]
        if any(item < 0 or item >= vectors for wanted in self.relevant for item in wanted):
            raise ValueError('the exact neighbours of %d vectors name ids outside them' % vectors)
        self.truth_files = {name: manifest['files'][name] for name in (subset['ids'], subset['distances'])}

    def vector(self, index):
        return self.base[index * self.stride:(index + 1) * self.stride]

    def query(self, index):
        return self.queries[index * self.stride:(index + 1) * self.stride]
