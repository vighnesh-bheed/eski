import argparse
from array import array
import hashlib
import json
import math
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
from harness import Server, ServerError, cpu_seconds, encode, processor, sha256, vector_kernels

SCHEMA = 'eski-vector-paths-v1'
SETTING = 'ESKI_AVX512'
VARIANTS = {'narrow': 'off', 'wide': 'on', 'narrow-again': 'off'}
ORDERS = (('narrow', 'wide', 'narrow-again'), ('wide', 'narrow-again', 'narrow'), ('narrow-again', 'narrow', 'wide'))
KERNELS = {'f32,f64': ('avx512f', ('avx512f',)), 'f16,bf16,byte-l2': ('avx512bw', ('avx512f', 'avx512bw')),
           'byte-dot': ('avx512vnni', ('avx512f', 'avx512bw', 'avx512_vnni')), 'binary': ('avx512vpopcntdq', ('avx512f', 'avx512_vpopcntdq'))}
BASE_FLAGS = ('avx2', 'f16c', 'fma', 'popcnt')
QUANTS = {'NOQUANT': 'f32,f64', 'Q8': 'byte-dot', 'BIN': 'binary'}
TYPES = {'f32': 'FLOAT32', 'f64': 'FLOAT64', 'f16': 'FLOAT16', 'bf16': 'BFLOAT16', 'i8': 'INT8', 'u8': 'UINT8'}
METRICS = ('L2', 'COSINE')
EFS = (16, 32, 64, 128, 256, 512)
UNREACHED = 'never reached recall'
COUNT = 10
CLUSTERS = 64
CLUSTER_SIZE = 40
KINDS = ('a', 'b', 'c', 'd')
METHOD = ('One binary in one image is started three times per round with the same options, data, queries and graph seed: with its AVX-512 kernels '
          'switched off, switched on, and off again. The second run without them shows what the machine alone moves. The order rotates by round. '
          'Before anything is timed every query is sent to both kinds of server: the replies, with their distances and scores, must be byte for '
          'byte the same and so must the serialised graphs, so both sides have the same recall. A graph query uses the smallest search effort '
          'that reaches the recall target against the exact search over the same stored vectors; one that never reaches it is timed at its best '
          'recall for diagnosis and left out of the comparison. One connection sends whole passes over the queries until the time of a case is '
          'over, and every timed reply is compared with the verified one.')
QUANTITIES = (('throughput', 'queries/s', True, lambda part: part['queries_per_s']), ('server CPU', 'us per query', False, lambda part: part['server_cpu_us_per_query']),
              ('p99', 'us', False, lambda part: part['latency_us']['p99']))
BUILD_QUANTITIES = (('server CPU', 's', False, lambda part: part['server_cpu_s']),)


def interrupted(signum, frame):
    raise KeyboardInterrupt


