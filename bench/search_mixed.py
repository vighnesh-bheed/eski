import argparse
import json
import os
import random
import statistics
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import open_loop
import search_bench
from harness import SERVER_MEMORY, Conn, Container, Server, ServerError, cgroup_memory, cpu_seconds, encode, parse_info, process_status, sha256
from search_bench import HASH, TAGS, VOCABULARY, Corpus, blob, normalize

SCHEMA = 'eski-search-mixed-v1'
INDEX = 'mixed'
SCHEME = ['--label-levels', 'UNCLASSIFIED,CONFIDENTIAL,SECRET', '--label-compartments', 'A,B', '--label-trust-levels', 'WEB,VETTED']
LOGIN = ['--user', 'default', 'on', 'nopass', '~*', '&*', '+@all']
MODES = {
    'off': dict(args=[], read=[], define=[], top=[], seen=[[]], hidden=[]),
    'labelled': dict(args=SCHEME + LOGIN + ['clearance:*', 'trust:*'], read=['LABEL', 'AS', 'SECRET//A'], define=['LABEL', 'AS', 'UNCLASSIFIED'],
                     top=['LABEL', 'AS', 'SECRET//A/B'],
                     seen=[['LABEL', 'AS', name] for name in ('UNCLASSIFIED', 'CONFIDENTIAL', 'SECRET', 'SECRET//A')],
                     hidden=[['LABEL', 'AS', 'SECRET//B']]),
    'owners': dict(args=['--owners', 'yes'] + LOGIN + ['owners:*', 'owner-shared', 'owner-operator'], read=['LABEL', 'AS', 'OWNER', 'u1'],
                   define=['LABEL', 'AS', 'SHARED'], top=['LABEL', 'AS', 'SHARED'], seen=[['LABEL', 'AS', 'SHARED'], ['LABEL', 'AS', 'OWNER', 'u1']],
                   hidden=[['LABEL', 'AS', 'OWNER', 'u%d' % number] for number in range(2, 6)]),
}
ENGINES = {
    'before': dict(binary='before', compute=1, what='Eski before searches could leave the main thread, with one compute thread for its other jobs'),
    'eski-inline': dict(binary='server', compute=0, what='Eski with every search on the main thread'),
    'eski-worker': dict(binary='server', compute=1, what='Eski with one compute thread'),
    'redis': dict(workers=None, what='Redis with the number of search workers it chooses itself'),
    'redis-one-worker': dict(workers=1, what='Redis with one search worker'),
}
QUICK = (('get', 'GET __key__', 'get_rate'), ('set', 'SET __key__ __data__', 'set_rate'), ('vcard', 'VCARD quick-set', 'vcard_rate'))
QUICK_KEYS = dict(prefix='quick:', count=100000, bytes=64)
FRACTIONS = (0, 0.25, 0.5)
PAGES = ('first-page', 'deep-page', 'range-page', 'group')
METHOD = ('Every engine runs in a fresh container per mode and repetition on the same server CPUs with the same memory cap and persistence off. '
          'The quick commands come from bench/paced_client.c, one process per command, at a fixed even rate that is the same for every engine. '
          'The slow requests, one third each of sorted text searches, grouped aggregations and rank fusion hybrid queries, come from an open-loop '
          'client on a CPU of its own, evenly spaced at a quarter and at half of the rate that the slowest engine of the mode reached in a '
          'closed loop, so every engine gets the same offered load. Latency counts from the time a request was due. A last window sends the slow '
          'requests in a closed loop beside the same quick commands and gives the search throughput. The sorted pages and the grouping run alone, '
          'one request at a time. Every reply is compared with the one that was verified before timing.')


