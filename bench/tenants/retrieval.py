import argparse
import json
import os
import random
import signal
import statistics
import struct
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import open_loop
from harness import Conn, Server, ServerError, cgroup_memory, cpu_seconds, encode, parse_info, process_status, sha256
from search_bench import VOCABULARY, normalize
from search_mixed import cpus, search_redis

SCHEMA = 'eski-shared-private-retrieval-v1'
INDEX = 'memory'
DIM = 128
TOPICS = 64
K = 10
PER_USER = 20
KINDS = ('knn', 'text', 'text-knn', 'read')
INDEXES = {'exact': ('FLAT', '6'), 'graph': ('HNSW', '10', 'M', '16', 'EF_CONSTRUCTION', '200')}
RULES = ['on', 'nopass', '~*', '&*', '+@all']
OWNER_LOGIN = ['--owners', 'yes', '--user', 'default', *RULES, 'owners:*', 'owner-shared', '--user', 'operator', *RULES, 'owner-shared', 'owner-operator']
ENGINES = {
    'eski-owners': dict(owners=True, what='Eski in owner mode: every request names its user, and the server shows it the shared documents and its own'),
    'eski-filter': dict(owners=False, what='Eski without owners: the application adds a tag filter with the user and the shared documents to every query'),
    'redis-filter': dict(owners=False, what='Redis with the same tag filter'),
}
FRACTIONS = (0.25, 0.5)
METHOD = ('Every user sees the shared documents and %d private ones. The documents that all other users hold are hidden from it, and their number grows on '
          'the same server from one level to the next while the visible documents stay the same. Four requests arrive in equal parts: the ten nearest '
          'documents, a text search sorted by a number, the ten nearest among the matches of a word, and one private document. A closed loop gives '
          'the throughput, then an even open loop offers a quarter and a half of what the slowest engine reached at that level, and latency counts '
          'from the time a request was due. With the exact index all engines must return the same documents. With the graph index the share of the '
          'exact ten is reported for each engine. In owner mode the raw replies to every request, and to commands that count, list or probe, must be '
          'the same bytes at every level. The application uses one login that may act for any user but is no operator, because an operator sees '
          'figures of the whole server.') % PER_USER
FAILURES = (RuntimeError, OSError, ServerError, EOFError, ValueError, KeyError, SystemExit)


