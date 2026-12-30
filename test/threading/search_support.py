import random
import re
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import vsim_support as vs
from support import ROOT, Client, ServerError

MODES = ('plain', 'labels', 'owners')
RESPS = (2, 3)
COMMANDS = ('FT.SEARCH', 'FT.AGGREGATE', 'FT.HYBRID')
READS = 60
WORDS = ('memory', 'store', 'search', 'index', 'vector', 'label', 'owner', 'worker', 'thread', 'query', 'cursor', 'reply')
KINDS = ('alpha', 'beta', 'gamma', 'delta')
PROBE = struct.pack('<4f', 0.25, -0.5, 0.75, 0.125)
VECTOR = ('TYPE', 'FLOAT32', 'DIM', 4, 'DISTANCE_METRIC')
HASH_SCHEMA = ('title', 'TEXT', 'body', 'TEXT', 'kind', 'TAG', 'price', 'NUMERIC', 'SORTABLE', 'rank', 'NUMERIC',
               'name', 'TEXT', 'SORTABLE', 'place', 'GEO', 'flat', 'VECTOR', 'FLAT', 6, *VECTOR, 'L2',
               'graph', 'VECTOR', 'HNSW', 6, *VECTOR, 'L2')
JSON_SCHEMA = ('$.title', 'AS', 'title', 'TEXT', '$.kind', 'AS', 'kind', 'TAG', '$.price', 'AS', 'price', 'NUMERIC',
               'SORTABLE', '$.vec', 'AS', 'vec', 'VECTOR', 'FLAT', 6, *VECTOR, 'COSINE')
CURSOR_TAIL = re.compile(rb'(:)(\d+)(\r\n)\Z')
HYBRID_CURSORS = re.compile(rb'(\+(?:SEARCH|VSIM)\r\n:)(\d+)(\r\n)')
MISSING_CURSOR = re.compile(rb'(Cursor not found, id: )(\d+)()')
ELAPSED = re.compile(rb'(\+execution_time\r\n)(?:,[^\r\n]*\r\n|\$\d+\r\n[^\r\n]*\r\n)')
MARK = ('title', 'memory', 'body', 'memory', 'kind', 'alpha', 'price', 1, 'rank', 1, 'name', 'mark', 'flat', PROBE, 'graph', PROBE)
JSON_MARK = '{"title":"memory","kind":"alpha","price":1,"vec":[0.25,-0.5,0.75,0.125]}'
COUNTS = (('FT.SEARCH', 'cap', '@title:memory', 'LIMIT', 0, 0),
          ('FT.AGGREGATE', 'cap', '@title:memory', 'GROUPBY', 0, 'REDUCE', 'COUNT', 0, 'AS', 'n'),
          ('FT.HYBRID', 'cap', 'SEARCH', '@title:memory', 'VSIM', '@flat', '$q', 'COMBINE', 'LINEAR', 6,
           'ALPHA', 0.7, 'BETA', 0.3, 'WINDOW', 300, 'PARAMS', 2, 'q', PROBE))
GRAPH = ('knn-graph', 'graph-range', 'hybrid-linear')
SORTS = tuple(('FT.SEARCH', index, words, 'SORTBY', field, direction, 'WITHSORTKEYS', 'NOCONTENT')
              for index, words, field in (('cap', '*', 'price'), ('cap', '@kind:{alpha|beta}', 'rank'), ('cap', '@price:[10 30]', 'price'), ('jcap', '*', 'price'))
              for direction in ('ASC', 'DESC'))


def layout(mode):
    if mode == 'labels':
        base, middle, high = vs.at(mode, 'U'), vs.at(mode, 'C'), vs.at(mode, 'S//A')
        return base, middle, high, [('U', base), ('C', middle), ('S//A', high), ('S//A/B', vs.top(mode))]
    if mode == 'owners':
        base, middle, high = vs.at(mode), vs.at(mode, owner='u1'), vs.at(mode, owner='u2')
        return base, middle, high, [('shared', base), ('u1', middle), ('u2', high), ('u3', vs.at(mode, owner='u3'))]
    return (), (), (), [('plain', ())]