def documents(corpus, mode):
    spec = MODES[mode]
    frames = []
    for number, document in enumerate(corpus.docs):
        frames.append(encode(spec['seen'][number % len(spec['seen'])] + ['HSET', '%s%d' % (HASH, number), 'title', document['title'], 'body', document['body'],
                                                                         'tag', document['tag'], 'num', document['num'], 'vec', blob(document['vec'])]))
    for number, document in enumerate(corpus.docs[:len(corpus.docs) // 2] if spec['hidden'] else []):
        frames.append(encode(spec['hidden'][number % len(spec['hidden'])] + ['HSET', '%shidden-%d' % (HASH, number), 'title', document['title'], 'body',
                                                                             document['body'], 'tag', document['tag'], 'num', document['num'],
                                                                             'vec', blob(document['vec'])]))
    return frames


def slow_requests(corpus, seed, count):
    rng = random.Random(seed)
    words = VOCABULARY[:12]
    requests = []
    for number in range(count):
        kind = ('search', 'aggregate', 'hybrid')[number % 3]
        if kind == 'search':
            argv = ('FT.SEARCH', INDEX, '@body:(%s|%s|%s)' % tuple(rng.sample(words, 3)), 'SORTBY', 'num', 'ASC', 'NOCONTENT', 'LIMIT', '0', '10', 'DIALECT', '2')
        elif kind == 'aggregate':
            argv = ('FT.AGGREGATE', INDEX, '@body:%s' % rng.choice(words[:4]), 'GROUPBY', '1', '@tag', 'REDUCE', 'SUM', '1', '@num', 'AS', 's', 'REDUCE', 'MAX', '1',
                    '@num', 'AS', 'hi', 'SORTBY', '2', '@tag', 'ASC', 'LIMIT', '0', str(TAGS))
        else:
            argv = ('FT.HYBRID', INDEX, 'SEARCH', rng.choice(words[:6]), 'VSIM', '@vec', '$q', 'KNN', '2', 'K', '10', 'COMBINE', 'RRF', '2', 'CONSTANT', '60',
                    'LIMIT', '0', '10', 'PARAMS', '2', 'q', blob(rng.choice(corpus.probes)))
        requests.append((kind, argv))
    return requests


def page_requests(corpus, seed, count):
    rng = random.Random(seed)
    size = corpus.size
    found = {kind: [] for kind in PAGES}
    for _ in range(count):
        low = rng.randrange(size)
        found['first-page'].append(('FT.SEARCH', INDEX, '*', 'SORTBY', 'num', rng.choice(('ASC', 'DESC')), 'LIMIT', str(rng.randrange(100)), '10', 'RETURN', '1',
                                    'num', 'DIALECT', '2'))
        found['deep-page'].append(('FT.SEARCH', INDEX, '*', 'SORTBY', 'num', 'ASC', 'LIMIT', str(rng.randrange(size // 4, size // 2)), '10', 'NOCONTENT', 'DIALECT', '2'))
        found['range-page'].append(('FT.SEARCH', INDEX, '@num:[%d %d]' % (low, low + size // 10), 'SORTBY', 'num', 'DESC', 'LIMIT', '0', '10', 'NOCONTENT', 'DIALECT', '2'))
        found['group'].append(('FT.AGGREGATE', INDEX, '@num:[%d %d]' % (low, low + size // 10), 'GROUPBY', '1', '@tag', 'REDUCE', 'SUM', '1', '@num', 'AS', 's',
                               'SORTBY', '2', '@tag', 'ASC', 'LIMIT', '0', str(TAGS)))
    return found


def search_redis(name, image, port, folder, cpus, maxmemory, options=()):
    argv = ['redis-server', '--bind', '127.0.0.1', '--port', port, '--protected-mode', 'yes', '--save', '', '--appendonly', 'no', '--maxmemory', maxmemory, *options]
    return Container(name, image, argv, port, folder, cpus=cpus, memory=os.environ.get(SERVER_MEMORY), tmpfs='/data:rw,size=64m')


class Engine:
    def __init__(self, name, mode, args, folder):
        self.name, self.mode, self.spec, self.port = name, mode, ENGINES[name], args.port
        self.head = MODES[mode]['read']
        if 'binary' in self.spec:
            self.handle = Server(getattr(args, self.spec['binary']), args.port, folder, ['--compute-threads', self.spec['compute'], '--maxmemory', args.maxmemory]
                                 + MODES[mode]['args'], cpus=args.server_cpus)
        else:
            workers = ['--search-workers', self.spec['workers']] if self.spec['workers'] is not None else []
            self.handle = search_redis('eski-mixed-%s-%d-%d' % (name, args.port, os.getpid()), args.image, args.port, folder, args.server_cpus, args.maxmemory, workers)
        self.pid = self.handle.pid

    def prepare(self, corpus):
        spec = MODES[self.mode]
        with_conn = Conn(self.port, timeout=600)
        frames = documents(corpus, self.mode)
        frames += [encode(self.head + ['VADD', 'quick-set', 'FP32', blob(corpus.probes[number]), 'e%d' % number]) for number in range(len(corpus.probes))]
        frames += [encode(self.head + ['SET', '%s%d' % (QUICK_KEYS['prefix'], number), 'x' * QUICK_KEYS['bytes']]) for number in range(QUICK_KEYS['count'])]
        bad = [reply for reply in with_conn.pipeline(frames, window=256) if isinstance(reply, ServerError)]
        if bad:
            raise RuntimeError('loading failed: %s' % bad[0])
        fields = search_bench.index_specs('hybrid')['h-hybrid']
        if with_conn.call(*spec['define'], 'FT.CREATE', INDEX, *fields) != 'OK':
            raise RuntimeError('FT.CREATE failed')
        self.wait_indexed(with_conn, corpus.size)
        for setting in (('FT.CONFIG', 'SET', 'TIMEOUT', '60000'),):
            with_conn.call(*spec['top'], *setting)
        return with_conn

    def wait_indexed(self, conn, size):
        deadline = time.monotonic() + 600
        while conn.call(*self.head, 'FT.SEARCH', INDEX, '*', 'LIMIT', '0', '0', 'DIALECT', '2') != [size]:
            if time.monotonic() > deadline:
                raise RuntimeError('the index did not reach %d documents' % size)
            time.sleep(0.05)

    def jobs(self, conn):
        if 'binary' not in self.spec:
            return None
        info = parse_info(conn.call(*MODES[self.mode]['top'], 'INFO', 'server'))
        return {name: int(info[name]) for name in ('compute_jobs_submitted', 'compute_jobs_completed', 'compute_jobs_redone', 'compute_sync_fallbacks') if name in info}

    def memory(self):
        status = process_status(self.pid)
        return dict(rss_bytes=status.get('VmRSS'), peak_rss_bytes=status.get('VmHWM'), cgroup=cgroup_memory(self.pid))


def view(kind, reply):
    if isinstance(reply, ServerError):
        return ['error', str(reply)]
    return search_bench.hybrid_view(normalize(reply)) if kind == 'hybrid' else normalize(reply)


def equal(kind, got, expected):
    return got == expected or kind == 'hybrid' and search_bench.fusion_repeat(got, expected)


def verify_engine(engine, conn, slow, pages):
    replies, supports = {}, {}
    for kind, argv in slow + [(kind, argv) for kind, part in pages.items() for argv in part]:
        replies[(kind, argv)] = view(kind, conn.call(*engine.head, *argv))
        if kind == 'hybrid' and engine.mode == 'off':
            supports[argv] = [normalize(conn.call(*part)) for part in search_bench.hybrid_support((argv,))]
    return replies, supports


def compare_replies(name, mode, got, expected, supports=None, reference_supports=None):
    different, ties = [], 0
    for key in expected:
        if equal(key[0], got[key], expected[key]):
            continue
        if supports and key[0] == 'hybrid' and search_bench.within_difference('fusion-ties', [expected[key]], [got[key]],
                                                                              dict(request=key[1], eski=reference_supports[key[1]], reference=supports[key[1]])):
            ties += 1
            continue
        different.append(key)
    return dict(engine=name, mode=mode, checked=len(expected), different=len(different), score_ties=ties,
                examples=[dict(request=repr(key[1])[:300], got=repr(got[key])[:300], expected=repr(expected[key])[:300]) for key in different[:3]])


def judge_of(requests, expected):
    known = {}

    def judge(index, raw):
        kind, argv = requests[index]
        if (index, raw) not in known:
            known[(index, raw)] = equal(kind, view(kind, open_loop.parsed(raw)), expected[(kind, argv)])
        return known[(index, raw)]
    return judge


def quick_start(args, engine, folder, seconds, repetition):
    running = []
    for number, (name, command, rate) in enumerate(QUICK):
        words = ' '.join(engine.head + [command])
        out = folder / ('quick-%s.json' % name)
        cpu = args.quick_cpus[number % len(args.quick_cpus)]
        running.append((name, out, open_loop.paced_start(args.paced['binary'], args.port, cpu, words, getattr(args, rate), args.quick_connections, seconds,
                                                         QUICK_KEYS, out, args.seed + number, repetition)))
    return running


def quick_finish(running, seconds):
    found = {name: open_loop.paced_result(process, out, seconds + 90) for name, out, process in running}
    for row in found.values():
        row['valid'] = bool(row.get('valid')) and row.get('ops_per_sec', 0) >= open_loop.REACHED * row.get('requests_per_s', 0)
    return found


def window(args, engine, conn, folder, requests, expected, rate, repetition, saturated=False):
    folder.mkdir(parents=True)
    frames = [encode(engine.head + list(argv)) for _, argv in requests]
    total = args.warmup + args.seconds + 1
    client = None
    if saturated or rate:
        schedule = None if saturated else open_loop.even_schedule(rate, total, len(frames), args.seed + repetition)
        client = open_loop.Background(port=args.port, frames=frames, connections=args.slow_connections, seconds=total, schedule=schedule,
                                      seed=args.seed + repetition, cpus={args.slow_cpu})
    time.sleep(args.warmup)
    before, cpu = engine.jobs(conn), cpu_seconds(engine.pid)
    start = time.monotonic_ns()
    quick = quick_finish(quick_start(args, engine, folder, args.seconds, repetition), args.seconds)
    used = (cpu_seconds(engine.pid) - cpu) / ((time.monotonic_ns() - start) / 1e9)
    row = dict(kind='saturated' if saturated else 'mixed', offered_slow_per_s=None if saturated else rate, quick=quick, server_cpus_used=used,
               jobs={name: value - before[name] for name, value in engine.jobs(conn).items()} if before else None, memory=engine.memory(), errors=[])
    if client:
        found = client.result(total + 90)
        if 'error' in found:
            row['errors'].append(found['error'])
        else:
            span = next((part for part in quick.values() if 'start_monotonic_ns' in part), None)
            low, high = (span['start_monotonic_ns'], span['end_monotonic_ns']) if span else (start, start + args.seconds * 1000000000)
            row['slow'] = open_loop.window_summary(found, low, high, [kind for kind, _ in requests])
            wrong, examples = open_loop.wrong_replies(found, judge_of(requests, expected))
            (folder / 'slow.json').write_text(json.dumps(dict(columns=['request', 'due_ns', 'sent_ns', 'answered_ns'], rows=found['done'])) + '\n')
            row.update(wrong_replies=wrong, wrong_examples=examples)
            if wrong:
                row['errors'].append('%d replies differ from the verified ones' % wrong)
            if not saturated and row['slow']['answered_per_s'] < open_loop.REACHED * rate:
                row['errors'].append('the engine did not keep up with the offered slow rate')
            if row['slow']['client_limited']:
                row['errors'].append('the slow client used its whole CPU')
    row['errors'] += ['quick %s: %s' % (name, part.get('error') or part.get('invalid_reasons') or 'below the offered rate') for name, part in quick.items() if not part['valid']]
    row['valid'] = not row['errors']
    return row


def capacity(args, engine, requests, expected, seconds):
    frames = [encode(engine.head + list(argv)) for _, argv in requests]
    found = open_loop.Background(port=args.port, frames=frames, connections=args.slow_connections, seconds=args.warmup + seconds, seed=args.seed,
                                 cpus={args.slow_cpu}).result(seconds + args.warmup + 120)
    if 'error' in found:
        raise RuntimeError(found['error'])
    wrong, examples = open_loop.wrong_replies(found, judge_of(requests, expected))
    if wrong:
        raise RuntimeError('%d replies differ from the verified ones: %s' % (wrong, examples[:1]))
    low = found['began'] + args.warmup * 1000000000
    return open_loop.window_summary(found, low, found['finish'], [kind for kind, _ in requests])['answered_per_s']


def timed_pages(args, engine, conn, pages, expected):
    rows = {}
    for kind, part in pages.items():
        for argv in part[:20]:
            conn.call(*engine.head, *argv)
        samples, wrong = [], 0
        cpu, started = cpu_seconds(engine.pid), time.monotonic()
        number = 0
        while time.monotonic() - started < args.page_seconds:
            argv = part[number % len(part)]
            number += 1
            tick = time.perf_counter_ns()
            reply = conn.call(*engine.head, *argv)
            samples.append(time.perf_counter_ns() - tick)
            wrong += not equal(kind, view(kind, reply), expected[(kind, argv)])
        rows[kind] = dict(requests=len(samples), wrong_replies=wrong, latency_ms={name: value / 1e6 for name, value in open_loop.percentiles(samples).items()},
                          server_cpu_ms_per_request=1000 * (cpu_seconds(engine.pid) - cpu) / len(samples))
    return rows


def engines_of(args, mode):
    return [name for name in args.engines if 'binary' in ENGINES[name] or mode == 'off']


def identities(args):
    found = {}
    for name in args.engines:
        spec = ENGINES[name]
        found[name] = dict(what=spec['what'], **(dict(binary_sha256=sha256(getattr(args, spec['binary'])), compute_threads=spec['compute'])
                                                 if 'binary' in spec else dict(image=args.image, search_workers=spec['workers'] or 'default')))
    return found


def verify(args, corpus, mode, slow, pages, summary, folder):
    expected = {}
    reference, reference_supports = None, None
    for name in engines_of(args, mode):
        engine = Engine(name, mode, args, folder / ('verify-%s-%s' % (mode, name)))
        try:
            conn = engine.prepare(corpus)
            before = engine.jobs(conn)
            got, supports = verify_engine(engine, conn, slow, pages)
            row = compare_replies(name, mode, got, reference or got, None if 'binary' in engine.spec else supports, reference_supports)
            again = [open_loop.drive(args.port, [encode(engine.head + list(argv)) for _, argv in slow], 8, 0.5,
                                     schedule=[(0, index) for index in range(len(slow))])]
            row['concurrent_wrong'], row['concurrent_examples'] = open_loop.wrong_replies(again[0], judge_of(slow, got))
            row['jobs'] = {part: value - before[part] for part, value in engine.jobs(conn).items()} if before else None
            row['on_workers'] = bool(row['jobs'] and row['jobs']['compute_jobs_submitted'])
            row['passed'] = not row['different'] and not row['concurrent_wrong'] and (name not in ('eski-inline', 'eski-worker') or row['on_workers'] == (name == 'eski-worker'))
            conn.close()
        finally:
            engine.handle.stop()
        reference, reference_supports = reference or got, reference_supports or supports
        expected[name] = got
        summary['verification'].append(row)
    return expected


def measure(args, corpus, mode, slow, pages, expected, summary, save):
    offered = None
    names = engines_of(args, mode)
    for repetition in range(1, args.repetitions + 1):
        shift = (repetition - 1) % len(names)
        for name in names[shift:] + names[:shift]:
            if repetition == 1:
                engine = Engine(name, mode, args, args.out / ('capacity-%s-%s' % (mode, name)))
                try:
                    engine.prepare(corpus).close()
                    summary['capacity'].append(dict(engine=name, mode=mode, slow_per_s=capacity(args, engine, slow, expected[name], args.seconds)))
                finally:
                    engine.handle.stop()
        if offered is None:
            slowest = min((row for row in summary['capacity'] if row['mode'] == mode), key=lambda row: row['slow_per_s'])
            offered = [round(fraction * slowest['slow_per_s'], 3) for fraction in FRACTIONS]
            summary['offered'][mode] = dict(slowest=slowest, fractions=list(FRACTIONS), slow_per_s=offered)
        for name in names[shift:] + names[:shift]:
            folder = args.out / ('rep-%d-%s-%s' % (repetition, mode, name))
            engine = Engine(name, mode, args, folder / 'server')
            base = dict(engine=name, mode=mode, repetition=repetition)
            try:
                conn = engine.prepare(corpus)
                for number, rate in enumerate(offered):
                    summary['rows'].append(dict(base, fraction=FRACTIONS[number],
                                                **window(args, engine, conn, folder / ('load-%d' % number), slow, expected[name], rate, repetition)))
                    save()
                summary['rows'].append(dict(base, fraction=None, **window(args, engine, conn, folder / 'saturated', slow, expected[name], None, repetition, True)))
                summary['pages'].append(dict(base, pages=timed_pages(args, engine, conn, pages, expected[name])))
                conn.close()
            finally:
                engine.handle.stop()
            save()


def medians(summary):
    groups = {}
    for row in summary['rows']:
        if row['valid']:
            groups.setdefault((row['mode'], row['engine'], 'saturated' if row['fraction'] is None else row['fraction']), []).append(row)
    table = []
    for (mode, name, fraction), rows in groups.items():
        entry = dict(mode=mode, engine=name, fraction=fraction, repetitions=len(rows), server_cpus_used=statistics.median(row['server_cpus_used'] for row in rows))
        for command, _, _ in QUICK:
            for percent in ('p50', 'p99', 'p99.9'):
                values = [figure(row['quick'][command]['from_schedule_ms'], percent) for row in rows]
                entry['%s_%s_ms' % (command, percent)] = statistics.median(values)
        slow = [row['slow'] for row in rows if 'slow' in row]
        if slow:
            entry.update(slow_answered_per_s=statistics.median(row['answered_per_s'] for row in slow), slow_p99_ms=statistics.median(row['latency_ms']['p99'] for row in slow))
        table.append(entry)
    return table


def figure(values, percent):
    wanted = float(percent[1:])
    return next(value for name, value in values.items() if name.startswith('p') and float(name[1:]) == wanted)


def cpus(text):
    found = []
    for part in text.split(','):
        low, _, high = part.partition('-')
        found += range(int(low), int(high or low) + 1)
    return found


def main():
    parser = argparse.ArgumentParser(description='Quick commands beside slow searches: GET, SET and VCARD at fixed rates while sorted searches, aggregations and '
                                     'hybrid queries run at the same offered load on Eski before and after searches could use a compute thread, and on Redis; with '
                                     'access off, with labels and with owners; and the time of sorted pages and groupings in each mode.')
    parser.add_argument('--server', type=Path, required=True)
    parser.add_argument('--before', type=Path, help='an Eski binary from before the change; without it the row is left out')
    parser.add_argument('--image', help='the image ID of the Redis server with search; without it its rows are left out')
    parser.add_argument('--server-cpus', required=True)
    parser.add_argument('--client-cpus', required=True, help='at least two CPUs; the last one runs the slow client')
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--modes', default=','.join(MODES))
    parser.add_argument('--documents', type=int, default=50000)
    parser.add_argument('--requests', type=int, default=300)
    parser.add_argument('--seed', type=int, default=11)
    parser.add_argument('--get-rate', type=int, default=2000)
    parser.add_argument('--set-rate', type=int, default=500)
    parser.add_argument('--vcard-rate', type=int, default=500)
    parser.add_argument('--quick-connections', type=int, default=4)
    parser.add_argument('--slow-connections', type=int, default=16)
    parser.add_argument('--seconds', type=int, default=20)
    parser.add_argument('--warmup', type=int, default=3)
    parser.add_argument('--page-seconds', type=float, default=5)
    parser.add_argument('--repetitions', type=int, default=3)
    parser.add_argument('--maxmemory', default='6442450944')
    parser.add_argument('--verify-only', action='store_true', help='compare the replies of every engine and check which searches a worker took, with no timing')
    args = parser.parse_args()
    client = cpus(args.client_cpus)
    if len(client) < 2 or set(client) & set(cpus(args.server_cpus)):
        parser.error('--client-cpus needs at least two CPUs outside --server-cpus')
    args.slow_cpu, args.quick_cpus = client[-1], client[:-1]
    args.engines = [name for name, spec in ENGINES.items() if (args.before if spec.get('binary') == 'before' else args.image if 'workers' in spec else True)]
    args.out = args.out.resolve()
    args.out.mkdir(parents=True)
    corpus = Corpus(args.documents, args.seed)
    slow, pages = slow_requests(corpus, args.seed, args.requests), page_requests(corpus, args.seed, args.requests // 4)
    summary = dict(schema=SCHEMA, method=METHOD, timed=not args.verify_only, exit_code=1, engines=identities(args), documents=args.documents, seed=args.seed,
                   server_cpus=args.server_cpus, quick_cpus=args.quick_cpus, slow_cpu=args.slow_cpu,
                   rates={name: getattr(args, rate) for name, _, rate in QUICK}, verification=[], capacity=[], offered={}, rows=[], pages=[])

    def save():
        (args.out / 'summary.json').write_text(json.dumps(summary, indent=1, default=str) + '\n')
    try:
        expected = {mode: verify(args, corpus, mode, slow, pages, summary, args.out) for mode in args.modes.split(',')}
        if not all(row['passed'] for row in summary['verification']):
            raise RuntimeError('the engines gave different replies or a search ran on the wrong thread')
        if not args.verify_only:
            args.paced = summary['paced_client'] = open_loop.build_paced(args.out)
            for mode, found in expected.items():
                measure(args, corpus, mode, slow, pages, found, summary, save)
            summary['medians'] = medians(summary)
            summary['exclusions'] = [dict(engine=row['engine'], mode=row['mode'], repetition=row['repetition'], fraction=row['fraction'], reasons=row['errors'])
                                     for row in summary['rows'] if not row['valid']]
            wrong = sum(row.get('wrong_replies') or 0 for row in summary['rows']) + sum(part['wrong_replies'] for row in summary['pages'] for part in row['pages'].values())
            summary['exit_code'] = int(bool(wrong) or not summary['medians'])
        else:
            summary['exit_code'] = 0
    except (RuntimeError, OSError, ServerError, EOFError, ValueError) as error:
        summary['error'] = '%s: %s' % (type(error).__name__, error)
        print(summary['error'], file=sys.stderr)
    finally:
        save()
    return summary['exit_code']


if __name__ == '__main__':
    sys.exit(main())