class Memory:
    def __init__(self, shared, users, seed):
        self.shared, self.users, self.seed = shared, users, seed
        rng = random.Random(seed)
        self.centers = [[rng.uniform(-1, 1) for _ in range(DIM)] for _ in range(TOPICS)]

    def document(self, owner, number):
        rng = random.Random('%d:%s:%d' % (self.seed, owner, number))
        topic = rng.randrange(TOPICS)
        vector = struct.pack('<%df' % DIM, *(center + (noise - 128) / 160 for center, noise in zip(self.centers[topic], rng.randbytes(DIM))))
        words = [VOCABULARY[topic % len(VOCABULARY)], *rng.choices(VOCABULARY, k=11)]
        return dict(body=' '.join(words), num=rng.randrange(1 << 40), vec=vector)

    def key(self, owner, number):
        return 'doc:%s:%d' % (owner, number)

    def frames(self, owner, count, owners):
        scope = (['LABEL', 'AS', 'SHARED'] if owner == 'shared' else ['LABEL', 'AS', 'OWNER', owner]) if owners else []
        for number in range(count):
            row = self.document(owner, number)
            yield encode(scope + ['HSET', self.key(owner, number), 'body', row['body'], 'num', row['num'], 'owner', owner, 'vec', row['vec']])

    def base(self, owners):
        yield from self.frames('shared', self.shared, owners)
        for user in range(self.users):
            yield from self.frames('u%d' % user, PER_USER, owners)

    def hidden(self, start, end, owners):
        for number in range(start // PER_USER, end // PER_USER):
            yield from self.frames('other%d' % number, PER_USER, owners)

    def requests(self, count):
        rng = random.Random(self.seed + 1)
        found = []
        for number in range(count):
            user = 'u%d' % rng.randrange(self.users)
            word = rng.choice(VOCABULARY[:8])
            center = self.centers[rng.randrange(TOPICS)]
            vector = struct.pack('<%df' % DIM, *(value + (noise - 128) / 160 for value, noise in zip(center, rng.randbytes(DIM))))
            found.append((KINDS[number % len(KINDS)], user, word, vector, rng.randrange(PER_USER)))
        return found


def request_argv(memory, owners, request):
    kind, user, word, vector, number = request
    scope = ['LABEL', 'AS', 'OWNER', user] if owners else []
    mine = '' if owners else '@owner:{shared|%s}' % user
    if kind == 'read':
        return scope + ['HMGET', memory.key(user, number), 'body', 'num']
    if kind == 'text':
        return scope + ['FT.SEARCH', INDEX, ('%s @body:%s' % (mine, word)).strip(), 'SORTBY', 'num', 'ASC', 'NOCONTENT', 'LIMIT', '0', str(K), 'DIALECT', '2']
    chosen = ' '.join(part for part in (mine, '@body:%s' % word if kind == 'text-knn' else '') if part)
    return scope + ['FT.SEARCH', INDEX, '%s=>[KNN %d @vec $q AS d]' % ('(%s)' % chosen if chosen else '*', K), 'PARAMS', '2', 'q', vector, 'SORTBY', 'd', 'NOCONTENT',
                    'LIMIT', '0', str(K), 'DIALECT', '2']


def isolation_battery(memory, users=3):
    battery = []
    for number in range(users):
        scope = ['LABEL', 'AS', 'OWNER', 'u%d' % number]
        other = memory.key('other0', 0)
        for argv in (['DBSIZE'], ['KEYS', '*'], ['SCAN', '0', 'COUNT', '100000'], ['EXISTS', other], ['TYPE', other], ['HGETALL', other], ['TTL', other],
                     ['OBJECT', 'ENCODING', other], ['MEMORY', 'USAGE', memory.key('u%d' % number, 0)], ['INFO', 'keyspace'], ['FT._LIST'], ['FT.INFO', INDEX],
                     ['FT.SEARCH', INDEX, '*', 'LIMIT', '0', '0', 'DIALECT', '2'], ['FT.TAGVALS', INDEX, 'kind'],
                     ['FT.SEARCH', INDEX, '@body:%s' % VOCABULARY[0], 'WITHSCORES', 'NOCONTENT', 'LIMIT', '0', '50', 'DIALECT', '2'],
                     ['FT.AGGREGATE', INDEX, '*', 'GROUPBY', '0', 'REDUCE', 'COUNT', '0', 'AS', 'n', 'REDUCE', 'MAX', '1', '@num', 'AS', 'm'],
                     ['FT.EXPLAIN', INDEX, '@body:%s' % VOCABULARY[0]]):
            battery.append(scope + argv)
    return battery


def raw_replies(port, commands):
    found = open_loop.drive(port, [encode(argv) for argv in commands], 1, 0, schedule=[(0, index) for index in range(len(commands))])
    return [next(iter(found['replies'][index])) for index in range(len(commands))]


def ids(raw):
    reply = open_loop.parsed(raw)
    if isinstance(reply, ServerError):
        raise RuntimeError('a query was refused: %s' % reply)
    return normalize(reply)


def recall(requests, got, exact):
    shares = [len(set(mine[1:]) & set(best[1:])) / max(1, len(best) - 1) for request, mine, best in zip(requests, got, exact) if request[0] in ('knn', 'text-knn')]
    return statistics.fmean(shares)


class Engine:
    def __init__(self, args, name, index, folder):
        self.args, self.name, self.index, self.owners = args, name, index, ENGINES[name]['owners']
        if name == 'redis-filter':
            self.handle = search_redis('eski-retrieval-%d-%d' % (args.port, os.getpid()), args.image, args.port, folder, args.server_cpus, args.maxmemory)
        else:
            self.handle = Server(args.server, args.port, folder, ['--maxmemory', args.maxmemory, *(OWNER_LOGIN if self.owners else [])], cpus=args.server_cpus)
        self.conn, self.operator = Conn(args.port, timeout=1800), Conn(args.port, timeout=1800)
        if self.owners:
            self.operator.call('AUTH', 'operator', 'any')
        self.hidden = 0

    def load(self, frames):
        bad = [reply for reply in self.conn.pipeline(list(frames), window=256) if isinstance(reply, ServerError)]
        if bad:
            raise RuntimeError('loading failed: %s' % bad[0])

    def prepare(self, memory):
        self.memory = memory
        self.load(memory.base(self.owners))
        fields = ['body', 'TEXT', 'NOSTEM', 'num', 'NUMERIC', 'SORTABLE', *([] if self.owners else ['owner', 'TAG']), 'kind', 'TAG', 'vec', 'VECTOR',
                  INDEXES[self.index][0], INDEXES[self.index][1], 'TYPE', 'FLOAT32', 'DIM', str(DIM), 'DISTANCE_METRIC', 'L2', *INDEXES[self.index][2:]]
        scope = ['LABEL', 'AS', 'SHARED'] if self.owners else []
        if self.conn.call(*scope, 'FT.CREATE', INDEX, 'ON', 'HASH', 'PREFIX', '1', 'doc:', 'SCHEMA', *fields) != 'OK':
            raise RuntimeError('FT.CREATE failed')
        self.operator.call('FT.CONFIG', 'SET', 'TIMEOUT', '60000')
        self.settled()

    def grow(self, target):
        self.load(self.memory.hidden(self.hidden, target, self.owners))
        self.hidden = target
        self.settled()

    def settled(self):
        base = self.memory.shared + self.memory.users * PER_USER
        want = self.memory.shared + PER_USER if self.owners else base + self.hidden
        argv = (['LABEL', 'AS', 'OWNER', 'u0'] if self.owners else []) + ['FT.SEARCH', INDEX, '*', 'LIMIT', '0', '0', 'DIALECT', '2']
        end = time.monotonic() + 1800
        while self.conn.call(*argv) != [want]:
            if time.monotonic() > end:
                raise RuntimeError('the index did not reach %d documents' % want)
            time.sleep(0.05)

    def used_memory(self):
        info = parse_info(self.operator.call('INFO', 'memory'))
        status = process_status(self.handle.pid)
        return dict(used_memory=int(info['used_memory']), rss_bytes=status.get('VmRSS'), cgroup=cgroup_memory(self.handle.pid))

    def stop(self):
        self.conn.close()
        self.operator.close()
        self.handle.stop()


def verify_level(engine, requests, seen):
    commands = [request_argv(engine.memory, engine.owners, request) for request in requests]
    raw = raw_replies(engine.args.port, commands)
    row = dict(hidden=engine.hidden, checked=len(raw))
    if engine.owners:
        battery = isolation_battery(engine.memory)
        everything = raw + raw_replies(engine.args.port, battery)
        first = seen.setdefault('raw', everything)
        named = [repr(argv)[:200] for argv in commands + battery]
        row.update(isolation_checked=len(everything), refused=sum(reply.startswith(b'-') for reply in everything), changed_by_hidden=[named[index] for index in range(len(everything)) if everything[index] != first[index]])
    return raw, [ids(reply) for reply in raw], row


def run_window(args, engine, commands, raw, seconds, rate=None, repetition=1):
    frames = [encode(argv) for argv in commands]
    total = args.warmup + seconds
    schedule = open_loop.even_schedule(rate, total, len(frames), args.seed + repetition) if rate else None
    cpu, began = cpu_seconds(engine.handle.pid), time.monotonic()
    found = open_loop.Background(port=args.port, frames=frames, connections=args.connections, seconds=total, schedule=schedule, seed=args.seed + repetition,
                                 cpus={args.client_cpu}).result(total + 120)
    used = (cpu_seconds(engine.handle.pid) - cpu) / (time.monotonic() - began)
    if 'error' in found:
        return dict(offered_per_s=rate, valid=False, errors=[found['error']])
    low = found['began'] + int(args.warmup * 1000000000)
    row = open_loop.window_summary(found, low, found['finish'], [KINDS[index % len(KINDS)] for index in range(len(frames))])
    wrong, examples = open_loop.wrong_replies(found, lambda index, reply: reply == raw[index])
    errors = ['%d replies differ from the verified ones' % wrong] if wrong else []
    if row['client_limited']:
        errors.append('the client used its whole CPU')
    if rate and row['answered_per_s'] < open_loop.REACHED * rate:
        errors.append('the engine did not keep up with the offered rate')
    return dict(row, offered_per_s=rate, server_cpus_used=used, wrong_replies=wrong, wrong_examples=examples, errors=errors, valid=not errors)


def one_run(args, memory, requests, name, index, folder, exact, summary, repetition=0, offered=None):
    engine = Engine(args, name, index, folder)
    seen = {}
    try:
        engine.prepare(memory)
        commands = [request_argv(memory, engine.owners, request) for request in requests]
        for level in args.levels:
            engine.grow(level)
            raw, got, row = verify_level(engine, requests, seen)
            row.update(engine=name, index=index, repetition=repetition)
            if index == 'exact':
                best = exact.setdefault(level, got)
                row['different'] = sum(mine != other for mine, other in zip(got, best))
            else:
                row['different'] = sum(mine != other for request, mine, other in zip(requests, got, exact[level]) if request[0] in ('text', 'read'))
                row['recall_at_10'] = recall(requests, got, exact[level])
            row['passed'] = not row['different'] and not row.get('changed_by_hidden')
            summary['verification'].append(row)
            if not row['passed']:
                raise RuntimeError('%s with the %s index and %d hidden documents gave other replies: %s' % (name, index, level, json.dumps(row)[:1500]))
            if args.verify_only:
                continue
            base = dict(engine=name, index=index, hidden=level, repetition=repetition)
            if offered is None:
                window = run_window(args, engine, commands, raw, args.seconds)
                if window.get('wrong_replies') or 'answered_per_s' not in window:
                    raise RuntimeError('the capacity of %s is unknown: %s' % (name, window['errors']))
                summary['capacity'].append(dict(base, per_s=window['answered_per_s']))
                continue
            for fraction in (None, *FRACTIONS):
                rate = fraction and round(fraction * offered[(index, level)], 3)
                summary['rows'].append(dict(base, fraction=fraction, memory=engine.used_memory(), **run_window(args, engine, commands, raw, args.seconds, rate, repetition)))
    finally:
        engine.stop()


def medians(rows):
    groups = {}
    for row in rows:
        if row['valid']:
            groups.setdefault((row['index'], row['hidden'], row['engine'], row['fraction']), []).append(row)
    table = []
    for (index, hidden, name, fraction), part in groups.items():
        entry = dict(index=index, hidden=hidden, engine=name, fraction=fraction, repetitions=len(part), answered_per_s=statistics.median(row['answered_per_s'] for row in part))
        for kind in KINDS:
            for percent in ('p50', 'p99', 'p99.9'):
                entry['%s_%s_ms' % (kind, percent)] = statistics.median(row['by_kind'][kind]['latency_ms'][percent] for row in part)
        table.append(entry)
    return table


def interrupted(number, frame):
    raise KeyboardInterrupt


def main():
    parser = argparse.ArgumentParser(description='Retrieval over shared knowledge and private history while the documents of other users grow: Eski in owner '
                                     'mode against a filter that the application adds, on Eski and on Redis, with the same documents returned.')
    parser.add_argument('--server', type=Path, required=True)
    parser.add_argument('--image', help='the image ID of the Redis server with search; without it its row is left out')
    parser.add_argument('--server-cpus', required=True)
    parser.add_argument('--client-cpus', required=True)
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--shared', type=int, default=5000)
    parser.add_argument('--users', type=int, default=100, help='the users that send requests')
    parser.add_argument('--levels', default='0,10000,100000', help='documents of other users, in growing order')
    parser.add_argument('--indexes', default=','.join(INDEXES))
    parser.add_argument('--requests', type=int, default=400)
    parser.add_argument('--connections', type=int, default=8)
    parser.add_argument('--seconds', type=int, default=20)
    parser.add_argument('--warmup', type=int, default=3)
    parser.add_argument('--repetitions', type=int, default=3)
    parser.add_argument('--seed', type=int, default=233)
    parser.add_argument('--maxmemory', default='6442450944')
    parser.add_argument('--verify-only', action='store_true', help='compare the replies of every engine at every level, with no timing')
    args = parser.parse_args()
    args.levels = [int(level) for level in args.levels.split(',')]
    indexes = args.indexes.split(',')
    if args.levels != sorted(set(args.levels)) or any(level % PER_USER for level in args.levels) or indexes[0] != 'exact' or set(indexes) - set(INDEXES):
        parser.error('--levels must grow in multiples of %d, and --indexes must begin with exact' % PER_USER)
    client = cpus(args.client_cpus)
    if set(client) & set(cpus(args.server_cpus)):
        parser.error('server and client CPUs must differ')
    args.client_cpu = client[0]
    signal.signal(signal.SIGTERM, interrupted)
    args.out = args.out.resolve()
    args.out.mkdir(parents=True)
    names = [name for name in ENGINES if name != 'redis-filter' or args.image]
    memory = Memory(args.shared, args.users, args.seed)
    requests = memory.requests(args.requests)
    summary = dict(schema=SCHEMA, method=METHOD, timed=not args.verify_only, exit_code=1, binary_sha256=sha256(args.server), image=args.image,
                   engines={name: ENGINES[name]['what'] for name in names}, shared=args.shared, users=args.users, per_user=PER_USER, dim=DIM, levels=args.levels,
                   requests=args.requests, connections=args.connections, server_cpus=args.server_cpus, client_cpu=args.client_cpu, seed=args.seed,
                   verification=[], capacity=[], offered=[], rows=[])

    def save():
        (args.out / 'summary.json').write_text(json.dumps(summary, indent=1) + '\n')
    try:
        exact = {}
        for index in indexes:
            for name in names:
                one_run(args, memory, requests, name, index, args.out / ('first-%s-%s' % (index, name)), exact, summary)
                save()
        if not args.verify_only:
            offered = {}
            for row in summary['capacity']:
                place = (row['index'], row['hidden'])
                offered[place] = min(offered.get(place, row['per_s']), row['per_s'])
            summary['offered'] = [dict(index=index, hidden=hidden, slowest_per_s=rate) for (index, hidden), rate in offered.items()]
            for repetition in range(1, args.repetitions + 1):
                for index in indexes:
                    shift = (repetition - 1) % len(names)
                    for name in names[shift:] + names[:shift]:
                        one_run(args, memory, requests, name, index, args.out / ('rep-%d-%s-%s' % (repetition, index, name)), exact, summary, repetition, offered)
                        save()
            summary['medians'] = medians(summary['rows'])
            summary['exclusions'] = [{key: row[key] for key in ('engine', 'index', 'hidden', 'repetition', 'fraction', 'errors')} for row in summary['rows'] if not row['valid']]
        wrong = sum(row.get('wrong_replies') or 0 for row in summary['rows'])
        summary['exit_code'] = int(bool(wrong) or not (args.verify_only or summary['medians']))
    except FAILURES as error:
        summary['error'] = '%s: %s' % (type(error).__name__, error)
        print(summary['error'], file=sys.stderr)
    finally:
        save()
    return summary['exit_code']


if __name__ == '__main__':
    sys.exit(main())