def words(rng, low, high):
    return ' '.join(rng.choice(WORDS) for unused in range(rng.randint(low, high)))


def fields(rng, n):
    vector = struct.pack('<4f', *(round(rng.uniform(-1, 1), 3) for unused in range(4)))
    out = ['title', words(rng, 1, 3), 'body', words(rng, 3, 8), 'kind', KINDS[n % len(KINDS)],
           'rank', rng.randint(0, 9), 'name', 'n%03d' % rng.randint(0, 99),
           'place', '%.4f,%.4f' % (rng.uniform(-0.3, 0.1), rng.uniform(51.3, 51.7)), 'flat', vector, 'graph', vector]
    if n % 9:
        out += ['price', rng.randint(0, 50)]
    return out


def document(rng, n):
    vector = ','.join('%.3f' % rng.uniform(-1, 1) for unused in range(4))
    return '{"title":"%s","kind":"%s","price":%d,"vec":[%s]}' % (words(rng, 1, 3), KINDS[n % len(KINDS)], rng.randint(0, 50), vector)


def load(client, mode, seed=0):
    rng = random.Random(seed)
    base, middle, high, readers = layout(mode)
    for prefix, name, kind, mark, schema in ((base, 'cap', 'HASH', 'cap:', HASH_SCHEMA), (base, 'jcap', 'JSON', 'jcap:', JSON_SCHEMA),
                                             (high, 'secret', 'HASH', 'cap:k', ('title', 'TEXT'))):
        if client.call(*prefix, 'FT.CREATE', name, 'ON', kind, 'PREFIX', 1, mark, 'SCHEMA', *schema) != 'OK':
            raise AssertionError('FT.CREATE %s failed' % name)
    commands = []
    if mode != 'plain':
        commands += [(*middle, 'HSET', 'cap:s%d' % i, *fields(rng, 1000 + i)) for i in range(5)]
        commands += [(*middle, 'SET', 'cap:z%d' % i, 'shadow %d' % i) for i in range(3)]
    commands += [(*middle, 'HSET', 'cap:h%d' % i, *fields(rng, 2000 + i)) for i in range(40)]
    commands += [(*high, 'HSET', 'cap:k%d' % i, *fields(rng, 3000 + i)) for i in range(30)]
    commands += [(*base, 'HSET', 'cap:%d' % i, *fields(rng, i)) for i in range(150)]
    commands += [(*base, 'HSET', 'cap:s%d' % i, *fields(rng, 4000 + i)) for i in range(5)]
    commands += [(*base, 'HSET', 'cap:z%d' % i, *fields(rng, 5000 + i)) for i in range(3)]
    commands += [(*base, 'JSON.SET', 'jcap:%d' % i, '$', document(rng, i)) for i in range(80)]
    for reply in client.pipeline(commands):
        if isinstance(reply, ServerError):
            raise reply
    return readers


def reload(client, mode, seed=0):
    client.pipeline([(*prefix, 'FLUSHALL') for unused, prefix in layout(mode)[3]])
    return load(client, mode, seed)


def asked(index='cap', words='@title:memory', field='@flat', prefix=()):
    return [(*prefix, 'FT.SEARCH', index, words, 'SORTBY', 'price', 'RETURN', 3, 'title', 'kind', 'price', 'LIMIT', 0, 300),
            (*prefix, 'FT.AGGREGATE', index, words, 'GROUPBY', 1, '@kind', 'REDUCE', 'COUNT', 0, 'AS', 'n', 'SORTBY', 2, '@kind', 'ASC'),
            (*prefix, 'FT.HYBRID', index, 'SEARCH', words, 'VSIM', field, '$q', 'COMBINE', 'LINEAR', 6, 'ALPHA', 0.7, 'BETA', 0.3, 'WINDOW', 300,
             'LIMIT', 0, 300, 'PARAMS', 2, 'q', PROBE)]


