import argparse
import json
import multiprocessing
import os
import signal
import sys
import threading
import time
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
BENCH = HERE.parent
sys.path.insert(0, str(BENCH))
sys.path.insert(0, str(HERE))
import clients
import dataset
import exam_metrics
import reference_run
import stock_image
from harness import MEMORY_LOG, Conn, Container, Server, ServerError, append_record, docker, encode, guard_add, guard_remove, parse_info, port_free
from harness import process_status
from search_bench import percentiles, reference_options

SCHEMA = 'eski-baseline-vector-databases-v1'
ESKI_TARGETS = ('eski-ft', 'eski-vset')
COMPETITORS = reference_run.VECTORDB_COMPETITORS
TARGETS = ESKI_TARGETS + COMPETITORS
IMAGE_KEYS = ('redis-search', 'qdrant', 'pgvector')
LABELS = {'eski-ft': 'Eski search index HNSW', 'eski-vset': 'Eski vector set', 'redis-search-ft': 'Redis search index HNSW',
          'redis-search-vset': 'Redis vector set', 'qdrant': 'Qdrant', 'pgvector': 'pgvector'}
INTERFACES = {'eski-ft': 'search index HNSW', 'eski-vset': 'vector set'}
SETTINGS = ('dataset', 'dataset_sha256', 'vectors', 'queries', 'k', 'm', 'ef_construction', 'ef_search', 'connections', 'passes', 'warmup',
            'competitor_images', 'server_cpu_count', 'server_memory', 'maxmemory')
DEFAULT_EF = '10,16,24,32,48,64,96,128,192,256,384,512,768,1000'
PG_MAX_EF = 1000
QDRANT_INDEXING_KB = 10000
K = 10
M = 16
EF_CONSTRUCTION = 128
RECALLS = (0.95, 0.99)
RECALL_SLACK = 1e-9
RECALL_FLOOR = 0.5
EXACT_FLOOR = 0.99
CLIENT_LIMIT_PCT = 85
UNREACHED = 'never reached recall'
INDEX = 'vdb'
VSET_KEY = 'vdb:set'
COLLECTION = b'vdb'
STATEMENT = b'q'
QUERY_SQL = 'SELECT id FROM items ORDER BY embedding <=> $1::vector LIMIT %d' % K
UPLOAD_BATCH = 256
POLL_SECONDS = 0.05
STABLE_GREEN = 60
BARRIER_SECONDS = 900
PG_SHARED_BUFFERS = '2GB'
PG_MAINTENANCE = '2GB'
DURABILITY = {
    'eski-ft': 'no persistence (--save "" and --appendonly no), as every RESP engine of the exam runs; nothing reaches a disk',
    'eski-vset': 'no persistence (--save "" and --appendonly no), as every RESP engine of the exam runs; nothing reaches a disk',
    'redis-search-ft': 'no persistence (--save "" and --appendonly no); nothing reaches a disk',
    'redis-search-vset': 'no persistence (--save "" and --appendonly no); nothing reaches a disk',
    'qdrant': ('Qdrant cannot run without storage: every upsert goes to its write-ahead log and the segments are written under /qdrant/storage '
               'in the container on the host disk; this version always keeps vectors in a memory-mapped file, and the collection asks for the '
               'vectors and the HNSW graph to be served from memory (on_disk false on both, a form the version still accepts beside its newer '
               'memory tiers); each upload waits until it is applied (wait=true)'),
    'pgvector': ('PostgreSQL writes the table, its HNSW index and its write-ahead log to the data directory in the container on the host disk; '
                 'synchronous_commit is off, so a commit does not wait for its log flush, and fsync stays on'),
}


def interrupted(signum, frame):
    raise KeyboardInterrupt


def recall_key(value):
    return '%g' % value


def connections_text(level):
    return '1 connection' if level == 1 else '%d connections' % level


def cgroup_figures(pid):
    try:
        member = next(row for row in Path('/proc/%d/cgroup' % pid).read_text().splitlines() if row.startswith('0::'))
    except (OSError, StopIteration):
        return dict(scope='container cgroup', error='no cgroup v2 membership for process %s' % pid)
    base = Path('/sys/fs/cgroup') / member[3:].lstrip('/')
    found = dict(scope='container cgroup', path=member[3:])
    for name in ('memory.current', 'memory.peak', 'memory.max'):
        try:
            text = (base / name).read_text().strip()
        except OSError:
            continue
        found[name] = int(text) if text.isdigit() else text
    try:
        stat = dict(entry.split() for entry in (base / 'memory.stat').read_text().splitlines() if len(entry.split()) == 2)
    except OSError:
        stat = {}
    for name in ('anon', 'file', 'shmem', 'file_mapped', 'active_file', 'inactive_file', 'kernel'):
        if stat.get(name, '').isdigit():
            found[name] = int(stat[name])
    if isinstance(found.get('memory.current'), int) and 'inactive_file' in found:
        found['working_set'] = found['memory.current'] - found['inactive_file']
    if 'anon' in found and 'file_mapped' in found:
        found['resident'] = found['anon'] + found['file_mapped']
    if isinstance(found.get('memory.peak'), int):
        found['peak'] = found['memory.peak']
    return found


def process_figures(pid, container):
    if not pid:
        return dict(error='no process to read')
    if container:
        return cgroup_figures(pid)
    status = process_status(pid)
    return dict(scope='native process', resident=status.get('VmRSS'), working_set=status.get('VmRSS'), peak=status.get('VmHWM'))


class Box:
    def __init__(self, name, image, argv, environment, folder, args, extra=()):
        self.name, self.image, self.dir, self.pid = name, image, Path(folder), 0
        self.dir.mkdir(parents=True, exist_ok=True)
        command = ['run', '--pull=never', '-d', '--name', name, '--network', 'host', '--cpuset-cpus', args.server_cpus, '--memory', args.server_memory,
                   '--memory-swap', args.server_memory, *extra]
        for key, value in sorted(environment.items()):
            command += ['-e', '%s=%s' % (key, value)]
        command += [image, *argv]
        guard_add('container', name, name + '\n')
        (self.dir / 'container.json').write_text(json.dumps(dict(name=name, image=image, argv=command), indent=1) + '\n')
        done = docker(*command, timeout=300)
        if done.returncode:
            self.remove()
            raise RuntimeError('container %s did not start: %s' % (name, done.stderr.strip()[-500:]))
        state = docker('inspect', '--format', '{{.State.Pid}}', name)
        self.pid = int(state.stdout.strip() or 0) if state.returncode == 0 and state.stdout.strip().isdigit() else 0

    def running(self):
        return docker('inspect', '--format', '{{.State.Running}}', self.name).stdout.strip() == 'true'

    def save_log(self):
        done = docker('logs', self.name, timeout=120)
        (self.dir / 'server.log').write_text(done.stdout + done.stderr)

    def log_tail(self):
        try:
            self.save_log()
            return (self.dir / 'server.log').read_text(errors='replace')[-1500:]
        except (OSError, ValueError):
            return 'no log'

    def disk(self, path):
        done = docker('exec', self.name, 'du', '-sb', path, timeout=600)
        if done.returncode or not done.stdout.split() or not done.stdout.split()[0].isdigit():
            raise RuntimeError('du of %s in %s failed: %s' % (path, self.name, (done.stderr or done.stdout).strip()[-300:]))
        return int(done.stdout.split()[0])

    def remove(self):
        for _ in range(3):
            docker('rm', '-f', '-v', self.name, timeout=120)
            if docker('container', 'inspect', self.name).returncode:
                guard_remove('container', self.name)
                return True
        return False

    def stop(self):
        if self.pid and os.environ.get(MEMORY_LOG):
            append_record(MEMORY_LOG, dict(kind='container', name=self.name, image=self.image, at=time.time(), cgroup=cgroup_figures(self.pid)))
        try:
            self.save_log()
        except (OSError, ValueError):
            pass
        if not self.remove():
            raise RuntimeError('container %s could not be removed' % self.name)
        return 'removed'