def centres(count, dim, seed):
    rng = random.Random(seed)
    return [[rng.uniform(-1, 1) for _ in range(dim)] for _ in range(min(CLUSTERS, max(1, count // CLUSTER_SIZE)))]


def vectors(middles, count, dim, seed):
    rng = random.Random(seed)
    for number in range(count):
        noise = array('h', rng.randbytes(2 * dim))
        yield array('f', [middle + step / 65536 for middle, step in zip(middles[number % len(middles)], noise)])


def forms(values):
    single = values.tobytes()
    return dict(f32=single, f64=array('d', values).tobytes(), f16=struct.pack('<%de' % len(values), *values), bf16=array('H', single)[1::2].tobytes(),
                i8=bytes(round(value * 80) & 255 for value in values), u8=bytes(round(value * 80) + 128 for value in values))


def missing_flags(flags):
    wanted = {*BASE_FLAGS, *(flag for _, needs in KERNELS.values() for flag in needs)}
    return sorted(wanted - set(flags))


def group_of(field, metric):
    if field in ('f32', 'f64'):
        return 'f32,f64'
    return 'byte-dot' if field in ('i8', 'u8') and metric != 'L2' else 'f16,bf16,byte-l2'


def builds():
    return [dict(name='vector set %s, build' % quant, group=group) for quant, group in QUANTS.items()] + [dict(name='graph FLOAT32 COSINE, build', group='f32,f64')]


def cases(dim):
    out = []

    def add(name, group, make, graph=False, exact=None):
        out.append(dict(name=name, group=group, make=make, graph=graph, exact=exact))

    def knn(field, index, head='*', tail=''):
        return lambda form, ef: ('FT.SEARCH', index, '%s=>[KNN %d @%s $b%s AS d]' % (head, COUNT, field, tail % ef if tail else ''), 'PARAMS', 2, 'b', form[field],
                                 'SORTBY', 'd', 'RETURN', 1, 'd', 'DIALECT', 2)
    for quant, group in QUANTS.items():
        key = 'set:' + quant
        add('vector set %s, exact' % quant, group, lambda form, ef, key=key: ('VSIM', key, 'FP32', form['f32'], 'WITHSCORES', 'COUNT', COUNT, 'TRUTH'))
        add('vector set %s, graph' % quant, group, lambda form, ef, key=key: ('VSIM', key, 'FP32', form['f32'], 'WITHSCORES', 'COUNT', COUNT, 'EF', ef),
            True, 'vector set %s, exact' % quant)
    for metric in METRICS:
        for field, name in TYPES.items():
            add('flat %s %s' % (name, metric), group_of(field, metric), knn(field, 'flat:' + metric))
    add('flat FLOAT32 L2, filtered', 'f32,f64', knn('f32', 'flat:L2', '@kind:{b}'))
    add('flat FLOAT32 L2, range', 'f32,f64', lambda form, ef: ('FT.SEARCH', 'flat:L2', '@f32:[VECTOR_RANGE $r $b]=>{$YIELD_DISTANCE_AS: d}', 'PARAMS', 4, 'r', str(dim / 5), 'b',
                                                    form['f32'], 'SORTBY', 'd', 'RETURN', 1, 'd', 'DIALECT', 2))
    add('graph FLOAT32 COSINE', 'f32,f64', knn('f32', 'graph:COSINE', tail=' EF_RUNTIME %d'), True, 'flat FLOAT32 COSINE')
    return out


def schemas(dim):
    for metric in METRICS:
        parts = [part for field, name in TYPES.items() for part in (field, 'VECTOR', 'FLAT', 6, 'TYPE', name, 'DIM', dim, 'DISTANCE_METRIC', metric)]
        yield 'flat:' + metric, ('FT.CREATE', 'flat:' + metric, 'ON', 'HASH', 'PREFIX', 1, 'doc:', 'SCHEMA', 'kind', 'TAG', *parts)
    yield 'graph:COSINE', ('FT.CREATE', 'graph:COSINE', 'ON', 'HASH', 'PREFIX', 1, 'doc:', 'SCHEMA', 'f32', 'VECTOR', 'HNSW', 10, 'TYPE', 'FLOAT32', 'DIM', dim,
                           'DISTANCE_METRIC', 'COSINE', 'M', 16, 'EF_CONSTRUCTION', 200)


def names(reply):
    if reply and isinstance(reply[0], int):
        return [reply[index] for index in range(1, len(reply), 2)]
    return reply[::2]


def recall(found, exact):
    pairs = [(set(names(one)), set(names(other))) for one, other in zip(found, exact)]
    wanted = sum(len(other) for _, other in pairs)
    return sum(len(one & other) for one, other in pairs) / wanted if wanted else 0.0


def chosen(recalls, target):
    reached = [ef for ef, value in sorted(recalls.items()) if value >= target]
    ef = reached[0] if reached else max(recalls, key=lambda one: (recalls[one], -one))
    reason = None if reached else '%s %g in its sweep, best %.4f at ef %d' % (UNREACHED, target, recalls[ef], ef)
    return dict(ef=ef, recall=recalls[ef], recall_target=target, reached=bool(reached), reason=reason)


def percentile(ordered, share):
    return ordered[min(len(ordered) - 1, int(len(ordered) * share))]


class Data:
    def __init__(self, args):
        self.count, self.dim, self.seed = args.elements, args.dim, args.seed
        self.centres = centres(args.elements, args.dim, args.seed)
        self.queries = [forms(values) for values in vectors(self.centres, args.queries, args.dim, args.seed + 1)]

    def rows(self):
        return ((number, forms(values)) for number, values in enumerate(vectors(self.centres, self.count, self.dim, self.seed + 2)))


def sent(conn, frames, what):
    for reply in conn.pipeline(frames, window=128):
        if isinstance(reply, ServerError):
            raise SystemExit('%s failed: %s' % (what, reply))


def build(conn, pid, data):
    documents, sets = [], {quant: [] for quant in QUANTS}
    for number, form in data.rows():
        documents.append(encode(['HSET', 'doc:%d' % number, 'kind', KINDS[number % len(KINDS)], *(part for item in form.items() for part in item)]))
        for quant in QUANTS:
            sets[quant].append(encode(['VADD', 'set:' + quant, 'FP32', form['f32'], 'e%d' % number, quant]))
    timings, work = {}, [('vector set %s, build' % quant, lambda quant=quant: sent(conn, sets[quant], 'VADD')) for quant in QUANTS]
    sent(conn, documents, 'HSET')
    for name, command in schemas(data.dim):
        work.append(('graph FLOAT32 COSINE, build' if name.startswith('graph') else None, lambda command=command: conn.call(*command)))
    for name, action in work:
        before, started = cpu_seconds(pid), time.perf_counter()
        action()
        if name:
            timings[name] = dict(seconds=time.perf_counter() - started, server_cpu_s=cpu_seconds(pid) - before)
    return timings


def graphs(conn):
    return {quant: hashlib.sha256(conn.call('DUMP', 'set:' + quant)).hexdigest() for quant in QUANTS}


class Running:
    def __init__(self, args, variant, folder):
        self.server = Server(args.server, args.port, folder, ['--label-stream-seed', args.graph_seed, '--maxmemory', args.maxmemory, '--loglevel', 'notice'],
                             cpus=args.server_cpus, settings={SETTING: VARIANTS[variant]})
        self.pid = self.server.pid

    def received(self):
        return dict(value=self.server.received(SETTING), image=self.server.image)

    def kernels(self):
        return vector_kernels(self.server.log_path)

    def conn(self):
        return self.server.conn(timeout=600)

    def stop(self):
        return self.server.stop()


def replies(conn, case, data, ef):
    return [conn.call(*case['make'](form, ef)) for form in data.queries]


def verify(args, data, listed, start):
    found, kernels, received = {}, {}, {}
    for variant in ('narrow', 'wide'):
        server = start(args, variant, args.out / ('verify-' + variant))
        try:
            kernels[variant], received[variant] = server.kernels(), server.received()
            conn = server.conn()
            build(conn, server.pid, data)
            found[variant] = dict(graphs=graphs(conn), replies={(case['name'], ef): replies(conn, case, data, ef) for case in listed
                                                              for ef in (EFS if case['graph'] else (None,))})
            conn.close()
        finally:
            server.stop()
    if args.corrupt_check:
        found['wide']['replies'][(args.corrupt_check, None)][0] = ['deliberately wrong reply']
    rows, expected = [], {}
    for case in listed:
        efs = EFS if case['graph'] else (None,)
        differing = [dict(ef=ef, query=number, narrow=repr(one)[:400], wide=repr(other)[:400]) for ef in efs for number, (one, other) in
                     enumerate(zip(found['narrow']['replies'][(case['name'], ef)], found['wide']['replies'][(case['name'], ef)])) if one != other]
        row = dict(case=case['name'], replies=len(efs) * len(data.queries), different=len(differing), examples=differing[:3], ef=None,
                   empty=sum(not names(reply) for ef in efs for reply in found['narrow']['replies'][(case['name'], ef)]))
        if case['graph']:
            exact = found['narrow']['replies'][(case['exact'], None)]
            recalls = {ef: recall(found['narrow']['replies'][(case['name'], ef)], exact) for ef in efs}
            row.update(chosen(recalls, args.recall), recalls=recalls)
        rows.append(row)
        expected[case['name']] = found['narrow']['replies'][(case['name'], row['ef'])]
    return dict(kernels=kernels, received=received, graphs={variant: value['graphs'] for variant, value in found.items()}, cases=rows), expected


def problems_of(checked):
    out = ['%s: %d of %d replies differ between the two kinds of kernels' % (row['case'], row['different'], row['replies']) for row in checked['cases'] if row['different']]
    out += ['%s: %d of %d replies are empty' % (row['case'], row['empty'], row['replies']) for row in checked['cases'] if row['empty']]
    out += ['vector set %s: the two kinds of kernels built different graphs' % quant for quant, value in checked['graphs']['narrow'].items()
            if checked['graphs']['wide'][quant] != value]
    return out + [problem for variant in ('narrow', 'wide') for problem in
                  setting_problems(variant, checked['received'][variant]) + kernel_problems(variant, checked['kernels'][variant])]


def setting_problems(variant, received):
    found = received['value']
    return [] if found == VARIANTS[variant] else ['the %s server was asked to run with %s=%s, but %s received %s' % (
        variant, SETTING, VARIANTS[variant], 'its container' if received['image'] else 'it', 'nothing' if found is None else repr(found))]


def kernel_problems(variant, kernels):
    if not kernels:
        return ['the %s server did not name its vector kernels' % variant]
    out = ['the %s server is a comparison build whose search sums are not the released ones' % variant] if 'comparison-sums' in kernels else []
    if VARIANTS[variant] == 'off' and any(value.startswith('avx512') for value in kernels.values()):
        out.append('the %s server still uses AVX-512: %s' % (variant, kernels))
    return out


def timed(conn, pid, case, data, ef, expected, seconds):
    frames = [encode(case['make'](form, ef)) for form in data.queries]
    latencies, wrong, passes = [], 0, 0
    before, started = cpu_seconds(pid), time.perf_counter()
    while time.perf_counter() - started < seconds:
        for frame, want in zip(frames, expected):
            sent_at = time.perf_counter_ns()
            conn.s.sendall(frame)
            reply = conn.reply()
            latencies.append(time.perf_counter_ns() - sent_at)
            wrong += reply != want
        passes += 1
    wall, used = time.perf_counter() - started, cpu_seconds(pid) - before
    latencies.sort()
    return dict(queries=len(latencies), passes=passes, wrong_replies=wrong, seconds=wall, queries_per_s=len(latencies) / wall,
                server_cpu_us_per_query=used * 1e6 / len(latencies), latency_us={name: percentile(latencies, share) / 1000 for name, share in
                                                                                 (('p50', 0.5), ('p99', 0.99), ('max', 1.0))})


def order_of(number):
    return ORDERS[(number - 1) % len(ORDERS)]


def measure(args, data, listed, checked, expected, rows, start):
    found = {row['case']: row for row in checked['cases']}
    for number in range(1, args.rounds + 1):
        for variant in order_of(number):
            server = start(args, variant, args.out / ('round-%d-%s' % (number, variant)))
            row = dict(round=number, variant=variant, setting='%s=%s' % (SETTING, VARIANTS[variant]), order=list(order_of(number)), kernels=server.kernels(),
                       received=server.received(), cases={})
            rows.append(row)
            try:
                conn = server.conn()
                row['builds'] = build(conn, server.pid, data)
                row['same_graphs'] = graphs(conn) == checked['graphs']['narrow']
                for case in listed:
                    name, ef = case['name'], found[case['name']]['ef']
                    replies(conn, case, data, ef)
                    row['cases'][name] = dict(timed(conn, server.pid, case, data, ef, expected[name], args.seconds), ef=ef, **(
                        {key: found[name][key] for key in ('recall', 'recall_target', 'reached', 'reason')} if case['graph'] else {}))
                conn.close()
            finally:
                server.stop()


def positive(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) and value > 0


def invalid(part, seconds, queries):
    late = part.get('latency_us') or {}
    absent = [name for name in ('queries', 'passes', 'seconds', 'queries_per_s', 'server_cpu_us_per_query') if not positive(part.get(name))]
    absent += ['%s latency' % name for name in ('p50', 'p99', 'max') if not positive(late.get(name))]
    if absent:
        return 'no valid ' + ', '.join(absent)
    if part['seconds'] < seconds:
        return 'timed for %.3f s instead of %g s' % (part['seconds'], seconds)
    if part['queries'] != part['passes'] * queries:
        return '%d queries are not %d whole passes over %d' % (part['queries'], part['passes'], queries)
    return None if late['p50'] <= late['p99'] <= late['max'] else 'its latencies are out of order'


def row_problems(rows, checked, settings, listed):
    out, wanted = [], [(number, variant) for number in range(1, settings['rounds'] + 1) for variant in order_of(number)]
    if [(row['round'], row['variant']) for row in rows] != wanted:
        out.append('the rounds are not complete: %d of %d measurements are there in their order' % (sum(one == other for one, other in zip(
            [(row['round'], row['variant']) for row in rows], wanted)), len(wanted)))
    for row in rows:
        where = 'round %d %s' % (row['round'], row['variant'])
        for kind, named in (('cases', listed), ('builds', builds())):
            absent = [item['name'] for item in named if item['name'] not in (row.get(kind) or {})]
            if absent:
                out.append('%s: not measured: %s' % (where, '; '.join(absent)))
        for name, part in row['cases'].items():
            if part['wrong_replies']:
                out.append('%s: %s gave %d wrong replies' % (where, name, part['wrong_replies']))
            problem = invalid(part, settings['seconds'], settings['queries'])
            if problem:
                out.append('%s: %s: %s' % (where, name, problem))
        for name, part in (row.get('builds') or {}).items():
            if not positive(part.get('seconds')) or not positive(part.get('server_cpu_s')):
                out.append('%s: %s: no valid time or server CPU time' % (where, name))
        if not row.get('same_graphs'):
            out.append('%s: the graphs differ from the verified ones' % where)
        out += ['%s: %s' % (where, problem) for problem in setting_problems(row['variant'], row['received']) + kernel_problems(row['variant'], row['kernels'])]
        if row['kernels'] != checked['kernels']['wide' if row['variant'] == 'wide' else 'narrow']:
            out.append('%s: other kernels than in the verification: %s' % (where, row['kernels']))
    return out


def gaps(checked, settings, rows):
    wide = checked['kernels']['wide']
    out = ['%s: the server with AVX-512 uses %s and not %s' % (group, wide.get(group, 'an unnamed kernel'), name) for group, (name, _) in KERNELS.items() if wide.get(group) != name]
    out += ['%s: %s' % (row['case'], row['reason']) for row in checked['cases'] if row.get('reason')]
    if settings['rounds'] % len(ORDERS):
        out.append('%d rounds do not give every variant every place in the order equally often' % settings['rounds'])
    return out if rows else out + ['nothing was timed']


def compared(rows, checked, listed):
    found, out, left = {row['case']: row for row in checked['cases']}, [], []
    for kind, named, quantities in (('cases', listed, QUANTITIES), ('builds', builds(), BUILD_QUANTITIES)):
        for item in named:
            name, group, verified = item['name'], item['group'], found.get(item['name']) or {}
            narrow, wide = (checked['kernels'][variant].get(group) for variant in ('narrow', 'wide'))
            reason = verified.get('reason') or ('both sides use the %s kernel' % wide if narrow == wide else None)
            if reason:
                left.append(dict(case=name, group=group, reason=reason, **{key: verified[key] for key in ('ef', 'recall', 'recall_target') if verified.get(key) is not None}))
                continue
            for quantity, unit, higher, value in quantities:
                rounds = {}
                for row in rows:
                    rounds.setdefault(row['round'], {})[row['variant']] = value(row[kind][name])
                ratios = [values['wide'] / statistics.mean((values['narrow'], values['narrow-again'])) for values in rounds.values()]
                out.append(dict(case=name, group=group, kernels=[narrow, wide], quantity=quantity, unit=unit, higher_is_better=higher, rounds=len(rounds),
                                wide_over_narrow=statistics.median(ratios), lowest=min(ratios), highest=max(ratios),
                                narrow_against_itself=max(abs(values['narrow-again'] / values['narrow'] - 1) for values in rounds.values()),
                                **{key: verified[key] for key in ('ef', 'recall', 'recall_target') if verified.get(key) is not None}))
    return out, left


def parsed(argv=None):
    parser = argparse.ArgumentParser(description='Compare the AVX-512 vector kernels of one Eski binary with the kernels it uses without them, on the same '
                                     'processor, data, queries, graphs and recall. ' + METHOD)
    parser.add_argument('--server', type=Path, required=True, help='the binary; with ESKI_BENCH_SERVER_IMAGES its image is started instead')
    parser.add_argument('--server-cpus', required=True)
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--out', type=Path, required=True, help='new directory')
    parser.add_argument('--elements', type=int, default=8000)
    parser.add_argument('--dim', type=int, default=768)
    parser.add_argument('--queries', type=int, default=100)
    parser.add_argument('--rounds', type=int, default=3)
    parser.add_argument('--seconds', type=float, default=2, help='length of each timed case')
    parser.add_argument('--recall', type=float, default=0.95, help='recall at 10 that a graph query has to reach')
    parser.add_argument('--seed', type=int, default=5120, help='seed of the vectors and the queries')
    parser.add_argument('--graph-seed', type=int, default=1, help='seed of the graph levels, at least 1')
    parser.add_argument('--maxmemory', default='4gb')
    parser.add_argument('--verify-only', action='store_true', help='compare every reply and graph and time nothing')
    parser.add_argument('--require-comparison', action='store_true', help='fail unless the processor offers every AVX-512 kernel, every variant was timed in every '
                        'place of the order, every case has a valid measurement and every graph query reached the recall target; without it a processor '
                        'that has nothing to compare ends the step without an error')
    parser.add_argument('--corrupt-check', help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    if args.graph_seed < 1:
        parser.error('--graph-seed must be at least 1: with a zero seed every server draws its own graphs')
    if args.rounds < 1 or args.queries < 1 or args.elements < COUNT:
        parser.error('--rounds and --queries must be positive and --elements at least %d' % COUNT)
    if args.require_comparison and (args.verify_only or args.rounds % len(ORDERS) or args.seconds <= 0):
        parser.error('--require-comparison needs timed cases and a multiple of %d rounds' % len(ORDERS))
    args.out = args.out.resolve()
    return args


def run(args, start=Running):
    args.out.mkdir(parents=True)
    data, listed = Data(args), cases(args.dim)
    settings = {name: getattr(args, name) for name in ('elements', 'dim', 'queries', 'rounds', 'seconds', 'recall', 'seed', 'graph_seed', 'maxmemory')}
    summary = dict(schema=SCHEMA, method=METHOD, timed=not args.verify_only, required=args.require_comparison, binary_sha256=sha256(args.server), processor=processor(),
                   server_cpus=args.server_cpus, client_cpus=sorted(os.sched_getaffinity(0)), settings=settings,
                   variants={name: '%s=%s' % (SETTING, value) for name, value in VARIANTS.items()}, rows=[], comparable=None, complete=False, problems=[], exit_code=1)
    try:
        checked, expected = verify(args, data, listed, start)
        summary['verification'] = checked
        summary['comparable'] = checked['kernels']['wide'] != checked['kernels']['narrow']
        summary['problems'] = problems_of(checked)
        if not summary['comparable']:
            summary['note'] = 'this processor runs the same kernels with and without the setting, so there is nothing to compare and nothing was timed'
        elif not args.verify_only and not summary['problems']:
            measure(args, data, listed, checked, expected, summary['rows'], start)
            summary['problems'] = row_problems(summary['rows'], checked, settings, listed)
            if not summary['problems']:
                summary['compared'], summary['excluded'] = compared(summary['rows'], checked, listed)
        summary['incomplete'] = gaps(checked, settings, summary['rows'])
        summary['complete'] = not summary['problems'] and not summary['incomplete']
        if args.require_comparison:
            summary['problems'] += ['the comparison is not complete: ' + gap for gap in summary['incomplete']]
        summary['exit_code'] = int(bool(summary['problems']))
    except KeyboardInterrupt:
        summary.update(error='interrupted', exit_code=130)
        raise
    finally:
        (args.out / 'summary.json').write_text(json.dumps(summary, indent=1, default=repr) + '\n')
    for problem in summary['problems']:
        print(problem, file=sys.stderr)
    return summary['exit_code']


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, interrupted)
    sys.exit(run(parsed()))