def counts(replies):
    return [replies[0][0], int(replies[1][1][1]), replies[2][1]]


def threshold():
    found = re.search(r'SEARCH_THREAD_MIN_DOCUMENTS\s*::\s*(\d+)', (ROOT / 'src/search_route.odin').read_text())
    if not found:
        raise AssertionError('the smallest index a worker searches is not named in src/search_route.odin')
    return int(found.group(1))


def battery():
    q = ('PARAMS', 2, 'q', PROBE)
    return [
        ('text', 'one', ('FT.SEARCH', 'cap', 'memory')),
        ('scores', 'one', ('FT.SEARCH', 'cap', 'memory store', 'WITHSCORES', 'LIMIT', 0, 5, 'RETURN', 1, 'title')),
        ('explain', 'one', ('FT.SEARCH', 'cap', 'search', 'WITHSCORES', 'EXPLAINSCORE', 'NOCONTENT', 'LIMIT', 0, 2)),
        ('tag-sort', 'one', ('FT.SEARCH', 'cap', '@kind:{alpha|beta}', 'SORTBY', 'price', 'DESC', 'LIMIT', 2, 7, 'RETURN', 2, 'price', 'name')),
        ('range-keys', 'one', ('FT.SEARCH', 'cap', '@price:[10 30]', 'SORTBY', 'price', 'ASC', 'WITHSORTKEYS', 'NOCONTENT', 'LIMIT', 0, 20)),
        ('text-sort', 'one', ('FT.SEARCH', 'cap', '@name:n0*', 'SORTBY', 'name', 'LIMIT', 0, 6, 'RETURN', 1, 'name')),
        ('count', 'one', ('FT.SEARCH', 'cap', '*', 'LIMIT', 0, 0)),
        ('inkeys', 'one', ('FT.SEARCH', 'cap', 'memory|search', 'INKEYS', 4, 'cap:1', 'cap:2', 'cap:s0', 'cap:h1', 'RETURN', 1, 'title')),
        ('geo', 'one', ('FT.SEARCH', 'cap', '@place:[-0.1 51.5 20 km]', 'NOCONTENT', 'LIMIT', 0, 40)),
        ('highlight', 'one', ('FT.SEARCH', 'cap', 'memory', 'HIGHLIGHT', 'FIELDS', 1, 'title', 'SUMMARIZE', 'FIELDS', 1, 'body', 'RETURN', 2, 'title', 'body', 'LIMIT', 0, 3)),
        ('dialect-4', 'one', ('FT.SEARCH', 'cap', 'store', 'DIALECT', 4, 'LIMIT', 0, 3, 'RETURN', 1, 'title')),
        ('timeout-off', 'one', ('FT.SEARCH', 'cap', 'memory', 'TIMEOUT', 0, 'LIMIT', 0, 3, 'RETURN', 1, 'name')),
        ('timeout-long', 'one', ('FT.SEARCH', 'cap', 'memory', 'TIMEOUT', 60000, 'LIMIT', 0, 3, 'RETURN', 1, 'name')),
        ('timeout-bad', 'one', ('FT.SEARCH', 'cap', 'memory', 'TIMEOUT', -1)),
        ('knn-flat', 'one', ('FT.SEARCH', 'cap', '*=>[KNN 5 @flat $q AS d]', *q, 'SORTBY', 'd', 'RETURN', 2, 'd', 'name', 'DIALECT', 2)),
        ('knn-graph', 'one', ('FT.SEARCH', 'cap', '*=>[KNN 5 @graph $q AS d]', *q, 'SORTBY', 'd', 'RETURN', 2, 'd', 'name', 'DIALECT', 2)),
        ('knn-filtered', 'one', ('FT.SEARCH', 'cap', '(@kind:{gamma})=>[KNN 4 @flat $q AS d]', *q, 'SORTBY', 'd', 'RETURN', 1, 'd', 'DIALECT', 2)),
        ('vector-range', 'one', ('FT.SEARCH', 'cap', '@flat:[VECTOR_RANGE 0.9 $q]', *q, 'NOCONTENT', 'LIMIT', 0, 50, 'DIALECT', 2)),
        ('graph-range', 'one', ('FT.SEARCH', 'cap', '@graph:[VECTOR_RANGE 0.9 $q]', *q, 'NOCONTENT', 'LIMIT', 0, 50, 'DIALECT', 2)),
        ('legacy-filters', 'one', ('FT.SEARCH', 'cap', 'memory|store', 'FILTER', 'price', 10, 40, 'GEOFILTER', 'place', -0.1, 51.5, 30, 'km',
                                   'NOCONTENT', 'LIMIT', 0, 30)),
        ('json', 'one', ('FT.SEARCH', 'jcap', '@kind:{alpha}', 'SORTBY', 'price', 'RETURN', 2, 'title', '$.price', 'DIALECT', 3)),
        ('json-knn', 'one', ('FT.SEARCH', 'jcap', '*=>[KNN 3 @vec $q AS d]', *q, 'SORTBY', 'd', 'RETURN', 1, 'd', 'DIALECT', 2)),
        ('json-expand', 'one', ('FT.SEARCH', 'jcap', '@kind:{beta}', 'FORMAT', 'EXPAND', 'DIALECT', 3, 'LIMIT', 0, 2)),
        ('hidden-index', 'one', ('FT.SEARCH', 'secret', '*', 'LIMIT', 0, 3)),
        ('missing-index', 'one', ('FT.SEARCH', 'nosuch', '*')),
        ('aggregate-load', 'one', ('FT.AGGREGATE', 'cap', '*', 'LOAD', 2, '@price', '@kind', 'SORTBY', 2, '@price', 'DESC', 'MAX', 5)),
        ('aggregate-group', 'one', ('FT.AGGREGATE', 'cap', '*', 'GROUPBY', 1, '@kind', 'REDUCE', 'COUNT', 0, 'AS', 'n', 'REDUCE', 'SUM', 1, '@price', 'AS', 'total',
                                    'REDUCE', 'AVG', 1, '@rank', 'AS', 'mean', 'SORTBY', 2, '@kind', 'ASC')),
        ('aggregate-scores', 'one', ('FT.AGGREGATE', 'cap', 'memory', 'ADDSCORES', 'LOAD', 1, '@title', 'SORTBY', 2, '@__score', 'DESC', 'LIMIT', 0, 4)),
        ('aggregate-apply', 'one', ('FT.AGGREGATE', 'cap', '@price:[0 50]', 'LOAD', 2, '@__key', '@price', 'APPLY', '@price * 2', 'AS', 'twice',
                                    'FILTER', '@twice > 60', 'SORTBY', 2, '@__key', 'ASC', 'LIMIT', 0, 6)),
        ('aggregate-knn', 'one', ('FT.AGGREGATE', 'cap', '*=>[KNN 4 @flat $q AS d]', *q, 'LOAD', 2, '@__key', '@d', 'SORTBY', 2, '@d', 'ASC', 'DIALECT', 2)),
        ('aggregate-names', 'one', ('FT.AGGREGATE', 'cap', '@kind:{alpha}', 'GROUPBY', 1, '@name', 'REDUCE', 'COUNT', 0, 'AS', 'n',
                                    'SORTBY', 4, '@n', 'DESC', '@name', 'ASC', 'MAX', 3)),
        ('aggregate-json', 'one', ('FT.AGGREGATE', 'jcap', '*', 'LOAD', 2, '@title', '@price', 'SORTBY', 2, '@price', 'ASC', 'MAX', 4)),
        ('aggregate-timeout', 'one', ('FT.AGGREGATE', 'cap', 'memory', 'TIMEOUT', 60000, 'LOAD', 1, '@__key', 'SORTBY', 2, '@__key', 'ASC', 'LIMIT', 0, 3)),
        ('aggregate-timeout-bad', 'one', ('FT.AGGREGATE', 'cap', '*', 'TIMEOUT', 'soon')),
        ('cursor', 'cursor', ('FT.AGGREGATE', 'cap', '*', 'LOAD', 1, '@__key', 'SORTBY', 2, '@__key', 'ASC', 'MAX', 1000, 'WITHCURSOR', 'COUNT', 40)),
        ('cursor-delete', 'cursor-delete', ('FT.AGGREGATE', 'cap', 'memory', 'LOAD', 1, '@__key', 'SORTBY', 2, '@__key', 'ASC', 'WITHCURSOR', 'COUNT', 2)),
        ('hybrid-rrf', 'one', ('FT.HYBRID', 'cap', 'SEARCH', 'memory', 'VSIM', '@flat', '$q', 'COMBINE', 'RRF', 4, 'WINDOW', 10, 'CONSTANT', 60,
                               'LOAD', 2, '@__key', '@name', 'LIMIT', 0, 5, *q)),
        ('hybrid-linear', 'one', ('FT.HYBRID', 'cap', 'SEARCH', 'store', 'VSIM', '@graph', '$q', 'KNN', 2, 'K', 5, 'COMBINE', 'LINEAR', 4, 'ALPHA', 0.7, 'BETA', 0.3, *q)),
        ('hybrid-range', 'one', ('FT.HYBRID', 'cap', 'SEARCH', 'search', 'VSIM', '@flat', '$q', 'RANGE', 2, 'RADIUS', 1.5, 'FILTER', '@kind:{beta}', *q)),
        ('hybrid-timeout', 'one', ('FT.HYBRID', 'cap', 'SEARCH', 'memory', 'VSIM', '@flat', '$q', 'TIMEOUT', 60000, *q)),
        ('hybrid-cursor', 'hybrid-cursor', ('FT.HYBRID', 'cap', 'SEARCH', 'index', 'VSIM', '@flat', '$q', 'WITHCURSOR', 'COUNT', 4, *q)),
        ('hybrid-wrong-field', 'one', ('FT.HYBRID', 'cap', 'SEARCH', 'memory', 'VSIM', '@title', '$q', *q)),
    ]