def wait_ready(box, probe, timeout):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        if not box.running():
            raise RuntimeError('container %s exited at startup: %s' % (box.name, box.log_tail()))
        try:
            return probe()
        except (OSError, EOFError, ValueError, RuntimeError, clients.PgError) as error:
            last = error
        time.sleep(0.2)
    raise RuntimeError('container %s did not answer within %d s: %s; %s' % (box.name, timeout, last, box.log_tail()))


class RespClient:
    def __init__(self, port, parse):
        self.port, self.parse = port, parse

    def connect(self):
        return Conn(self.port, timeout=600)

    def session(self, connection, ef):
        return None

    def exact(self, connection):
        return None

    def ask(self, connection, request):
        connection.s.sendall(request)
        reply = connection.reply()
        if isinstance(reply, ServerError):
            raise reply
        return self.parse(reply)

    def close(self, connection):
        connection.close()


class HttpClient:
    def __init__(self, port):
        self.port = port

    def connect(self):
        return clients.Http(port=self.port, timeout=600)

    def session(self, connection, ef):
        return None

    def exact(self, connection):
        return None

    def ask(self, connection, request):
        status, body = connection.send(request)
        if status != 200:
            raise RuntimeError('HTTP %d: %s' % (status, body[:300].decode('utf-8', 'replace')))
        return clients.qdrant_ids(body)

    def close(self, connection):
        connection.close()


class PgClient:
    def __init__(self, port):
        self.port, self.seqscan_off = port, False

    def connect(self):
        return clients.Postgres(port=self.port, timeout=600)

    def session(self, connection, ef):
        connection.simple('SET hnsw.ef_search = %d' % ef)
        if self.seqscan_off:
            connection.simple('SET enable_seqscan = off')
        connection.prepare(STATEMENT, QUERY_SQL)

    def exact(self, connection):
        connection.simple('SET enable_indexscan = off')
        connection.prepare(STATEMENT, QUERY_SQL)

    def ask(self, connection, request):
        return [int(row[0]) for row in connection.ask(request)]

    def close(self, connection):
        connection.close()


class Engine:
    exact_supported = True

    def __init__(self, target, args, data, folder, eski_image):
        self.target, self.args, self.data, self.folder, self.eski_image = target, args, data, Path(folder), eski_image
        self.port = args.port
        self.name = 'eski-vdb-%s-%d-%d' % (target, args.port, os.getpid())
        self.pid = None
        self.container = True
        self.cache = {}

    def image(self, key):
        found = self.args.images.get(key)
        if not found:
            raise RuntimeError('no %s image reached this step: its digest must be in bench/vectordb/pins.json (tools/host_setup.sh vectordb-pin) '
                               'or test/search/compare.py, and tools/host_setup.sh user pulls it before the preflight resolves it' % key)
        return found


class RespEngine(Engine):
    def __init__(self, *rest):
        super().__init__(*rest)
        self.search = self.target.endswith('-ft')
        self.exact_supported = not self.search
        self.handle = None
        self.client = RespClient(self.port, clients.ft_ids if self.search else clients.vsim_ids)

    def start(self):
        args, folder = self.args, self.folder / 'server'
        limit = ['--maxmemory', str(args.maxmemory)]
        if self.target.startswith('eski') and not self.eski_image:
            self.handle = Server(args.server, self.port, folder, limit, cpus=args.server_cpus)
            self.container = False
        elif self.target.startswith('eski'):
            self.handle = Container(self.name, self.eski_image, ['--bind', '127.0.0.1', '--port', self.port, '--save', '', '--appendonly', 'no', *limit,
                                                                  '--memcached-port', '0'],
                                    self.port, folder, cpus=args.server_cpus, memory=args.server_memory, tmpfs='/data:rw,mode=1777,size=64m')
        else:
            self.handle = Container(self.name, self.image('redis-search'), ['redis-server', '--bind', '127.0.0.1', '--port', self.port, '--protected-mode',
                                                                            'yes', '--save', '', '--appendonly', 'no', *limit],
                                    self.port, folder, cpus=args.server_cpus, memory=args.server_memory, tmpfs='/data:rw,mode=1777,size=64m')
        self.pid = self.handle.pid

    def describe(self):
        if not self.container:
            return dict(kind='native', binary=str(self.args.server), durability=DURABILITY[self.target])
        return dict(kind='container', image=self.handle.image, durability=DURABILITY[self.target])

    def build(self):
        data = self.data
        connection = Conn(self.port, timeout=self.args.build_timeout)
        try:
            if self.search:
                frames = [encode(('HSET', clients.KEY_PREFIX + b'%d' % index, 'vec', data.vector(index))) for index in range(data.count)]
            else:
                frames = [encode(('VADD', VSET_KEY, 'FP32', data.vector(index), str(index), 'NOQUANT', 'EF', EF_CONSTRUCTION, 'M', M))
                          for index in range(data.count)]
            started = time.perf_counter()
            replies = connection.pipeline(frames, window=256)
            loaded = time.perf_counter()
            frames = None
            bad = [reply for reply in replies if reply != 1]
            if bad:
                raise RuntimeError('%d of %d writes did not answer 1, the first %r' % (len(bad), len(replies), bad[0]))
            if self.search:
                reply = connection.call('FT.CREATE', INDEX, 'ON', 'HASH', 'PREFIX', '1', clients.KEY_PREFIX, 'SCHEMA', 'vec', 'VECTOR', 'HNSW', '10',
                                        'TYPE', 'FLOAT32', 'DIM', data.dim, 'DISTANCE_METRIC', 'COSINE', 'M', M, 'EF_CONSTRUCTION', EF_CONSTRUCTION)
                if reply != 'OK':
                    raise RuntimeError('FT.CREATE answered %r' % (reply,))
                detail = wait_indexed(connection, data.count, self.args.build_timeout)
                ready = time.perf_counter()
            else:
                ready = time.perf_counter()
                count = connection.call('VCARD', VSET_KEY)
                if count != data.count:
                    raise RuntimeError('VCARD is %r after %d elements were added' % (count, data.count))
                detail = dict(vcard=count)
        finally:
            connection.close()
        return dict(load_seconds=loaded - started, index_seconds=ready - loaded, seconds=ready - started, writes=len(replies), detail=detail)

    def memory(self, built):
        found = process_figures(self.pid, self.container)
        try:
            connection = Conn(self.port, timeout=60)
            try:
                info = parse_info(connection.call('INFO', 'memory'))
            finally:
                connection.close()
            found['engine'] = {name: info[name].strip() for name in ('used_memory', 'used_memory_rss', 'used_memory_peak', 'used_memory_dataset')
                               if name in info}
        except (OSError, EOFError, ServerError, ValueError) as error:
            found['engine'] = dict(error=str(error)[:300])
        return found

    def disk(self):
        return dict(bytes=0, note='persistence is off')

    def requests(self, ef):
        if self.search:
            query = '*=>[KNN %d @vec $v EF_RUNTIME %d AS d]' % (K, ef)
            return [encode(('FT.SEARCH', INDEX, query, 'PARAMS', '2', 'v', self.data.query(index), 'SORTBY', 'd', 'RETURN', '1', 'd', 'DIALECT', '2'))
                    for index in range(self.data.query_count)]
        return [encode(('VSIM', VSET_KEY, 'FP32', self.data.query(index), 'COUNT', K, 'EF', ef)) for index in range(self.data.query_count)]

    def exact_requests(self):
        if self.search:
            return None
        return [encode(('VSIM', VSET_KEY, 'FP32', self.data.query(index), 'COUNT', K, 'TRUTH')) for index in range(self.data.query_count)]

    def stop(self):
        if self.handle is None:
            return None
        return self.handle.stop()


def ft_fields(connection):
    info = connection.call('FT.INFO', INDEX)
    fields = {}
    if isinstance(info, list):
        for name, value in zip(info[::2], info[1::2]):
            key = name.decode() if isinstance(name, bytes) else str(name)
            fields[key] = value.decode() if isinstance(value, bytes) else value
    return fields


def wait_indexed(connection, count, timeout):
    deadline = time.monotonic() + timeout
    polls = 0
    while True:
        fields = ft_fields(connection)
        polls += 1
        percent = fields.get('percent_indexed')
        if str(fields.get('indexing', '0')) in ('0', 'None') and (percent is None or float(percent) >= 1):
            documents = int(float(fields.get('num_docs', -1)))
            if documents != count:
                raise RuntimeError('the index holds %d documents of %d; hash_indexing_failures %s' % (documents, count, fields.get('hash_indexing_failures')))
            return dict(polls=polls, num_docs=documents, hash_indexing_failures=fields.get('hash_indexing_failures'),
                        vector_index_sz_mb=fields.get('vector_index_sz_mb'))
        if time.monotonic() > deadline:
            raise TimeoutError('the index was not built within %d s: indexing %s, percent_indexed %s' % (timeout, fields.get('indexing'), percent))
        time.sleep(POLL_SECONDS)


class QdrantEngine(Engine):
    def __init__(self, *rest):
        super().__init__(*rest)
        self.box = None
        self.version = None
        self.client = HttpClient(self.port)

    def start(self):
        image = self.image('qdrant')
        for port in (self.port, self.port + 1):
            if not port_free(port):
                raise RuntimeError('port %d is in use' % port)
        environment = {'QDRANT__SERVICE__HOST': '127.0.0.1', 'QDRANT__SERVICE__HTTP_PORT': str(self.port),
                       'QDRANT__SERVICE__GRPC_PORT': str(self.port + 1), 'QDRANT__TELEMETRY_DISABLED': 'true'}
        self.box = Box(self.name, image, [], environment, self.folder / 'server', self.args)
        self.pid = self.box.pid
        self.version = wait_ready(self.box, self.root, self.args.start_timeout)

    def root(self):
        connection = clients.Http(port=self.port, timeout=5)
        try:
            value = connection.call(b'GET', b'/')
        finally:
            connection.close()
        return value.get('version') if isinstance(value, dict) else None

    def describe(self):
        return dict(kind='container', image=self.box.image, version=self.version, durability=DURABILITY[self.target])

    def build(self):
        data = self.data
        path = b'/collections/' + COLLECTION + b'/points?wait=true'
        batches = []
        for start in range(0, data.count, UPLOAD_BATCH):
            points = b','.join(b'{"id":%d,"vector":[%s]}' % (index, clients.vector_text(data.vector(index)).encode())
                               for index in range(start, min(data.count, start + UPLOAD_BATCH)))
            batches.append(clients.http_request(b'PUT', path, b'{"points":[' + points + b']}'))
        connection = clients.Http(port=self.port, timeout=self.args.build_timeout)
        try:
            config = dict(vectors=dict(size=data.dim, distance='Cosine', on_disk=False), hnsw_config=dict(m=M, ef_construct=EF_CONSTRUCTION, on_disk=False),
                          optimizers_config=dict(default_segment_number=1, max_segment_size=max(200000, 2 * data.count * data.stride // 1024),
                                                 indexing_threshold=0))
            created = connection.call(b'PUT', b'/collections/' + COLLECTION, config)
            if not isinstance(created, dict) or created.get('status') != 'ok' or created.get('result') is not True:
                raise RuntimeError('creating the collection answered %r' % (created,))
            started = time.perf_counter()
            for raw in batches:
                status, body = connection.send(raw)
                value = json.loads(body) if status == 200 and body else None
                result = value.get('result') if isinstance(value, dict) else None
                if not isinstance(result, dict) or value.get('status') != 'ok' or result.get('status') not in ('completed', 'acknowledged'):
                    raise RuntimeError('an upload answered HTTP %d: %s' % (status, body[:500].decode('utf-8', 'replace')))
            loaded = time.perf_counter()
            uploads = len(batches)
            batches = None
            enabled = connection.call(b'PATCH', b'/collections/' + COLLECTION, dict(optimizers_config=dict(indexing_threshold=QDRANT_INDEXING_KB)))
            if not isinstance(enabled, dict) or enabled.get('status') != 'ok' or enabled.get('result') is not True:
                raise RuntimeError('turning indexing on answered %r' % (enabled,))
            ready, detail = qdrant_ready(connection, data.count, self.args.build_timeout)
        finally:
            connection.close()
        return dict(load_seconds=loaded - started, index_seconds=ready - loaded, seconds=ready - started, writes=uploads, detail=detail)

    def memory(self, built):
        found = process_figures(self.pid, True)
        try:
            connection = clients.Http(port=self.port, timeout=60)
            try:
                status, body = connection.send(clients.http_request(b'GET', b'/metrics'))
            finally:
                connection.close()
            found['engine'] = clients.metrics_memory(body.decode('utf-8', 'replace')) if status == 200 else dict(error='HTTP %d' % status)
        except (OSError, EOFError, ValueError) as error:
            found['engine'] = dict(error=str(error)[:300])
        return found

    def disk(self):
        return dict(bytes=self.box.disk('/qdrant/storage'), path='/qdrant/storage')

    def texts(self):
        if 'texts' not in self.cache:
            self.cache['texts'] = [clients.vector_text(self.data.query(index)).encode() for index in range(self.data.query_count)]
        return self.cache['texts']

    def requests(self, ef):
        path = b'/collections/' + COLLECTION + b'/points/query'
        return [clients.http_request(b'POST', path, b'{"query":[%s],"limit":%d,"params":{"hnsw_ef":%d,"exact":false},"with_payload":false,'
                                                    b'"with_vector":false}' % (text, K, ef)) for text in self.texts()]

    def exact_requests(self):
        path = b'/collections/' + COLLECTION + b'/points/query'
        return [clients.http_request(b'POST', path, b'{"query":[%s],"limit":%d,"params":{"exact":true},"with_payload":false,"with_vector":false}'
                                     % (text, K)) for text in self.texts()]

    def stop(self):
        if self.box is None:
            return None
        return self.box.stop()


def qdrant_ready(connection, count, timeout):
    deadline = time.monotonic() + timeout
    last, since, polls, nudged = None, time.perf_counter(), 0, False
    while True:
        value = connection.call(b'GET', b'/collections/' + COLLECTION)
        polls += 1
        info = value.get('result') if isinstance(value, dict) and isinstance(value.get('result'), dict) else {}
        now = time.perf_counter()
        state = (info.get('status'), info.get('indexed_vectors_count'), info.get('points_count'), json.dumps(info.get('optimizer_status'), sort_keys=True))
        if state != last:
            last, since = state, now
        detail = dict(polls=polls, status=info.get('status'), optimizer_status=info.get('optimizer_status'), points_count=info.get('points_count'),
                      indexed_vectors_count=info.get('indexed_vectors_count'), segments_count=info.get('segments_count'), nudged=nudged)
        if info.get('status') == 'red':
            raise RuntimeError('the collection turned red: %s' % (info.get('optimizer_status'),))
        if info.get('status') == 'green' and (info.get('points_count') or 0) >= count:
            if (info.get('indexed_vectors_count') or 0) >= count:
                return now, dict(detail, config=info.get('config'), note='every vector is in an HNSW segment')
            if now - since >= STABLE_GREEN:
                return since, dict(detail, config=info.get('config'),
                                   note='green and unchanged for %d s with %s of %d vectors in an HNSW segment; the others are searched by a '
                                        'full scan, and the build ends where that state began' % (STABLE_GREEN, info.get('indexed_vectors_count'), count))
        if info.get('status') == 'grey' and not nudged and now - since >= 5:
            connection.call(b'PATCH', b'/collections/' + COLLECTION, dict(optimizers_config={}))
            nudged = True
        if time.monotonic() > deadline:
            raise TimeoutError('the collection was not ready within %d s: %r' % (timeout, info))
        time.sleep(0.25)


class PgEngine(Engine):
    def __init__(self, *rest):
        super().__init__(*rest)
        self.box = None
        self.version = None
        self.client = PgClient(self.port)

    def start(self):
        image = self.image('pgvector')
        if not port_free(self.port):
            raise RuntimeError('port %d is in use' % self.port)
        argv = ['postgres', '-c', 'port=%d' % self.port, '-c', 'listen_addresses=127.0.0.1', '-c', 'shared_buffers=' + PG_SHARED_BUFFERS,
                '-c', 'maintenance_work_mem=' + PG_MAINTENANCE, '-c', 'max_parallel_maintenance_workers=0', '-c', 'max_parallel_workers_per_gather=0',
                '-c', 'synchronous_commit=off', '-c', 'jit=off']
        self.box = Box(self.name, image, argv, {'POSTGRES_HOST_AUTH_METHOD': 'trust'}, self.folder / 'server', self.args, extra=('--shm-size', '1g'))
        self.pid = self.box.pid
        self.version = wait_ready(self.box, self.server_version, self.args.start_timeout)

    def server_version(self):
        connection = clients.Postgres(port=self.port, timeout=5)
        try:
            return connection.simple('SHOW server_version')[0][0].decode()
        finally:
            connection.close()

    def describe(self):
        return dict(kind='container', image=self.box.image, version=self.version, durability=DURABILITY[self.target],
                    settings=dict(shared_buffers=PG_SHARED_BUFFERS, maintenance_work_mem=PG_MAINTENANCE, max_parallel_maintenance_workers=0,
                                  max_parallel_workers_per_gather=0, synchronous_commit='off', jit='off', vector_storage='plain'))

    def build(self):
        data = self.data
        connection = clients.Postgres(port=self.port, timeout=self.args.build_timeout)
        try:
            connection.simple('CREATE EXTENSION IF NOT EXISTS vector')
            extension = connection.simple("SELECT extversion FROM pg_extension WHERE extname = 'vector'")[0][0].decode()
            connection.simple('CREATE TABLE items (id integer NOT NULL, embedding vector(%d) STORAGE PLAIN NOT NULL)' % data.dim)
            chunks = clients.copy_chunks(data.count, data.vector)
            started = time.perf_counter()
            connection.copy_in('COPY items (id, embedding) FROM STDIN (FORMAT binary)', chunks)
            loaded = time.perf_counter()
            chunks = None
            connection.simple('CREATE INDEX items_hnsw ON items USING hnsw (embedding vector_cosine_ops) WITH (m = %d, ef_construction = %d)'
                              % (M, EF_CONSTRUCTION))
            connection.simple('ANALYZE items')
            ready = time.perf_counter()
            rows = int(connection.simple('SELECT count(*) FROM items')[0][0])
            if rows != data.count:
                raise RuntimeError('the table holds %d rows of %d' % (rows, data.count))
            plan, forced = self.plan_check(connection)
            notices = list(connection.notices)
        finally:
            connection.close()
        return dict(load_seconds=loaded - started, index_seconds=ready - loaded, seconds=ready - started, writes=rows,
                    detail=dict(extension=extension, plan=plan, seqscan_off=forced, notices=notices[-20:]))

    def plan_check(self, connection):
        literal = '[%s]' % clients.vector_text(self.data.query(0))
        sql = "EXPLAIN (COSTS OFF) SELECT id FROM items ORDER BY embedding <=> '%s'::vector LIMIT %d" % (literal, K)
        plan = '\n'.join(row[0].decode('utf-8', 'replace') for row in connection.simple(sql))
        if 'items_hnsw' in plan:
            return plan, False
        connection.simple('SET enable_seqscan = off')
        plan = '\n'.join(row[0].decode('utf-8', 'replace') for row in connection.simple(sql))
        if 'items_hnsw' not in plan:
            raise RuntimeError('the planner does not use the HNSW index even with enable_seqscan off: %s' % plan)
        self.client.seqscan_off = True
        return plan, True

    def memory(self, built):
        found = process_figures(self.pid, True)
        if not built:
            return found
        try:
            connection = clients.Postgres(port=self.port, timeout=60)
            try:
                row = connection.simple("SELECT pg_relation_size('items'), pg_total_relation_size('items'), pg_relation_size('items_hnsw'), "
                                        "pg_database_size(current_database()), current_setting('shared_buffers')")[0]
            finally:
                connection.close()
            found['engine'] = dict(zip(('table_bytes', 'table_with_toast_bytes', 'index_bytes', 'database_bytes', 'shared_buffers'),
                                       (value.decode() for value in row)))
        except (OSError, EOFError, ValueError, clients.PgError) as error:
            found['engine'] = dict(error=str(error)[:300])
        return found

    def disk(self):
        connection = clients.Postgres(port=self.port, timeout=60)
        try:
            path = connection.simple('SHOW data_directory')[0][0].decode()
        finally:
            connection.close()
        return dict(bytes=self.box.disk(path), path=path)

    def requests(self, ef):
        if 'requests' not in self.cache:
            self.cache['requests'] = [clients.pg_bound(STATEMENT, clients.pg_vector(self.data.query(index))) for index in range(self.data.query_count)]
        return self.cache['requests']

    def exact_requests(self):
        return self.requests(0)

    def stop(self):
        if self.box is None:
            return None
        return self.box.stop()


ENGINES = {'eski-ft': RespEngine, 'eski-vset': RespEngine, 'redis-search-ft': RespEngine, 'redis-search-vset': RespEngine, 'qdrant': QdrantEngine,
           'pgvector': PgEngine}


def reopen(client, connection, ef):
    try:
        if connection is not None:
            client.close(connection)
    except Exception:
        pass
    try:
        connection = client.connect()
        client.session(connection, ef)
        return connection
    except Exception:
        return None


def drive(client, ef, requests, count):
    errors, connection = 0, client.connect()
    try:
        client.session(connection, ef)
        for number in range(count):
            try:
                client.ask(connection, requests[number % len(requests)])
            except Exception:
                errors += 1
                connection = reopen(client, connection, ef)
    finally:
        if connection is not None:
            client.close(connection)
    return errors


def worker(client, ef, share, path, barrier):
    samples, problem, cpu, connection, first, last = [], None, 0.0, None, None, None
    try:
        connection = client.connect()
        client.session(connection, ef)
    except Exception as error:
        problem = 'connect: %s: %s' % (type(error).__name__, str(error)[:300])
    try:
        barrier.wait(timeout=BARRIER_SECONDS)
    except threading.BrokenBarrierError:
        problem = problem or 'the start barrier broke'
    if problem is None:
        before = time.process_time()
        first = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
        for index, request in share:
            tick = time.perf_counter_ns()
            try:
                ids, error = client.ask(connection, request), None
            except Exception as failure:
                ids, error = None, '%s: %s' % (type(failure).__name__, str(failure)[:300])
            samples.append([index, time.perf_counter_ns() - tick, ids, error])
            if error is not None:
                connection = reopen(client, connection, ef)
        last = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
        cpu = time.process_time() - before
    if connection is not None:
        try:
            client.close(connection)
        except Exception:
            pass
    Path(path).write_text(json.dumps(dict(samples=samples, cpu_seconds=cpu, problem=problem, first_ns=first, last_ns=last)))


def window(firsts, lasts):
    if not firsts or not lasts:
        return None
    return (max(lasts) - min(firsts)) / 1e9


def score(paths, exits, data, ef, level, expected, wall=None):
    samples, cpu, problems, firsts, lasts = [], 0.0, [], [], []
    for path in paths:
        try:
            value = json.loads(Path(path).read_text())
        except (OSError, ValueError) as error:
            problems.append('%s: %s' % (Path(path).name, error))
            continue
        samples += value.get('samples') or []
        cpu += value.get('cpu_seconds') or 0.0
        if value.get('problem'):
            problems.append(value['problem'])
        if isinstance(value.get('first_ns'), int) and isinstance(value.get('last_ns'), int):
            firsts.append(value['first_ns'])
            lasts.append(value['last_ns'])
    problems += ['a client process exited with %s' % code for code in exits if code]
    found, errors, short, examples, latencies = 0, 0, 0, [], []
    for index, nanoseconds, ids, error in samples:
        latencies.append(nanoseconds / 1000)
        if error is None:
            try:
                checked = dataset.check_ids(ids, data.k, data.count)
            except ValueError as failure:
                error = str(failure)
            else:
                found += dataset.hits(checked, data.relevant[index], data.k)
                short += int(len(checked) < data.k)
        if error is not None:
            errors += 1
            if len(examples) < 3:
                examples.append(dict(query=index, error=error[:300]))
    count = len(samples)
    seconds = window(firsts, lasts)
    cpus = min(level, len(os.sched_getaffinity(0)))
    utilization = 100 * cpu / (seconds * cpus) if seconds and cpus else None
    return dict(ef=ef, connections=level, requests=count, expected_requests=expected, errors=errors, error_examples=examples, problems=problems,
                valid=not errors and not problems and count == expected, recall=found / (data.k * count) if count else None, hits=found,
                short_replies=short, seconds=seconds, wall_seconds=wall,
                successful_requests_per_s=(count - errors) / seconds if seconds else None, latency_us=percentiles(latencies),
                client_cpu_seconds=cpu, client_cpus=cpus, client_utilization_pct=utilization,
                client_limited=utilization is not None and utilization >= CLIENT_LIMIT_PCT,
                client_cpu_us_per_request=1e6 * cpu / count if count else None)


def timed(client, ef, requests, level, data, passes, folder):
    folder.mkdir(parents=True)
    total = len(requests) * passes
    order = [number % len(requests) for number in range(total)]
    shares = [[(index, requests[index]) for index in order[connection::level]] for connection in range(level)]
    context = multiprocessing.get_context('fork')
    barrier = context.Barrier(level + 1)
    paths = [folder / ('connection-%d.json' % connection) for connection in range(level)]
    processes = [context.Process(target=worker, args=(client, ef, shares[connection], paths[connection], barrier)) for connection in range(level)]
    for process in processes:
        process.start()
    try:
        barrier.wait(timeout=BARRIER_SECONDS)
        started = time.perf_counter()
        for process in processes:
            process.join()
        wall = time.perf_counter() - started
    finally:
        for process in processes:
            if process.is_alive():
                process.terminate()
                process.join()
    return score(paths, [process.exitcode for process in processes], data, ef, level, total, wall)


def exact_check(engine, data, count):
    if not engine.exact_supported:
        return dict(supported=False, note='an HNSW field of the search index has no exact mode; the recall floor of the sweep checks its answers')
    requests = (engine.exact_requests() or [])[:count]
    client = engine.client
    connection = client.connect()
    found = 0
    try:
        client.exact(connection)
        for index, request in enumerate(requests):
            found += dataset.hits(dataset.check_ids(client.ask(connection, request), data.k, data.count), data.relevant[index], data.k)
    finally:
        client.close(connection)
    recall = found / (data.k * len(requests)) if requests else None
    if recall is not None and recall < EXACT_FLOOR:
        raise RuntimeError('the exact search of %s reaches recall %.4f against the prepared neighbours, below %g: the distance, the vector encoding or '
                           'the neighbours disagree' % (engine.target, recall, EXACT_FLOOR))
    return dict(supported=True, queries=len(requests), recall=recall)


def sweep(engine, data, args, folder):
    biggest = max(args.ef)
    started = time.perf_counter()
    errors = drive(engine.client, biggest, engine.requests(biggest), data.query_count)
    warm = dict(ef=biggest, requests=data.query_count, errors=errors, seconds=time.perf_counter() - started)
    points = []
    for ef in args.ef:
        requests = engine.requests(ef)
        for level in args.connections:
            missed = drive(engine.client, ef, requests, args.warmup) if args.warmup else 0
            point = timed(engine.client, ef, requests, level, data, args.passes, folder / ('ef-%d-connections-%d' % (ef, level)))
            point['warmup'] = dict(requests=args.warmup, errors=missed)
            points.append(point)
    return warm, points


def floor_check(points, args):
    first = [point for point in points if point['ef'] == max(args.ef) and point['connections'] == min(args.connections)]
    if first and (first[0]['recall'] or 0) < RECALL_FLOOR:
        raise RuntimeError('recall %.4f at ef %d is below %g: the ids, the vectors or the neighbours are wrong' % (first[0]['recall'] or 0, max(args.ef),
                                                                                                                  RECALL_FLOOR))


class Gates:
    def __init__(self, args):
        design = json.loads((BENCH / 'testbed/design.json').read_text())['gates']
        self.args, self.cpus = args, sorted(exam_metrics.cpu_set(args.server_cpus))
        self.cool, self.idle, self.sample = design['cool_temp_c'], design['min_idle'], design['sample_seconds']
        self.reader = exam_metrics.Reader(chip=design['sensor_chip'], label=design['sensor_label'])
        self.ended = None

    def wait(self):
        started = time.monotonic()
        rest_until = self.ended + self.args.rest if self.ended is not None else started
        self.reader.sample()
        stable = None
        while True:
            time.sleep(self.sample)
            sample = self.reader.sample()
            now = time.monotonic()
            package = sample.get('package') or {}
            celsius = package.get('celsius') if package.get('available') else None
            idle = [(sample.get('idle_pct') or {}).get('cpu%d' % cpu) for cpu in self.cpus]
            quiet = all(value is not None and value >= self.idle for value in idle)
            cool = celsius is None or celsius <= self.cool
            seen = dict(celsius=celsius, sensor=bool(package.get('available')), server_idle_pct=[None if value is None else round(value, 1) for value in idle])
            if now >= rest_until and quiet and cool:
                stable = now if stable is None else stable
            else:
                stable = None
            if stable is not None and now - stable >= self.args.gate_stable:
                return dict(seen, met=True, waited_seconds=round(now - started, 1))
            if now - started >= self.args.gate_wait:
                why = [text for text, bad in (('resting', now < rest_until), ('the server CPUs are busy', not quiet),
                                              ('the package is above %g C' % self.cool, not cool)) if bad]
                return dict(seen, met=False, waited_seconds=round(now - started, 1), reason=', '.join(why) or 'not stable for long enough')

    def finished(self):
        self.ended = time.monotonic()


def run_case(target, rep, order, args, data, eski_image, gates):
    folder = args.out / ('rep-%d-%s' % (rep, target))
    folder.mkdir()
    row = dict(rep=rep, target=target, label=LABELS[target], order=list(order))
    engine = ENGINES[target](target, args, data, folder, eski_image)
    try:
        row['gate'] = gates.wait()
        engine.start()
        row['engine'] = engine.describe()
        row['memory_empty'] = engine.memory(False)
        row['build'] = engine.build()
        row['memory_built'] = engine.memory(True)
        row['disk'] = engine.disk()
        row['exact'] = exact_check(engine, data, args.exact)
        row['warmup'], row['sweep'] = sweep(engine, data, args, folder)
        row['memory_served'] = engine.memory(True)
        row['timed_errors'] = sum(point['errors'] for point in row['sweep'])
        row['invalid_points'] = sum(1 for point in row['sweep'] if not point['valid'])
        floor_check(row['sweep'], args)
    except KeyboardInterrupt:
        row['error'] = 'interrupted'
        raise
    except (Exception, SystemExit) as error:
        row['error'] = '%s: %s' % (type(error).__name__, str(error)[:3000])
    finally:
        try:
            row['stopped'] = engine.stop()
        except (Exception, SystemExit) as error:
            row['stop_error'] = '%s: %s' % (type(error).__name__, str(error)[:500])
        gates.finished()
    return row


def stat(values, planned):
    present = [value for value in values if isinstance(value, (int, float)) and not isinstance(value, bool)]
    return dict(median=reference_run.middle(present), spread=reference_run.spread(present), valid=len(present), planned=planned)


def per_vector(row, before, after, field, count):
    empty, full = (row.get(before) or {}).get(field), (row.get(after) or {}).get(field)
    if isinstance(empty, int) and isinstance(full, int) and count:
        return (full - empty) / count
    return None


def memory_per_vector(row, count):
    return per_vector(row, 'memory_empty', 'memory_served', 'resident', count)


def operating_point(points, target):
    measured = [point for point in points if point['valid'] and point['recall'] is not None and point['throughput']['median'] is not None]
    reached = [point for point in measured if point['recall'] >= target - RECALL_SLACK]
    if reached:
        best = max(reached, key=lambda point: (point['throughput']['median'], -point['ef']))
        return dict(reached=True, ef=best['ef'], recall=best['recall'], throughput=best['throughput'], p50=best['p50'], p99=best['p99'],
                    client_limited=best['client_limited'])
    if not measured:
        return dict(reached=False, reason='no valid measurement in the sweep, so recall %s was not reached' % recall_key(target))
    top = max(measured, key=lambda point: (point['recall'], -point['ef']))
    largest, planned = max(point['ef'] for point in measured), max(point['ef'] for point in points)
    found = dict(reached=False, best_recall=top['recall'], best_ef=top['ef'], largest_ef=largest)
    if largest < planned:
        return dict(found, reason='recall %s was not reached up to ef %d, and the sweep has no valid measurement above that, up to its largest ef %d '
                                  '(best %.4f at ef %d)' % (recall_key(target), largest, planned, top['recall'], top['ef']))
    return dict(found, reason='%s %s in the sweep up to ef %d (best %.4f at ef %d)' % (UNREACHED, recall_key(target), largest, top['recall'], top['ef']))


def aggregate(rows, targets, efs, levels, count):
    result = {}
    for target in targets:
        mine = [row for row in rows if row['target'] == target]
        good = [row for row in mine if not row.get('error')]
        planned = len(mine)
        points = []
        for level in levels:
            for ef in efs:
                found = [point for row in good for point in row.get('sweep') or [] if point['ef'] == ef and point['connections'] == level and point['valid']]
                points.append(dict(ef=ef, connections=level, recall=reference_run.middle([point['recall'] for point in found]),
                                   throughput=stat([point['successful_requests_per_s'] for point in found], planned),
                                   p50=stat([point['latency_us'].get('p50') for point in found], planned),
                                   p99=stat([point['latency_us'].get('p99') for point in found], planned),
                                   client_limited=sum(1 for point in found if point['client_limited']),
                                   short_replies=sum(point.get('short_replies') or 0 for point in found),
                                   client_cpu_us_per_request=reference_run.middle([point['client_cpu_us_per_request'] for point in found]),
                                   valid=len(found), planned=planned))
        operating = {recall_key(target_recall): {str(level): operating_point([point for point in points if point['connections'] == level], target_recall)
                                                 for level in levels} for target_recall in RECALLS}
        result[target] = dict(label=LABELS[target], planned=planned, failed=[dict(rep=row['rep'], error=row['error']) for row in mine if row.get('error')],
                              build=stat([(row.get('build') or {}).get('seconds') for row in good], planned),
                              load=stat([(row.get('build') or {}).get('load_seconds') for row in good], planned),
                              index=stat([(row.get('build') or {}).get('index_seconds') for row in good], planned),
                              memory_per_vector=stat([memory_per_vector(row, count) for row in good], planned),
                              built_working_set_per_vector=stat([per_vector(row, 'memory_empty', 'memory_built', 'working_set', count) for row in good],
                                                                planned),
                              peak=stat([(row.get('memory_built') or {}).get('peak') for row in good], planned),
                              disk_bytes=stat([(row.get('disk') or {}).get('bytes') for row in good], planned),
                              exact_recall=reference_run.middle([(row.get('exact') or {}).get('recall') for row in good]),
                              gates_unmet=sum(1 for row in mine if (row.get('gate') or {}).get('met') is False),
                              points=points, operating=operating)
    return result


def failure_reasons(found):
    return ['failed in repetition %d: %s' % (item['rep'], item['error'][:300]) for item in found.get('failed') or []]


def plain_cell(found, field):
    figure = found[field]
    reasons = [] if figure['median'] is not None else failure_reasons(found) or ['no valid measurement']
    return dict(median=figure['median'], spread=figure['spread'], valid=figure['valid'], planned=figure['planned'], client_limited=0, reasons=reasons)


def point_cell(found, target_recall, level, field):
    point = found['operating'][recall_key(target_recall)][str(level)]
    if not point['reached']:
        return dict(median=None, spread=None, valid=0, planned=found['planned'], client_limited=0, reasons=[point['reason']] + failure_reasons(found))
    figure = point[field]
    return dict(median=figure['median'], spread=figure['spread'], valid=figure['valid'], planned=figure['planned'],
                client_limited=point['client_limited'], reasons=[])


def cells(result, levels):
    found = []
    for mine in ESKI_TARGETS:
        if mine not in result:
            continue
        targets = [mine] + [target for target in COMPETITORS if target in result]
        for text, quantity, unit, field in (('build until queryable', 'seconds', 's', 'build'),
                                            ('memory per vector while serving, anonymous plus mapped pages', 'bytes', 'bytes', 'memory_per_vector')):
            case = '%s, %s' % (INTERFACES[mine], text)
            found.append(dict(case=case, name=case, quantity=quantity, unit=unit, higher=False, target_recall=None,
                              values={('eski' if target == mine else target): plain_cell(result[target], field) for target in targets}))
        for target_recall in RECALLS:
            for level in levels:
                for quantity, unit, higher, text in (('throughput', 'requests/s', True, 'throughput at recall %s, %s'),
                                                     ('p99', 'us', False, 'p99 at the recall %s operating point, %s')):
                    case = '%s, %s' % (INTERFACES[mine], text % (recall_key(target_recall), connections_text(level)))
                    found.append(dict(case=case, name=case, quantity=quantity, unit=unit, higher=higher, target_recall=target_recall,
                                      values={('eski' if target == mine else target): point_cell(result[target], target_recall, level, quantity)
                                              for target in targets}))
    return found


def eski_container(args):
    if not args.eski_image_result:
        return None, dict(native=True, reason='no --eski-image-result was given, so native Eski runs beside containerised competitors')
    found, reason = stock_image.usable(args.eski_image_result)
    if found is None:
        return None, dict(native=True, reason=reason + '; native Eski runs beside containerised competitors')
    if found.get('native_sha256') != stock_image.sha(args.server):
        return None, dict(native=True, reason='the image holds the binary %s and this step was given %s; native Eski runs beside containerised '
                                              'competitors' % (found.get('native_sha256'), stock_image.sha(args.server)))
    return found['image_id'], dict(native=False, image_id=found['image_id'], differs=found.get('differs'), result=str(args.eski_image_result))


def timed_targets(args, summary, targets):
    if not args.reference_run:
        return list(targets)
    try:
        source = reference_run.opened(args.reference_run)
        reason = reference_run.search_cover(reference_run.summaries(source, args.reference_step), summary, SETTINGS)
    except Exception as error:
        source, reason = None, '%s: %s' % (type(error).__name__, error)
    if reason:
        summary['reference_not_used'] = dict(run=str(args.reference_run), step=args.reference_step, reason=reason,
                                             note='the competitors were measured in this step instead')
        return list(targets)
    summary['competitors_from_reference'] = dict(run=source.name, path=str(args.reference_run), step=args.reference_step,
                                                 cpu_model=reference_run.run_cpu_model(source))
    return [target for target in targets if target in ESKI_TARGETS]


def settings(args, pins, data):
    source = pins['dataset']
    return dict(dataset=data.name, dataset_title=data.title, dataset_sha256=data.manifest_sha256, dimensions=data.dim, metric=data.metric,
                dataset_source=dict(repository=source['repository'], revision=source['revision'],
                                    files=[dict(path=row['path'], sha256=row['sha256'], bytes=row['bytes']) for row in source['files']]),
                truth_files=data.truth_files, split=data.manifest.get('split'), truth=data.manifest.get('truth'), recall_rule=dataset.RECALL,
                vectors=data.count, queries=data.query_count, k=K, m=M, ef_construction=EF_CONSTRUCTION, ef_search=list(args.ef),
                connections=list(args.connections), passes=args.passes, warmup=args.warmup, exact=args.exact, repetitions=args.repetitions,
                recall_targets=list(RECALLS), competitor_images={key: args.images.get(key) or None for key in IMAGE_KEYS},
                image_names={key: dataset.image_reference(entry) for key, entry in pins['images'].items()},
                server_cpus=args.server_cpus, server_cpu_count=len(exam_metrics.cpu_set(args.server_cpus)), server_memory=args.server_memory,
                maxmemory=str(args.maxmemory), client_cpus=sorted(os.sched_getaffinity(0)))


def fairness(summary):
    native = (summary.get('eski_container') or {}).get('native')
    names = summary.get('image_names') or {}
    cores = summary['server_cpu_count']
    return {
        'cpus and memory': ('every engine runs alone on the server CPUs %s with a memory and swap cap of %s, the client on the client CPUs %s and the '
                            'controller of the run elsewhere; %s' % (summary['server_cpus'], summary['server_memory'],
                                                                     ','.join(map(str, summary['client_cpus'])),
                                                                     'Eski runs natively, so its CPU set is the same and its memory cap is only maxmemory '
                                                                     '(%s)' % summary['eski_container']['reason'] if native else
                                                                     'Eski runs in the exam\'s container of the qualified binary with the same cap')),
        'build parameters': ('HNSW with M %d and construction ef %d on every engine: FT.CREATE M and EF_CONSTRUCTION, VADD M and EF, the Qdrant '
                             'hnsw_config m and ef_construct, the pgvector index options m and ef_construction; Eski\'s HNSW, the Redis '
                             'documentation of FT.CREATE and VADD and pgvector\'s source give the bottom layer twice M links, while Qdrant\'s '
                             'reference describes m only as the edges per node; Qdrant is asked for one segment (default_segment_number 1 and a '
                             'maximum segment size of twice the vectors) so that its vectors sit in one graph as on the other engines, and its '
                             'build records the segments it kept, which can include an empty appendable one' % (M, EF_CONSTRUCTION)),
        'distance and precision': ('cosine on every engine (DISTANCE_METRIC COSINE, vector sets, Qdrant Cosine, pgvector vector_cosine_ops); '
                                   'float32 vectors without quantization (FLOAT32, VADD NOQUANT, Qdrant with no quantization config, pgvector '
                                   'vector)'),
        'data': ('the same %d vectors of %s and the same %d queries go to every engine; recall@%d is counted against exact neighbours: %s'
                 % (summary['vectors'], summary['dataset_title'], summary['queries'], K, dataset.RECALL)),
        'search parameter': ('the sweep sets the search-time ef to %s: FT.SEARCH EF_RUNTIME, VSIM EF, Qdrant hnsw_ef and pgvector hnsw.ef_search; '
                             'pgvector accepts hnsw.ef_search up to %d, so no sweep goes beyond it; an operating point is the measured ef with the '
                             'highest throughput whose recall reaches the target, and an engine that never reaches a target in the sweep has none'
                             % (', '.join(map(str, summary['ef_search'])), PG_MAX_EF)),
        'loading': ('each engine loads by its documented bulk path over one connection, every upload encoded before its clock starts, and is timed '
                    'until it answers queries from its index; vector sets index while they load: pipelined VADD builds the graph element by '
                    'element on both engines, so their load time is their build time; the other engines index after loading: pipelined HSET '
                    'then FT.CREATE until FT.INFO reports the index complete; pgvector COPY in binary form into a table whose vector column has '
                    'PLAIN storage, as the pgvector README advises, then CREATE INDEX and ANALYZE; Qdrant uploads of %d points with wait=true '
                    'into a collection created with indexing off (indexing_threshold 0), then, inside the clock, indexing_threshold set to '
                    'its documented default of %d KB, timed until the collection is green with every vector indexed or has stayed green and '
                    'unchanged for %d s, which ends the build where that state began and records how many vectors were indexed; Qdrant\'s '
                    'bulk-upload page suggests two to four parallel upload streams, and the step uses one, as for every engine'
                    % (UPLOAD_BATCH, QDRANT_INDEXING_KB, STABLE_GREEN)),
        'memory': ('memory per vector is the growth of the engine\'s resident memory from the empty server to the end of its sweep, divided by '
                   'the vectors: for a container the anonymous pages of its cgroup plus the file pages a process maps (memory.stat anon plus '
                   'file_mapped), which counts Qdrant\'s memory-mapped vectors and graph and PostgreSQL\'s shared buffers once each, counts '
                   'any other file a process maps, whatever it holds, and leaves out page cache that no process maps, such as the operating '
                   'system\'s copies of PostgreSQL\'s table and index files; for native Eski its VmRSS; it is read after the sweep, when every engine has served every query; the working set after the '
                   'build (memory.current less inactive file pages) and the cgroup peak are kept beside it as context'),
        'versions': ('Qdrant from %s and pgvector from %s, pinned by digest in bench/vectordb/pins.json; pgvector runs on PostgreSQL 18 rather '
                     'than 19, because PostgreSQL 19.0, out on 19 November 2026, changed how index access methods such as pgvector\'s HNSW '
                     'declare their handlers and no pgvector release names PostgreSQL 19 as supported yet; Redis is the exam\'s pinned '
                     'redis-search image, Redis 8.12.0, the newest stable Redis release on 1 December 2026 and the version every Redis '
                     'search step of the exam compares with' % (names.get('qdrant') or 'an image without a pinned digest',
                                               names.get('pgvector') or 'an image without a pinned digest')),
        'durability': '; '.join('%s: %s' % (LABELS[target], DURABILITY[target]) for target in TARGETS),
        'client': ('one client per protocol, written on the standard library and run as one process per connection on the client CPUs: RESP for '
                   'Eski and Redis, HTTP/1.1 with JSON on a kept connection for the Qdrant REST query API, and the PostgreSQL protocol with a '
                   'prepared statement and the query vector as a binary parameter for pgvector; every request is encoded before timing, the client '
                   'CPU time is measured, and a level whose client processes used %d%% or more of their CPUs is marked client limited'
                   % CLIENT_LIMIT_PCT),
        'warm-up and repetitions': ('after the build every query runs once at the largest ef, and %d requests run at each setting before it is '
                                    'timed; each setting times %d passes over the queries at %s; %d repetitions rebuild every engine from an '
                                    'empty server, in an order that reverses each repetition, and spreads are the range over the median'
                                    % (summary['warmup'], summary['passes'], ' and '.join(connections_text(level) for level in summary['connections']),
                                       summary['repetitions'])),
        'gates': ('before each engine starts the step waits for %g s of rest after the previous one and for the package temperature and the idle '
                  'share of the server CPUs that the stock exam\'s design requires, steady for %g s and at most %g s; a gate that is not met is '
                  'recorded with its case' % (summary['rest'], summary['gate_stable'], summary['gate_wait'])),
        'checks': ('an engine\'s case fails, and none of its figures count, when its exact search (VSIM TRUTH, Qdrant exact, a pgvector '
                   'sequential scan) reaches a recall below %g or its recall at the largest ef is below %g; a timed setting in which a request '
                   'fails or a reply names an unknown or repeated id or more than %d ids is not valid: it is left out of the figures and the '
                   'step exits 1; a reply with fewer than %d ids counts its missing ids as misses and is counted in short_replies'
                   % (EXACT_FLOOR, RECALL_FLOOR, K, K)),
        'limits': ('every engine has %d server CPU%s, so the step measures %s, not how the engines scale: Qdrant and PostgreSQL run several '
                   'threads or processes and are built to use more cores, and their multi-core throughput is not shown; Redis runs each VSIM '
                   'in a background thread unless NOTHREAD is given, a hand-off per query that gains nothing on a single server CPU and that '
                   'the step leaves as a user gets it, while Eski, with its default of no compute threads, answers VSIM on its main thread; '
                   '%d of the 1,000,000 vectors of the set are used, the clients are closed-loop on a static index, the queries are '
                   'unfiltered, and Qdrant is driven over REST, not gRPC'
                   % (cores, '' if cores == 1 else 's', 'single-core efficiency' if cores == 1 else 'efficiency on %d cores' % cores,
                      summary['vectors'])),
        'left out': ('a filtered query shape is left out: the four engines filter in incomparable ways (the search index chooses between a '
                     'brute-force pass over the filtered set and graph batches, vector sets filter during the walk with an effort cap, Qdrant uses '
                     'its payload index inside the graph, and pgvector filters the rows its index scan returns), so one recall target would '
                     'compare different algorithms rather than engines; a second, classic dataset is left out to keep the step within two hours'),
    }


def markdown(summary):
    lines = ['# Vector databases on %s' % summary.get('dataset_title', 'no dataset'), '']
    if summary.get('error'):
        lines += ['The step failed: %s' % summary['error'], '']
    lines += ['%s vectors, %s queries, recall@%d, connections %s, %s repetitions.' % (summary.get('vectors'), summary.get('queries'), K,
                                                                                      summary.get('connections'), summary.get('repetitions')), '']
    for name, text in (summary.get('fairness') or {}).items():
        lines.append('- %s: %s' % (name, text))
    result = summary.get('aggregate') or {}
    lines += ['', '## Operating points', '', '| Engine | Connections | Target | ef | Recall | Requests/s | p50 us | p99 us | Client limited |',
              '| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |']
    for target, found in result.items():
        for target_recall, levels in found['operating'].items():
            for level, point in levels.items():
                if point['reached']:
                    lines.append('| %s | %s | %s | %d | %.4f | %.1f | %.0f | %.0f | %d |' % (
                        found['label'], level, target_recall, point['ef'], point['recall'], point['throughput']['median'],
                        point['p50']['median'] or 0, point['p99']['median'] or 0, point['client_limited']))
                else:
                    lines.append('| %s | %s | %s | | | %s | | | |' % (found['label'], level, target_recall, point['reason']))
    lines += ['', '## Build and memory', '', '| Engine | Build s | Load s | Index s | Memory per vector while serving B | Working set per vector after the build B | '
              'Peak B | Disk B | Exact recall | Gates unmet | Failed |', '| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |']
    for target, found in result.items():
        lines.append('| %s | %s | %s | %s | %s | %s | %s | %s | %s | %d | %s |' % (
            found['label'], *(figure(found[field]['median']) for field in ('build', 'load', 'index', 'memory_per_vector', 'built_working_set_per_vector',
                                                                           'peak', 'disk_bytes')),
            figure(found['exact_recall']), found['gates_unmet'], '; '.join(failure_reasons(found)).replace('|', '/')))
    lines += ['', '## Sweep', '', '| Engine | ef | Connections | Recall | Requests/s | p50 us | p99 us | Valid |', '| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |']
    for target, found in result.items():
        for point in found['points']:
            lines.append('| %s | %d | %d | %s | %s | %s | %s | %d/%d |' % (found['label'], point['ef'], point['connections'], figure(point['recall']),
                                                                           figure(point['throughput']['median']), figure(point['p50']['median']),
                                                                           figure(point['p99']['median']), point['valid'], point['planned']))
    return '\n'.join(lines) + '\n'


def figure(value):
    if value is None:
        return ''
    if isinstance(value, float):
        return '%.4g' % value
    return str(value)


def parse(argv=None):
    parser = argparse.ArgumentParser(description='Eski\'s search index and vector sets against Redis 8 with the same commands, Qdrant and pgvector on a '
                                     'prepared text-embedding dataset: every engine builds an HNSW index with the same parameters on the same server '
                                     'CPUs and memory cap, the search ef is swept at one and many connections, every reply is scored for recall@10 '
                                     'against exact neighbours, and the operating points at recall 0.95 and 0.99 are the settings with the highest '
                                     'throughput that reach them.')
    parser.add_argument('--server', type=Path, required=True, help='the qualified native Eski binary')
    parser.add_argument('--eski-image-result', type=Path, help='the result of bench/stock_image.py; Eski runs in that container when it holds the binary')
    parser.add_argument('--image', action='append', default=[], help='KEY=IMAGE for redis-search, qdrant and pgvector, as the preflight resolved them')
    parser.add_argument('--pins', type=Path, default=dataset.PINS)
    parser.add_argument('--data-root', type=Path, default=dataset.DATA_ROOT)
    parser.add_argument('--server-cpus', required=True)
    parser.add_argument('--port', type=int, required=True, help='first of two loopback ports')
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--vectors', type=int, default=100000)
    parser.add_argument('--queries', type=int, default=1000)
    parser.add_argument('--passes', type=int, default=2)
    parser.add_argument('--warmup', type=int, default=100)
    parser.add_argument('--ef', default=DEFAULT_EF)
    parser.add_argument('--repetitions', type=int, default=2)
    parser.add_argument('--connections', default='1,8')
    parser.add_argument('--exact', type=int, default=20, help='queries of the exact self-check')
    parser.add_argument('--rest', type=float, default=30)
    parser.add_argument('--gate-wait', type=float, default=600)
    parser.add_argument('--gate-stable', type=float, default=10)
    parser.add_argument('--server-memory', default='8g')
    parser.add_argument('--maxmemory', default='6442450944')
    parser.add_argument('--targets', default=','.join(TARGETS))
    parser.add_argument('--build-timeout', type=int, default=14400)
    parser.add_argument('--start-timeout', type=int, default=300)
    reference_options(parser)
    args = parser.parse_args(argv)
    try:
        args.ef = sorted({int(value) for value in args.ef.split(',')})
        args.connections = sorted({int(value) for value in args.connections.split(',')})
    except ValueError:
        parser.error('--ef and --connections take comma-separated whole numbers')
    args.targets = [value for value in args.targets.split(',') if value]
    args.images = {}
    for item in args.image:
        key, separator, value = item.partition('=')
        if not separator or key not in IMAGE_KEYS:
            parser.error('--image takes KEY=IMAGE with KEY one of %s' % ', '.join(IMAGE_KEYS))
        args.images[key] = value
    if (min(args.ef) < K or min(args.connections) < 1 or args.passes < 1 or args.repetitions < 1 or args.vectors < 1 or args.queries < 1
            or args.warmup < 0 or args.exact < 0 or set(args.targets) - set(TARGETS) or not args.targets):
        parser.error('every ef must be at least %d, the counts positive and the targets among %s' % (K, ', '.join(TARGETS)))
    if max(args.ef) > PG_MAX_EF:
        parser.error('every ef must be at most %d, the largest hnsw.ef_search pgvector accepts, so that every engine sweeps the same settings'
                     % PG_MAX_EF)
    return args


def write_summary(path, summary):
    pending = path.with_name('.' + path.name + '.part')
    pending.write_text(json.dumps(summary, indent=1, default=repr) + '\n')
    pending.replace(path)


def main(argv=None):
    args = parse(argv)
    args.out = args.out.resolve()
    args.out.mkdir(parents=True)
    signal.signal(signal.SIGTERM, interrupted)
    report = args.out / 'summary.json'
    summary = dict(schema=SCHEMA, exit_code=1, started_at=time.time(), rest=args.rest, gate_wait=args.gate_wait, gate_stable=args.gate_stable, rows=[])
    try:
        pins = dataset.read_pins(args.pins)
        data = dataset.Dataset(args.data_root, pins, args.vectors, args.queries, K)
        summary.update(settings(args, pins, data))
        eski_image, summary['eski_container'] = eski_container(args)
        summary['targets'] = [target for target in TARGETS if target in args.targets]
        summary['timed_targets'] = timed_targets(args, summary, summary['targets'])
        summary['fairness'] = fairness(summary)
        write_summary(report, summary)
        gates = Gates(args)
        for rep in range(1, args.repetitions + 1):
            order = summary['timed_targets'] if rep % 2 else list(reversed(summary['timed_targets']))
            for target in order:
                summary['rows'].append(run_case(target, rep, order, args, data, eski_image, gates))
                write_summary(report, summary)
        summary['aggregate'] = aggregate(summary['rows'], summary['timed_targets'], args.ef, args.connections, data.count)
        summary['cells'] = cells(summary['aggregate'], args.connections)
        failures = ['%s repetition %d: %s' % (row['target'], row['rep'], row['error']) for row in summary['rows'] if row.get('error')]
        failures += ['%s repetition %d: %d timed errors in %d invalid settings' % (row['target'], row['rep'], row.get('timed_errors', 0),
                                                                                   row.get('invalid_points', 0))
                     for row in summary['rows'] if not row.get('error') and (row.get('timed_errors') or row.get('invalid_points'))]
        failures += ['%s repetition %d: %s' % (row['target'], row['rep'], row['stop_error']) for row in summary['rows'] if row.get('stop_error')]
        summary['failures'] = failures
        summary['exit_code'] = int(bool(failures))
    except KeyboardInterrupt:
        summary.update(error='interrupted', exit_code=130)
        raise
    except (Exception, SystemExit) as error:
        summary.update(error='%s: %s' % (type(error).__name__, error), exit_code=1)
        print(summary['error'], file=sys.stderr)
    finally:
        summary['finished_at'] = time.time()
        write_summary(report, summary)
        (args.out / 'report.md').write_text(markdown(summary))
    for failure in summary.get('failures') or []:
        print(failure, file=sys.stderr)
    return summary['exit_code']


if __name__ == '__main__':
    sys.exit(main())