def steady(frame):
    return ELAPSED.sub(rb'\1<elapsed>\r\n', frame)


class Session:
    def __init__(self, client, prefix, wrapped):
        self.raw = vs.Raw(client)
        self.prefix = tuple(prefix)
        self.wrapped = wrapped
        self.labels = {}

    def send(self, *args):
        if not self.wrapped:
            return self.raw.pipeline([(*self.prefix, *args)])[0]
        replies = self.raw.pipeline([(*self.prefix, 'MULTI'), (*self.prefix, *args), (*self.prefix, 'EXEC')])
        if replies[0] != b'+OK\r\n' or replies[1] != b'+QUEUED\r\n' or not replies[2].startswith(b'*1\r\n'):
            return b'transaction refused: ' + b''.join(replies)
        return replies[2][4:]

    def label(self, match):
        ident = match.group(2)
        if ident == b'0':
            return match.group(0)
        mark = self.labels.setdefault(ident, b'<cursor %d>' % (len(self.labels) + 1))
        return match.group(1) + mark + match.group(3)

    def clean(self, frame, cursor=False):
        frame = steady(frame)
        if cursor:
            frame = MISSING_CURSOR.sub(self.label, HYBRID_CURSORS.sub(self.label, frame))
            if frame.startswith(b'*2\r\n'):
                frame = CURSOR_TAIL.sub(self.label, frame)
        return frame

    def drain(self, index, ident):
        frames = []
        for unused in range(READS):
            if not ident or ident == b'0':
                break
            frame = self.send('FT.CURSOR', 'READ', index, ident)
            frames.append(self.clean(frame, True))
            found = CURSOR_TAIL.search(frame) if frame.startswith(b'*2\r\n') else None
            ident = found.group(2) if found else None
        return frames

    def step(self, kind, args):
        self.labels = {}
        first = self.send(*args)
        if kind == 'one':
            return [self.clean(first)]
        frames = [self.clean(first, True)]
        if kind == 'hybrid-cursor':
            for found in HYBRID_CURSORS.finditer(first):
                frames += self.drain(args[1], found.group(2))
            return frames
        found = CURSOR_TAIL.search(first) if first.startswith(b'*2\r\n') else None
        ident = found.group(2) if found else None
        if kind == 'cursor-delete' and ident and ident != b'0':
            frames.append(self.clean(self.send('FT.CURSOR', 'DEL', args[1], ident), True))
            frames.append(self.clean(self.send('FT.CURSOR', 'READ', args[1], ident), True))
            return frames
        return frames + self.drain(args[1], ident)


def now(client):
    seconds, micros = client.call('TIME')
    return int(seconds) * 1000 + int(micros) // 1000


def exchange(client, commands, wrapped=False, prefix=()):
    session = Session(client, prefix, wrapped)
    return [steady(session.send(*command)) for command in commands]


def read_battery(client, prefix=(), wrapped=False):
    session = Session(client, prefix, wrapped)
    return [(name, session.step(kind, args)) for name, kind, args in battery()]


def battery_replies(server, readers, resp, wrapped=False):
    client = server.client()
    try:
        if resp == 3:
            client.call('HELLO', 3)
        return [(reader, name, frames) for reader, prefix in readers for name, frames in read_battery(client, prefix, wrapped)]
    finally:
        client.close()


class Unindexed(vs.Noise):
    def __init__(self, server, mode='plain', seed=0):
        super().__init__(server, mode, (), seed)

    def run(self, port, mode, keys, seed, cas):
        rng = random.Random(seed)
        prefix = vs.at(mode)
        try:
            c = Client(port, timeout=60)
            while not self.stop.is_set():
                n = rng.randint(0, 99)
                text, table = 'free:s%d' % n, 'free:h%d' % (n % 9)
                commands = [('SET', text, 'x' * n), ('GET', text), ('PEXPIRE', text, 5), ('INCR', 'free:n'), ('HSET', table, 'f%d' % n, n),
                            ('HGET', table, 'f%d' % n), ('DEL', table), ('RPUSH', 'free:l', n), ('LTRIM', 'free:l', -20, -1)]
                for reply in c.pipeline([(*prefix, *command) for command in commands]):
                    if isinstance(reply, ServerError):
                        raise reply
                self.count += len(commands)
            c.close()
        except BaseException as error:
            self.errors.append(error)


def answered(replies):
    commands = {name: args[0] for name, unused, args in battery()}
    found = {}
    for reader, name, frames in replies:
        if frames and not frames[0].startswith(b'-'):
            found.setdefault(reader, set()).add(commands[name])
    return found


def differences(left, right, limit=20):
    out = []
    if [(reader, name) for reader, name, unused in left] != [(reader, name) for reader, name, unused in right]:
        return ['the two runs did not send the same steps']
    for (reader, name, a), (unused_reader, unused_name, b) in zip(left, right):
        if a != b:
            at = next((i for i, pair in enumerate(zip(a, b)) if pair[0] != pair[1]), min(len(a), len(b)))
            out.append('%s %s, reply %d: %r != %r' % (reader, name, at, a[at][:400] if at < len(a) else None, b[at][:400] if at < len(b) else None))
            if len(out) >= limit:
                break
    return out


def encode(replies):
    return [[reader, name, [frame.decode('latin-1') for frame in frames]] for reader, name, frames in replies]


def decode(rows):
    return [(reader, name, [frame.encode('latin-1') for frame in frames]) for reader, name, frames in rows]


def steps():
    return {name: [value.decode('latin-1') if isinstance(value, bytes) else str(value) for value in args] for name, unused, args in battery()}
