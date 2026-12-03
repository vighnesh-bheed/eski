import argparse
import array
import gc
import heapq
import json
import math
import multiprocessing
import os
import pickle
import random
import signal
import statistics
import struct
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from harness import Conn, Container, Server, ServerError, encode, parse_info, process_status

SCHEMA = 'eski-baseline-search-v1'
TARGETS = ('eski', 'redis-search')
VOCABULARY = ('amber', 'basil', 'cedar', 'delta', 'ember', 'fennel', 'gamma', 'harbor', 'indigo', 'juniper', 'kestrel', 'lumen',
              'maple', 'nectar', 'onyx', 'pepper', 'quartz', 'raven', 'saffron', 'tundra', 'umber', 'velvet', 'willow', 'xenon',
              'yonder', 'zephyr', 'anchor', 'bramble', 'cobalt', 'dune', 'falcon', 'glacier')
TAGS = 16
DIM = 16
HASH = 'bench:h:'
JSON_PREFIX = 'bench:j:'
NORMALIZATIONS = {
    'projection-field-order': 'Search projections are field dictionaries; the reference puts a sort key first. The projected fields, their values '
                              'and the result order must match.',
    'hybrid-execution-time': 'FT.HYBRID execution_time measures the current execution and is removed; all rows and scores must match.',
    'cursor-id': 'Cursor ids are allocated independently and are removed; every page of rows must match.',
}
KNOWN_UNEQUAL = {}
HYBRID_WINDOW = 20
CLIENT_LIMIT_PCT = 85
KNOWN_DIFFERENCES = {
    'hnsw': 'HNSW is approximate: the two engines build different graphs, and neither builds the same graph twice, so the neighbours they '
            'return for one query may differ; a reply is within the difference only when it has the same total and the same number of '
            'results and every key both replies return carries the same fields, so a wrong distance or a short or failed reply is '
            'unexpected; the request is timed with the difference counted',
    'score-ties': 'Eski orders documents with equal scores differently from the reference, and a page can end inside a group of equal scores; '
                  'replies are compared exactly and counted, a reply that also differs in its scores or in the keys of a complete group of equal '
                  'scores is an unexpected difference, and the request is timed with the difference counted',
    'number-array-format': 'The reference prints a JSON number array whose elements are all exact in half precision in its shortest half '
                           'precision form, Eski in the shortest double form; replies are compared exactly and counted, a reply that also '
                           'differs once both are parsed and their numbers rounded to half precision is an unexpected difference, and the '
                           'request is timed with the difference counted',
    'fusion-ties': 'FT.HYBRID fuses the text search\'s first %d results with the KNN list, and the text search orders documents with equal '
                   'scores differently from the reference (score-ties), so the fused rows and the total can differ (docs/search.md); a reply is within the difference only when '
                   'the KNN lists of both engines are equal, their text windows agree by the score-ties rule, and each engine\'s reply is the '
                   'fusion of its own two lists: the total is the size of their union, every row is in the union, the rows are sorted by score and '
                   'there are as many as LIMIT allows, with RRF every score is the sum of 1/(CONSTANT+rank) over the lists that hold the key and '
                   'the rows are the highest such sums, and with LINEAR every key both replies return with the same text window membership '
                   'carries the same score; the request is timed with the difference counted, and a timed reply, for which the two lists are '
                   'not fetched, that differs from the same engine\'s verify-time reply is within the difference when it is a fused reply sorted '
                   'by score with as many rows as that reply\'s page allows, because the text window can cut a group of equal scores differently '
                   'after the index is built again',
    'profile-steps': 'FT.PROFILE reports each engine\'s own execution steps, iterator tree and measurements (docs/search.md); a reply is within '
                     'the difference only when its first element, the search reply, equals the reference\'s exactly: the same total and the same '
                     'keys in the same order; the request is timed with the difference counted',
    'excerpts': 'Highlighting and summaries mark and cut the returned text with Eski\'s own excerpt boundaries (docs/search.md); a reply is within '
                'the difference only when it has the same total, the same keys in the same order and the same returned field names for every '
                'key; the request is timed with the difference counted',
    'dialect4-counts': 'With DIALECT 4 and without WITHCOUNT the reported total differs from the reference by design (docs/search.md), and the '
                       'reference can return a shorter page than LIMIT asks for; a reply is within the difference only when Eski returns exactly the '
                       'page the seeded corpus defines, the matching keys sorted by the numeric field from the offset, and the reference\'s keys are '
                       'the start of that page in the same order; the request is timed with the difference counted, and a timed reply that '
                       'differs from the same engine\'s verify-time reply is within the difference when it holds the same keys in the same order, '
                       'or, for the reference, whose fresh instances cut the same page at different lengths, when its keys are the start of the '
                       'defined page by the same rule as at verification; Eski\'s timed page must equal its verified page',
}
KNOWN_DIFFERENCES['fusion-ties'] = KNOWN_DIFFERENCES['fusion-ties'] % HYBRID_WINDOW
CONCURRENT_WRITES = {
    'concurrent-increment': 'The mget shape reads $.num of its own key and of a random second key, and in a timed mix with more than one connection '
                            'the second key can belong to another connection that is between the two halves of its numincrby-pair, which adds 3 '
                            'and then takes 3 off; a timed reply is within the race only when the second key belongs to another connection, the '
                            'first value is the verified one and the second is the verified number plus 3 in the same form; such a reply is timed '
                            'and counted apart from errors and from named differences, and verification and warmup, which run on one connection, '
                            'allow no race',
}
ERROR_DETAILS = 20
ERROR_EXAMPLES = 5
EXCERPT = 2000
SLOW_EXAMPLES = 10
SLOW_SHAPE_EXAMPLES = 3
SLOW_ARGUMENTS = 8
SLOW_ARGUMENT_WIDTH = 48
SUSTAINED_SECONDS = 60
SUSTAINED_RATE = 150000
SUSTAINED_CONNECTION_RATE = 75000
WRITES_TO_INDEXES = ('json',)


def interrupted(signum, frame):
    raise KeyboardInterrupt


def vector(rng):
    return [round(rng.uniform(-1, 1) * 1024) / 1024 for _ in range(DIM)]


def blob(values):
    return struct.pack('<%df' % len(values), *values)


class Corpus:
    def __init__(self, size, seed):
        rng = random.Random(seed)
        order = list(range(size))
        rng.shuffle(order)
        weights = [1 / (rank + 1) for rank in range(len(VOCABULARY))]
        self.size = size
        self.docs = []
        for i in range(size):
            title = ' '.join(rng.choices(VOCABULARY, weights, k=3))
            body = ' '.join(rng.choices(VOCABULARY, weights, k=12))
            self.docs.append(dict(title=title, body=body, tag='t%d' % (i % TAGS), num=order[i], vec=vector(rng),
                                  tags=['k%d' % (i % 5), 'k%d' % (i % 7)]))
        self.probes = [vector(rng) for _ in range(64)]

    def hash_frames(self):
        return [encode(('HSET', '%s%d' % (HASH, i), 'title', d['title'], 'body', d['body'], 'tag', d['tag'], 'num', d['num'], 'vec', blob(d['vec'])))
                for i, d in enumerate(self.docs)]

    def json_text(self, i, vectors=True):
        d = self.docs[i]
        value = dict(title=d['title'], body=d['body'], tag=d['tag'], num=d['num'], tags=d['tags'])
        if vectors:
            value['vec'] = d['vec']
        return json.dumps(value, separators=(',', ':'))

    def json_frames(self, vectors=True):
        return [encode(('JSON.SET', '%s%d' % (JSON_PREFIX, i), '$', self.json_text(i, vectors))) for i in range(self.size)]


def index_specs(area):
    vec_flat = ['VECTOR', 'FLAT', '6', 'TYPE', 'FLOAT32', 'DIM', str(DIM), 'DISTANCE_METRIC', 'L2']
    vec_hnsw = ['VECTOR', 'HNSW', '6', 'TYPE', 'FLOAT32', 'DIM', str(DIM), 'DISTANCE_METRIC', 'L2']
    hash_on = ['ON', 'HASH', 'PREFIX', '1', HASH, 'SCHEMA']
    json_on = ['ON', 'JSON', 'PREFIX', '1', JSON_PREFIX, 'SCHEMA']
    if area == 'search-hash':
        return {'h-fields': hash_on + ['title', 'TEXT', 'tag', 'TAG', 'num', 'NUMERIC', 'SORTABLE']}
    if area in ('search-json', 'json'):
        return {'j-fields': json_on + ['$.title', 'AS', 'title', 'TEXT', '$.tag', 'AS', 'tag', 'TAG', '$.num', 'AS', 'num', 'NUMERIC', 'SORTABLE']}
    if area == 'full-text':
        return {'h-text': hash_on + ['title', 'TEXT', 'WEIGHT', '2', 'body', 'TEXT', 'num', 'NUMERIC', 'SORTABLE']}
    if area == 'vector-search':
        return {'h-flat': hash_on + ['vec'] + vec_flat, 'h-hnsw': hash_on + ['vec'] + vec_hnsw,
                'j-flat': json_on + ['$.vec', 'AS', 'vec'] + vec_flat, 'j-hnsw': json_on + ['$.vec', 'AS', 'vec'] + vec_hnsw}
    if area == 'hybrid':
        return {'h-hybrid': hash_on + ['title', 'TEXT', 'body', 'TEXT', 'tag', 'TAG', 'num', 'NUMERIC', 'SORTABLE', 'vec'] + vec_flat}
    if area == 'by-design':
        return {'h-design': hash_on + ['title', 'TEXT', 'WEIGHT', '2', 'body', 'TEXT', 'tag', 'TAG', 'num', 'NUMERIC', 'SORTABLE']}
    if area == 'aggregate':
        return {'h-agg': hash_on + ['title', 'TEXT', 'tag', 'TAG', 'SORTABLE', 'num', 'NUMERIC', 'SORTABLE']}
    raise ValueError(area)


def storages(area):
    if area in ('search-json', 'json'):
        return ('json',)
    if area == 'vector-search':
        return ('hash', 'json')
    return ('hash',)


def shapes(area, corpus):
    words = VOCABULARY[:12]
    n = corpus.size
    out = []

    def add(name, make, kind='read', difference=None, truth=None, support=None, race=None):
        out.append(dict(name=name, make=make, kind=kind, difference=difference, truth=truth, support=support, race=race))
    if area in ('search-hash', 'search-json'):
        index = 'h-fields' if area == 'search-hash' else 'j-fields'
        title = 'title' if area == 'search-hash' else '$.title'
        add('term', lambda r: (('FT.SEARCH', index, '@title:%s' % r.choice(words), 'SORTBY', 'num', 'ASC', 'NOCONTENT', 'LIMIT', '0', '10', 'DIALECT', '2'),))
        add('tag', lambda r: (('FT.SEARCH', index, '@tag:{t%d}' % r.randrange(TAGS), 'SORTBY', 'num', 'ASC', 'NOCONTENT', 'LIMIT', '0', '10', 'DIALECT', '2'),))
        add('numeric-range', lambda r: (lambda lo: (('FT.SEARCH', index, '@num:[%d %d]' % (lo, lo + max(4, n // 20)), 'SORTBY', 'num', 'ASC', 'NOCONTENT',
                                                    'LIMIT', '0', '10', 'DIALECT', '2'),))(r.randrange(n)))
        add('combined', lambda r: (('FT.SEARCH', index, '@title:%s @tag:{t%d} @num:[0 %d]' % (r.choice(words), r.randrange(TAGS), n // 2), 'SORTBY', 'num',
                                    'DESC', 'NOCONTENT', 'LIMIT', '0', '10', 'DIALECT', '2'),))
        add('sorted-page', lambda r: (('FT.SEARCH', index, '*', 'SORTBY', 'num', 'DESC', 'LIMIT', str(r.randrange(max(1, n - 10))), '10', 'RETURN', '2', title, 'num',
                                       'DIALECT', '2'),))
        add('count', lambda r: (('FT.SEARCH', index, '@tag:{t%d}' % r.randrange(TAGS), 'LIMIT', '0', '0', 'DIALECT', '2'),))
    elif area == 'full-text':
        ties = 'score-ties'
        add('one-term', lambda r: (('FT.SEARCH', 'h-text', r.choice(words), 'WITHSCORES', 'NOCONTENT', 'LIMIT', '0', '10'),), difference=ties)
        add('two-terms', lambda r: (('FT.SEARCH', 'h-text', '%s %s' % tuple(r.sample(words, 2)), 'WITHSCORES', 'NOCONTENT', 'LIMIT', '0', '10'),), difference=ties)
        add('three-terms', lambda r: (('FT.SEARCH', 'h-text', '%s %s %s' % tuple(r.sample(words, 3)), 'WITHSCORES', 'NOCONTENT', 'LIMIT', '0', '10'),),
            difference=ties)
        add('phrase', lambda r: (('FT.SEARCH', 'h-text', '"%s %s"' % tuple(r.sample(words[:4], 2)), 'WITHSCORES', 'NOCONTENT', 'LIMIT', '0', '10'),),
            difference=ties)
        add('prefix', lambda r: (('FT.SEARCH', 'h-text', '%s*' % r.choice(words)[:3], 'WITHSCORES', 'NOCONTENT', 'LIMIT', '0', '10'),), difference=ties)
        add('either', lambda r: (('FT.SEARCH', 'h-text', '%s|%s' % tuple(r.sample(words, 2)), 'WITHSCORES', 'NOCONTENT', 'LIMIT', '0', '10'),), difference=ties)
        add('field-term', lambda r: (('FT.SEARCH', 'h-text', '@title:%s' % r.choice(words), 'WITHSCORES', 'NOCONTENT', 'LIMIT', '0', '10'),), difference=ties)
    elif area == 'vector-search':
        for index, kind in (('h-flat', None), ('h-hnsw', 'hnsw'), ('j-flat', None), ('j-hnsw', 'hnsw')):
            add('knn-' + index, (lambda index: lambda r: (('FT.SEARCH', index, '*=>[KNN 10 @vec $v AS d]', 'PARAMS', '2', 'v', blob(r.choice(corpus.probes)),
                                                           'SORTBY', 'd', 'RETURN', '1', 'd', 'DIALECT', '2'),))(index), difference=kind)
        add('range-h-flat', lambda r: (('FT.SEARCH', 'h-flat', '@vec:[VECTOR_RANGE 2.5 $v]=>{$YIELD_DISTANCE_AS: d}', 'PARAMS', '2', 'v', blob(r.choice(corpus.probes)),
                                        'SORTBY', 'd', 'LIMIT', '0', '10', 'RETURN', '1', 'd', 'DIALECT', '2'),))
    elif area == 'hybrid':
        add('knn-tag-filter', lambda r: (('FT.SEARCH', 'h-hybrid', '(@tag:{t%d})=>[KNN 10 @vec $v AS d]' % r.randrange(TAGS), 'PARAMS', '2', 'v', blob(r.choice(corpus.probes)),
                                          'SORTBY', 'd', 'RETURN', '1', 'd', 'DIALECT', '2'),))
        add('knn-text-filter', lambda r: (('FT.SEARCH', 'h-hybrid', '(@title:%s)=>[KNN 10 @vec $v AS d]' % r.choice(words[:6]), 'PARAMS', '2', 'v', blob(r.choice(corpus.probes)),
                                           'SORTBY', 'd', 'RETURN', '1', 'd', 'DIALECT', '2'),))
        add('knn-range-filter', lambda r: (('FT.SEARCH', 'h-hybrid', '(@num:[0 %d])=>[KNN 10 @vec $v AS d]' % (n // 3), 'PARAMS', '2', 'v', blob(r.choice(corpus.probes)),
                                            'SORTBY', 'd', 'RETURN', '1', 'd', 'DIALECT', '2'),))
        add('hybrid-rrf', lambda r: (('FT.HYBRID', 'h-hybrid', 'SEARCH', r.choice(words[:6]), 'VSIM', '@vec', '$q', 'KNN', '2', 'K', '10', 'COMBINE', 'RRF', '2',
                                      'CONSTANT', '60', 'LIMIT', '0', '10', 'PARAMS', '2', 'q', blob(r.choice(corpus.probes))),),
            difference='fusion-ties', support=hybrid_support)
        add('hybrid-linear', lambda r: (('FT.HYBRID', 'h-hybrid', 'SEARCH', r.choice(words[:6]), 'VSIM', '@vec', '$q', 'KNN', '2', 'K', '10', 'COMBINE', 'LINEAR', '4',
                                         'ALPHA', '0.5', 'BETA', '0.5', 'LIMIT', '0', '10', 'PARAMS', '2', 'q', blob(r.choice(corpus.probes))),),
            difference='fusion-ties', support=hybrid_support)
    elif area == 'by-design':
        add('profile-search', lambda r: (('FT.PROFILE', 'h-design', 'SEARCH', 'QUERY', '@title:%s' % r.choice(words), 'SORTBY', 'num', 'ASC', 'NOCONTENT',
                                          'LIMIT', '0', '10', 'DIALECT', '2'),), difference='profile-steps')
        add('highlight', lambda r: (('FT.SEARCH', 'h-design', '@body:%s' % r.choice(words), 'SORTBY', 'num', 'ASC', 'RETURN', '1', 'body',
                                     'HIGHLIGHT', 'FIELDS', '1', 'body', 'TAGS', '<b>', '</b>', 'LIMIT', '0', '10', 'DIALECT', '2'),), difference='excerpts')
        add('summarize', lambda r: (('FT.SEARCH', 'h-design', '@body:%s' % r.choice(words), 'SORTBY', 'num', 'ASC', 'RETURN', '1', 'body',
                                     'SUMMARIZE', 'FIELDS', '1', 'body', 'FRAGS', '2', 'LEN', '4', 'LIMIT', '0', '10', 'DIALECT', '2'),), difference='excerpts')
        add('dialect4-sorted-page', lambda r: (('FT.SEARCH', 'h-design', '@tag:{t%d}' % r.randrange(TAGS), 'SORTBY', 'num', 'ASC', 'NOCONTENT',
                                                'LIMIT', str(r.randrange(max(1, n // TAGS - 10))), '10', 'DIALECT', '4'),), difference='dialect4-counts',
            truth=lambda request: tag_page(corpus, request[0]))
    elif area == 'aggregate':
        add('group-count', lambda r: (('FT.AGGREGATE', 'h-agg', '*', 'GROUPBY', '1', '@tag', 'REDUCE', 'COUNT', '0', 'AS', 'n', 'SORTBY', '2', '@tag', 'ASC',
                                       'LIMIT', '0', '50'),))
        add('group-reducers', lambda r: (('FT.AGGREGATE', 'h-agg', '@title:%s' % r.choice(words), 'GROUPBY', '1', '@tag', 'REDUCE', 'SUM', '1', '@num', 'AS', 's',
                                          'REDUCE', 'MIN', '1', '@num', 'AS', 'lo', 'REDUCE', 'MAX', '1', '@num', 'AS', 'hi', 'REDUCE', 'COUNT_DISTINCT', '1', '@num', 'AS', 'd',
                                          'SORTBY', '2', '@tag', 'ASC', 'LIMIT', '0', '50'),))
        add('apply-sort', lambda r: (('FT.AGGREGATE', 'h-agg', '@tag:{t%d}' % r.randrange(TAGS), 'LOAD', '1', '@num', 'APPLY', '@num * 2', 'AS', 'twice',
                                      'SORTBY', '2', '@twice', 'DESC', 'LIMIT', '0', '10'),))
        add('filter', lambda r: (('FT.AGGREGATE', 'h-agg', '*', 'LOAD', '1', '@num', 'FILTER', '@num < %d' % r.randrange(1, n), 'GROUPBY', '1', '@tag',
                                  'REDUCE', 'COUNT', '0', 'AS', 'n', 'SORTBY', '2', '@tag', 'ASC', 'LIMIT', '0', '50'),))
        add('cursor', lambda r: (('CURSOR', 'h-agg', '@tag:{t%d}' % r.randrange(TAGS), 'LOAD', '1', '@num', 'SORTBY', '2', '@num', 'ASC', 'MAX', str(n),
                                  'WITHCURSOR', 'COUNT', '5'),))
    elif area == 'json':
        def key(r, owner):
            return '%s%d' % (JSON_PREFIX, owner(r))
        add('set-document', lambda r, k: (('JSON.SET', k, '$', corpus.json_text(int(k[len(JSON_PREFIX):]))),), 'write')
        add('set-path', lambda r, k: (('JSON.SET', k, '$.num', str(corpus.docs[int(k[len(JSON_PREFIX):])]['num'])),), 'write')
        add('numincrby-pair', lambda r, k: (('JSON.NUMINCRBY', k, '$.num', '3'), ('JSON.NUMINCRBY', k, '$.num', '-3')), 'write')
        add('arrappend-pop', lambda r, k: (('JSON.ARRAPPEND', k, '$.tags', '"extra"'), ('JSON.ARRPOP', k, '$.tags')), 'write')
        add('merge', lambda r, k: (('JSON.MERGE', k, '$', '{"tag":"%s"}' % corpus.docs[int(k[len(JSON_PREFIX):])]['tag']),), 'write')
        add('set-del-field', lambda r, k: (('JSON.SET', k, '$.extra', '1'), ('JSON.DEL', k, '$.extra')), 'write')
        add('get-path', lambda r, k: (('JSON.GET', k, '$.title'),), 'read')
        add('get-document', lambda r, k: (('JSON.GET', k),), 'read', 'number-array-format')
        add('mget', lambda r, k: (('JSON.MGET', k, '%s%d' % (JSON_PREFIX, r.randrange(n)), '$.num'),), 'read', race='concurrent-increment')
        add('type-strlen', lambda r, k: (('JSON.TYPE', k, '$.title'), ('JSON.STRLEN', k, '$.title')), 'read')
        add('objkeys-arrlen', lambda r, k: (('JSON.OBJKEYS', k, '$'), ('JSON.ARRLEN', k, '$.tags'), ('JSON.OBJLEN', k, '$')), 'read')
    return out


def normalize(reply):
    if isinstance(reply, ServerError):
        return ['error', str(reply)]
    if isinstance(reply, bytes):
        return reply.decode('latin-1')
    if isinstance(reply, list):
        return [normalize(item) for item in reply]
    return reply


def projection_view(reply):
    if not isinstance(reply, list):
        return reply
    out = []
    for item in reply:
        if isinstance(item, list) and len(item) % 2 == 0 and all(isinstance(name, str) for name in item[::2]):
            out.append(sorted([item[i], item[i + 1]] for i in range(0, len(item), 2)))
        else:
            out.append(item)
    return out


def tie_view(entries):
    groups = []
    for key, score in entries:
        if groups and groups[-1][0] == score:
            groups[-1][1].append(key)
        else:
            groups.append([score, [key]])
    view = [[score, sorted(keys)] for score, keys in groups[:-1]]
    if groups:
        view.append([groups[-1][0], len(groups[-1][1])])
    return view


def scored_view(reply):
    if isinstance(reply, list) and reply and isinstance(reply[0], int) and len(reply) % 2 == 1:
        return [reply[0], 'score-ties', tie_view([(reply[i], reply[i + 1]) for i in range(1, len(reply), 2)])]
    return reply


def hybrid_view(reply):
    if isinstance(reply, list) and len(reply) % 2 == 0:
        pairs = [[reply[i], reply[i + 1]] for i in range(0, len(reply), 2) if reply[i] != 'execution_time']
        for pair in pairs:
            if pair[0] == 'results' and isinstance(pair[1], list):
                rows = [dict(zip(row[::2], row[1::2])) for row in pair[1] if isinstance(row, list)]
                if all('__key' in row and '__score' in row for row in rows):
                    pair[1] = ['score-ties', tie_view([(row['__key'], row['__score']) for row in rows])]
        return pairs
    return reply


def rounded(value):
    if isinstance(value, float):
        try:
            return struct.unpack('<e', struct.pack('<e', value))[0]
        except (OverflowError, struct.error):
            return value
    if isinstance(value, list):
        return [rounded(item) for item in value]
    if isinstance(value, dict):
        return {key: rounded(item) for key, item in value.items()}
    return value


def parsed_numbers(reply):
    try:
        return [rounded(json.loads(item)) if isinstance(item, str) else item for item in reply]
    except ValueError:
        return None


def keyed(reply):
    if not isinstance(reply, list):
        return None, None
    total = None
    pairs = reply
    if reply and isinstance(reply[0], int) and len(reply) % 2 == 1:
        total, pairs = reply[0], reply[1:]
    keys = pairs[0::2]
    if len(pairs) % 2 or not all(isinstance(key, str) for key in keys) or len(set(keys)) != len(keys):
        return None, None
    return total, dict(zip(keys, pairs[1::2]))


def approximate_neighbours(eski, reference):
    if not isinstance(eski, list) or not isinstance(reference, list) or len(eski) != len(reference):
        return False
    for mine, theirs in zip(eski, reference):
        total, found = keyed(mine)
        other_total, other = keyed(theirs)
        if found is None or other is None or total != other_total or len(found) != len(other):
            return False
        if any(found[key] != other[key] for key in found.keys() & other.keys()):
            return False
    return True


def hybrid_support(request):
    argv = request[0]
    index, query, k, vector = argv[1], argv[argv.index('SEARCH') + 1], argv[argv.index('K') + 1], argv[-1]
    return (argv, ('FT.SEARCH', index, query, 'WITHSCORES', 'NOCONTENT', 'LIMIT', '0', str(HYBRID_WINDOW), 'DIALECT', '2'),
            ('FT.SEARCH', index, '*=>[KNN %s @vec $v AS d]' % k, 'PARAMS', '2', 'v', vector, 'SORTBY', 'd', 'RETURN', '1', 'd', 'DIALECT', '2'))


def fusion_rows(reply):
    pairs = dict(zip(reply[::2], reply[1::2])) if isinstance(reply, list) and len(reply) % 2 == 0 else {}
    rows = pairs.get('results')
    if not isinstance(pairs.get('total_results'), int) or not isinstance(rows, list):
        return None
    found = []
    for row in rows:
        fields = dict(zip(row[::2], row[1::2])) if isinstance(row, list) and len(row) % 2 == 0 else {}
        try:
            found.append((fields['__key'], float(fields['__score']), fields['__score']))
        except (KeyError, TypeError, ValueError):
            return None
    return pairs['total_results'], found


def fused_side(argv, support):
    if not isinstance(support, list) or len(support) != 3:
        return None
    raw, text, knn = support
    fused = fusion_rows(raw)
    if fused is None or not (isinstance(text, list) and text and isinstance(text[0], int)) or not (isinstance(knn, list) and knn and isinstance(knn[0], int)):
        return None
    total, rows = fused
    text_keys, knn_keys = text[1::2], knn[1::2]
    union = set(text_keys) | set(knn_keys)
    scores = [score for _, score, _ in rows]
    limit = int(argv[argv.index('LIMIT') + 2])
    if total != len(union) or len(rows) != min(limit, total) or any(key not in union for key, _, _ in rows) or scores != sorted(scores, reverse=True):
        return None
    if 'RRF' in argv:
        constant = float(argv[argv.index('CONSTANT') + 1])
        expected = {}
        for keys in (text_keys, knn_keys):
            for rank, key in enumerate(keys, 1):
                expected[key] = expected.get(key, 0) + 1 / (constant + rank)
        best = sorted(expected.values(), reverse=True)[:len(rows)]
        if any(abs(expected[key] - score) > 1e-9 for key, score, _ in rows) or any(abs(a - b) > 1e-9 for a, b in zip(best, scores)):
            return None
    return dict(text=text, knn=knn, window=set(text_keys), rows={key: printed for key, _, printed in rows})


def fusion_within(eski, reference, truth):
    if not truth or not (isinstance(eski, list) and isinstance(reference, list) and len(eski) == len(reference) == 1):
        return False
    argv = truth['request']
    mine, theirs = fused_side(argv, truth['eski']), fused_side(argv, truth['reference'])
    if mine is None or theirs is None or mine['knn'] != theirs['knn'] or scored_view(mine['text']) != scored_view(theirs['text']):
        return False
    if 'LINEAR' in argv:
        for key in mine['rows'].keys() & theirs['rows'].keys():
            if (key in mine['window']) == (key in theirs['window']) and mine['rows'][key] != theirs['rows'][key]:
                return False
    return True


def tag_page(corpus, argv):
    tag = argv[2][len('@tag:{'):-1]
    offset, count = int(argv[argv.index('LIMIT') + 1]), int(argv[argv.index('LIMIT') + 2])
    pages = corpus.__dict__.setdefault('tag_pages', {})
    if tag not in pages:
        pages[tag] = ['%s%d' % (HASH, i) for _, i in sorted((doc['num'], i) for i, doc in enumerate(corpus.docs) if doc['tag'] == tag)]
    return pages[tag][offset:offset + count]


def profile_view(reply):
    if isinstance(reply, list) and reply and isinstance(reply[0], list):
        return reply[0]
    return ['not a profile reply', reply]


def excerpt_view(reply):
    if not (isinstance(reply, list) and reply and isinstance(reply[0], int) and len(reply) % 2 == 1):
        return ['not a search reply', reply]
    rows = reply[1:]
    names = [sorted(pair[0] for pair in fields if isinstance(pair, list) and pair) if isinstance(fields, list) else ['not fields', fields]
             for fields in rows[1::2]]
    return [reply[0], list(zip(rows[0::2], names))]


def count_view(reply):
    if not (isinstance(reply, list) and reply and isinstance(reply[0], int) and all(isinstance(key, str) for key in reply[1:])):
        return ['not a key list', reply]
    return [len(reply) - 1, sorted(reply[1:])]


def page_within(eski, reference, truth):
    if truth is None or not (isinstance(eski, list) and isinstance(reference, list) and len(eski) == len(reference) == 1):
        return False
    mine, theirs = count_view(eski[0]), count_view(reference[0])
    if not (isinstance(mine[0], int) and isinstance(theirs[0], int)):
        return False
    return eski[0][1:] == truth and reference[0][1:] == truth[:len(reference[0]) - 1]


def within_difference(name, eski, reference, truth=None):
    if name == 'dialect4-counts':
        return page_within(eski, reference, truth)
    if name == 'fusion-ties':
        return fusion_within(eski, reference, truth)
    views = dict(zip(('profile-steps', 'excerpts'), (profile_view, excerpt_view)))
    if name in views:
        return isinstance(eski, list) and isinstance(reference, list) and len(eski) == len(reference) and \
            [views[name](item) for item in eski] == [views[name](item) for item in reference]
    if name == 'hnsw':
        return approximate_neighbours(eski, reference)
    if name == 'score-ties':
        return [scored_view(item) for item in eski] == [scored_view(item) for item in reference]
    if name == 'number-array-format':
        view = parsed_numbers(eski)
        return view is not None and view == parsed_numbers(reference)
    return False


def eski_image_option(parser):
    parser.add_argument('--eski-image-result', type=Path, help='the result of bench/stock_image.py; when it holds the given binary, Eski runs in that '
                        'container with the competitor\'s CPU set, memory cap, tmpfs and host networking, and natively otherwise')


def reference_options(parser):
    parser.add_argument('--reference-run', type=Path, help='a reference run directory or bundle whose competitor numbers for --reference-step '
                        'this run reuses: both engines are still verified, and only Eski is timed when the reference step used the same settings '
                        'and timed the same shapes')
    parser.add_argument('--reference-step', help='the step name of this measurement in the reference run')


def timed_targets(args, summary, targets=TARGETS, settings=None):
    if not getattr(args, 'reference_run', None):
        return list(targets)
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import reference_run
    return reference_run.reuse_targets(args.reference_run, args.reference_step, summary, targets, 'eski', settings or reference_run.SEARCH_SETTINGS)


def call(conn, argv):
    conn.s.sendall(encode(argv))
    return conn.reply()


def plain(request):
    return all(argv[0] not in ('CURSOR', 'FT.HYBRID', 'FT.SEARCH') for argv in request)


def execute_all(conn, requests, pipelined=False, batch_size=4096, window=256):
    found, batch = [], []

    def flush():
        if batch:
            answers = iter(conn.pipeline([encode(argv) for request in batch for argv in request], window=window))
            found.extend([normalize(next(answers)) for _ in request] for request in batch)
            batch.clear()
    for request in requests:
        if pipelined and plain(request):
            batch.append(request)
            if len(batch) >= batch_size:
                flush()
        else:
            flush()
            found.append(execute(conn, request))
    flush()
    return found


def execute(conn, request):
    replies = []
    for argv in request:
        if argv[0] == 'CURSOR':
            first = call(conn, ('FT.AGGREGATE',) + tuple(argv[1:]))
            pages = []
            while isinstance(first, list) and len(first) == 2 and isinstance(first[1], int):
                pages.append(normalize(first[0]))
                if first[1] == 0:
                    break
                first = call(conn, ('FT.CURSOR', 'READ', argv[1], first[1]))
            if not pages:
                pages.append(normalize(first))
            replies.append(['cursor-pages', pages])
        elif argv[0] == 'FT.HYBRID':
            replies.append(hybrid_view(normalize(call(conn, argv))))
        elif argv[0] == 'FT.SEARCH':
            replies.append(projection_view(normalize(call(conn, argv))))
        else:
            replies.append(normalize(call(conn, argv)))
    return replies


def draw_requests(area, corpus, shape_list, count, connections, seed):
    rng = random.Random(seed)
    owned = [list(range(owner, corpus.size, connections)) for owner in range(connections)]
    for i in range(count):
        shape = shape_list[i % len(shape_list)] if i < len(shape_list) else rng.choice(shape_list)
        owner = i % connections
        if area == 'json':
            request = shape['make'](rng, '%s%d' % (JSON_PREFIX, rng.choice(owned[owner])))
        else:
            request = shape['make'](rng)
        yield shape['name'], owner, tuple(tuple(part) for part in request)


def plan_requests(area, corpus, shape_list, count, connections, seed):
    return [dict(shape=shape, owner=owner, request=request) for shape, owner, request in draw_requests(area, corpus, shape_list, count, connections, seed)]


class Share:
    def __init__(self, table, indices):
        self.table = table
        self.indices = indices

    def __len__(self):
        return len(self.indices)

    def __getitem__(self, number):
        return self.table[self.indices[number]]


def sustained_seed(seed, level):
    return seed * 1000003 + level


def sustained_length(seconds, rate, level):
    return int(math.ceil(seconds * min(rate, SUSTAINED_CONNECTION_RATE * level)))


def sustained_plan(area, corpus, shape_list, count, connections, seed):
    started = time.perf_counter()
    collecting = gc.isenabled()
    gc.disable()
    try:
        tables, index_of = [[] for _ in range(connections)], [{} for _ in range(connections)]
        indices = [array.array('I') for _ in range(connections)]
        for shape, owner, request in draw_requests(area, corpus, shape_list, count, connections, seed):
            item = (shape, request)
            index = index_of[owner].get(item)
            if index is None:
                index = index_of[owner][item] = len(tables[owner])
                tables[owner].append(item)
            indices[owner].append(index)
        del index_of
        packed = [pickle.dumps(table, pickle.HIGHEST_PROTOCOL) for table in tables]
        del tables
        tables = []
        for owner in range(connections):
            tables.append(pickle.loads(packed[owner]))
            packed[owner] = None
    finally:
        if collecting:
            gc.enable()
    return dict(tables=tables, indices=indices, requests=count, distinct=sum(len(table) for table in tables), seconds=time.perf_counter() - started)


def plan_items(plan):
    return (item for table in plan['tables'] for item in table)


def plan_shares(plan, timed_shapes):
    shares = []
    for table, indices in zip(plan['tables'], plan['indices']):
        if all(shape in timed_shapes for shape, _ in table):
            shares.append(Share(table, indices))
        else:
            shares.append(Share(table, array.array('I', (index for index in indices if table[index][0] in timed_shapes))))
    return shares


def key_of(request):
    return repr(request)


def wait_indexed(conn, names, timeout=600):
    deadline = time.monotonic() + timeout
    while True:
        pending = []
        for name in names:
            info = conn.call('FT.INFO', name)
            fields = dict(zip(info[::2], info[1::2])) if isinstance(info, list) else {}
            indexing = fields.get(b'indexing', fields.get('indexing'))
            percent = fields.get(b'percent_indexed', fields.get('percent_indexed'))
            if str(normalize(indexing)) not in ('0', 'None') or (percent is not None and float(normalize(percent)) < 1):
                pending.append(name)
        if not pending:
            return
        if time.monotonic() > deadline:
            raise RuntimeError('indexes %s did not finish' % pending)
        time.sleep(0.002)


def load(conn, corpus, area):
    frames = []
    for storage in storages(area):
        frames += corpus.hash_frames() if storage == 'hash' else corpus.json_frames()
    started = time.perf_counter()
    replies = conn.pipeline(frames, window=256)
    seconds = time.perf_counter() - started
    bad = [r for r in replies if isinstance(r, ServerError) or (r != 'OK' and not isinstance(r, int))]
    if bad:
        raise RuntimeError('loading the corpus failed: %r' % bad[:3])
    return dict(seconds=seconds, commands=len(frames))


def build_indexes(conn, area):
    started = time.perf_counter()
    specs = index_specs(area)
    for name, argv in specs.items():
        reply = conn.call('FT.CREATE', name, *argv)
        if reply != 'OK':
            raise RuntimeError('FT.CREATE %s returned %r' % (name, reply))
    wait_indexed(conn, list(specs))
    return dict(seconds=time.perf_counter() - started, indexes=list(specs))


def memory(conn, pid, container=None):
    info = parse_info(conn.call('INFO', 'memory'))
    row = {name: int(info[name]) for name in ('used_memory', 'used_memory_rss', 'used_memory_peak') if name in info and info[name].strip().isdigit()}
    status = process_status(pid) if pid else {}
    row.update(rss_bytes=status.get('VmRSS'), peak_rss_bytes=status.get('VmHWM'))
    if container is not None:
        row['cgroup'] = container.memory().get('cgroup')
    return row


def eski_container(args):
    path = getattr(args, 'eski_image_result', None)
    if not path:
        return None, dict(native=True, reason='no --eski-image-result was given, so native Eski runs beside the containerised competitor')
    import stock_image
    found, reason = stock_image.usable(path)
    if found is None:
        return None, dict(native=True, reason=reason + '; native Eski runs beside the containerised competitor')
    if found.get('native_sha256') != stock_image.sha(args.server):
        return None, dict(native=True, reason='the image holds the binary %s and this step was given %s; native Eski runs beside the containerised '
                                              'competitor' % (found.get('native_sha256'), stock_image.sha(args.server)))
    return found['image_id'], dict(native=False, image_id=found['image_id'], differs=found.get('differs'), result=str(path))


def start_eski(args, port, folder, name, maxmemory, memory, tmpfs):
    image = getattr(args, 'eski_image', None)
    if not image:
        server = Server(args.server, port, folder, ('--maxmemory', maxmemory), cpus=args.server_cpus)
        return server, server.pid, None
    container = Container(name, image, ['--bind', '127.0.0.1', '--port', port, '--save', '', '--appendonly', 'no', '--maxmemory', maxmemory,
                                        '--memcached-port', '0'], port, folder, cpus=args.server_cpus, memory=memory, tmpfs=tmpfs,
                          options=('--workdir', '/data'))
    return container, container.pid, container


def start(target, args, port, folder):
    if target == 'eski':
        return start_eski(args, port, folder, 'eski-baseline-search-eski-%d-%d' % (port, os.getpid()), '4gb', args.server_memory,
                          '/data:rw,mode=1777,size=64m')
    container = Container('eski-baseline-search-%d-%d' % (port, os.getpid()), args.image,
                          ['redis-server', '--bind', '127.0.0.1', '--port', port, '--protected-mode', 'yes', '--save', '', '--appendonly', 'no',
                           '--maxmemory', '4gb'], port, folder, cpus=args.server_cpus, memory=args.server_memory, tmpfs='/data:rw,size=64m')
    return container, container.pid, container


def timed_within(name, got, expected, truth=None, reference=False):
    if not name:
        return False
    if name == 'dialect4-counts':
        if not (isinstance(got, list) and isinstance(expected, list) and len(got) == len(expected) == 1 and isinstance(got[0], list)
                and isinstance(expected[0], list) and isinstance(count_view(got[0])[0], int)):
            return False
        keys, verified = got[0][1:], expected[0][1:]
        if keys == verified:
            return True
        return reference and truth is not None and keys == truth[:len(keys)]
    if name == 'fusion-ties':
        return fusion_repeat(got, expected)
    return within_difference(name, got, expected)


def fused_view(reply):
    if not (isinstance(reply, list) and len(reply) == 1 and isinstance(reply[0], list)):
        return None
    pairs = {pair[0]: pair[1] for pair in reply[0] if isinstance(pair, list) and len(pair) == 2 and isinstance(pair[0], str)}
    total, results = pairs.get('total_results'), pairs.get('results')
    if not isinstance(total, int) or not (isinstance(results, list) and len(results) == 2 and results[0] == 'score-ties' and isinstance(results[1], list)):
        return None
    rows, scores = 0, []
    for group in results[1]:
        if not (isinstance(group, list) and len(group) == 2 and isinstance(group[1], (int, list))):
            return None
        try:
            scores.append(float(group[0]))
        except (TypeError, ValueError):
            return None
        rows += group[1] if isinstance(group[1], int) else len(group[1])
    return total, rows, scores


def fusion_repeat(got, expected):
    mine, theirs = fused_view(got), fused_view(expected)
    if mine is None or theirs is None:
        return False
    total, rows, scores = mine
    if any(a <= b for a, b in zip(scores, scores[1:])) or rows > total:
        return False
    if theirs[1] < theirs[0]:
        return rows == min(theirs[1], total)
    return rows == total or rows >= theirs[1]


def raced(name, request, got, expected, connections):
    if name != 'concurrent-increment' or connections < 2 or not request or len(request[0]) != 4:
        return False
    mine, other = request[0][1], request[0][2]
    if not (isinstance(mine, str) and isinstance(other, str) and mine.startswith(JSON_PREFIX) and other.startswith(JSON_PREFIX)):
        return False
    try:
        if int(mine[len(JSON_PREFIX):]) % connections == int(other[len(JSON_PREFIX):]) % connections:
            return False
    except ValueError:
        return False
    if not (isinstance(expected, list) and len(expected) == 1 and isinstance(expected[0], list) and len(expected[0]) == 2):
        return False
    first, second = expected[0]
    try:
        value = json.loads(second)
    except (TypeError, ValueError):
        return False
    if not (isinstance(value, list) and len(value) == 1 and type(value[0]) is int and second == '[%d]' % value[0]):
        return False
    return got == [[first, '[%d]' % (value[0] + 3)]]


def judged(name, got, expected, truth=None, reference=False, race=None, request=None, connections=1):
    if got == expected:
        return 'equal'
    if timed_within(name, got, expected, truth, reference):
        return 'within'
    return 'raced' if raced(race, request, got, expected, connections) else 'error'


def excerpt(value):
    text = repr(value)
    return text if len(text) <= EXCERPT else '%s... (%d characters)' % (text[:EXCERPT], len(text))


def error_record(number, shape, request, got, expected, detailed=True):
    record = dict(request=number, shape=shape)
    if detailed:
        record.update(sent=excerpt(request), expected=excerpt(expected), got=excerpt(got))
    return record


def worker(port, requests, expected, path, barrier, differences, truths=None, reference=False, races=None, connections=1, duration=None):
    conn = Conn(port, timeout=120)
    samples = []
    starts = []
    errors = []
    within = []
    concurrent = []
    count = len(requests)
    barrier.wait()
    before = time.process_time()
    origin = time.perf_counter_ns()
    deadline = origin + int(duration * 1e9) if duration else None
    number = 0
    exhausted = False
    while True:
        if number >= count:
            exhausted = deadline is not None
            break
        shape, request = requests[number]
        tick = time.perf_counter_ns()
        if deadline is not None and tick >= deadline:
            break
        try:
            got = execute(conn, request)
        except (ServerError, OSError, EOFError) as error:
            got = ['exception', str(error)]
        done = time.perf_counter_ns()
        samples.append(done - tick)
        starts.append(tick - origin)
        wanted = expected[key_of(request)]
        verdict = judged(differences.get(shape), got, wanted, (truths or {}).get(key_of(request)), reference, (races or {}).get(shape), request, connections)
        if verdict == 'error':
            errors.append(error_record(number, shape, request, got, wanted, len(errors) < ERROR_DETAILS))
        elif verdict == 'within':
            within.append(shape)
        elif verdict == 'raced':
            concurrent.append(shape)
        number += 1
    after = time.process_time()
    conn.close()
    Path(path).write_text(json.dumps(dict(ns=samples, starts=starts, plan_length=count, exhausted=exhausted, errors=errors, within=within,
                                          raced=concurrent, cpu_seconds=after - before)))


def request_text(request, width=SLOW_ARGUMENT_WIDTH):
    parts = []
    for argv in request:
        words = []
        for part in argv[:SLOW_ARGUMENTS]:
            text = part if isinstance(part, str) else repr(part)
            words.append(text if len(text) <= width else text[:width] + '...')
        if len(argv) > SLOW_ARGUMENTS:
            words.append('... %d more' % (len(argv) - SLOW_ARGUMENTS))
        parts.append(' '.join(words))
    return ' ; '.join(parts)


def slowest(shares, runs, percent=1, top=SLOW_EXAMPLES, per_shape=SLOW_SHAPE_EXAMPLES):
    every = sorted(value for _, values, _ in runs for value in values)
    if not every:
        return {}
    cut = every[min(len(every) - 1, max(0, int(round(len(every) * (100 - percent) / 100 + .5)) - 1))]
    tail, kept, by_shape_top, by_second, counts = [], {}, {}, {}, {}
    for connection, ns, starts in runs:
        share = shares[connection]
        for number, value in enumerate(ns):
            shape = share[number % len(share)][0]
            counts[shape] = counts.get(shape, 0) + 1
            heap = by_shape_top.setdefault(shape, [])
            if len(heap) < per_shape:
                heapq.heappush(heap, (value, connection, number))
            elif value > heap[0][0]:
                heapq.heapreplace(heap, (value, connection, number))
            if value < cut:
                continue
            tail.append((value, connection, number))
            kept[shape] = kept.get(shape, 0) + 1
            second = int(starts[number] // 1000000000) if number < len(starts) else None
            by_second[second] = by_second.get(second, 0) + 1

    def example(value, connection, number):
        share = shares[connection]
        shape, request = share[number % len(share)]
        offset = runs_by[connection][2][number] if number < len(runs_by[connection][2]) else None
        return dict(shape=shape, latency_us=value / 1000, connection=connection, number=number, cycle=number // len(share),
                    at_ms=offset / 1e6 if offset is not None else None, request=request_text(request))
    runs_by = {connection: (connection, ns, starts) for connection, ns, starts in runs}
    total = len(tail)
    return dict(percent=percent, threshold_us=cut / 1000, requests=total,
                by_shape={shape: dict(requests=count, share=count / total, of_shape=count / counts[shape]) for shape, count in sorted(kept.items())},
                by_second={str(second): count for second, count in sorted(by_second.items(), key=lambda pair: -1 if pair[0] is None else pair[0])},
                examples=[example(*item) for item in heapq.nlargest(top, tail)],
                examples_by_shape={shape: [example(*item) for item in sorted(heap, reverse=True)] for shape, heap in sorted(by_shape_top.items())})


def timed(port, plan, expected, connections, folder, differences=None, truths=None, reference=False, races=None, duration=None, shares=None):
    context = multiprocessing.get_context('fork')
    barrier = context.Barrier(connections + 1)
    if shares is None:
        shares = [[(p['shape'], p['request']) for p in plan if p['owner'] == k] for k in range(connections)]
    paths = [folder / ('connection-%d.json' % k) for k in range(connections)]
    processes = [context.Process(target=worker, args=(port, shares[k], expected, paths[k], barrier, dict(differences or {}), truths, reference,
                                                      dict(races or {}), connections, duration))
                 for k in range(connections)]
    gc.freeze()
    try:
        for process in processes:
            process.start()
        try:
            barrier.wait(timeout=120)
            started = time.perf_counter()
            for process in processes:
                process.join()
            seconds = time.perf_counter() - started
        finally:
            for process in processes:
                if process.is_alive():
                    process.terminate()
                    process.join()
    finally:
        gc.unfreeze()
    if any(process.exitcode for process in processes):
        raise RuntimeError('a client connection failed')
    by_shape, errors, within, concurrent, examples, cpu, runs, exhausted, used = {}, [], {}, {}, [], 0.0, [], 0, 0.0
    for number, path in enumerate(paths):
        data = json.loads(path.read_text())
        exhausted += bool(data.get('exhausted'))
        if data.get('plan_length'):
            used = max(used, len(data['ns']) / data['plan_length'])
        errors += data['errors']
        examples += [dict(error, connection=number) for error in data['errors'] if 'expected' in error][:ERROR_EXAMPLES - len(examples)]
        cpu += data.get('cpu_seconds', 0.0)
        for shape in data.get('within', []):
            within[shape] = within.get(shape, 0) + 1
        for shape in data.get('raced', []):
            concurrent[shape] = concurrent.get(shape, 0) + 1
        share = shares[number]
        for index, ns in enumerate(data['ns']):
            by_shape.setdefault(share[index][0], []).append(ns)
        runs.append((number, data['ns'], data.get('starts') or []))
    total = sum(len(v) for v in by_shape.values())
    failed = {}
    for error in errors:
        failed[error['shape']] = failed.get(error['shape'], 0) + 1
    cpus = min(connections, len(os.sched_getaffinity(0)))
    utilization = 100 * cpu / (seconds * cpus) if seconds and cpus else None
    return dict(connections=connections, requests=total, seconds=seconds, errors=len(errors), error_examples=examples,
                successful_requests_per_s=(total - len(errors)) / seconds if seconds else None,
                client_cpu_seconds=cpu, client_cpus=cpus, client_utilization_pct=utilization,
                client_limited=utilization is not None and utilization >= CLIENT_LIMIT_PCT,
                by_shape={shape: dict(requests=len(v), errors=failed.get(shape, 0), within_named_difference=within.get(shape, 0),
                                      within_concurrent_write=concurrent.get(shape, 0), latency_us=percentiles([x / 1000 for x in v]))
                          for shape, v in sorted(by_shape.items())},
                slowest=slowest(shares, runs), raw=[str(path.name) for path in paths],
                **(dict(window_seconds=duration, plan_requests=sum(len(share) for share in shares), plan_exhausted_connections=exhausted,
                        plan_used_share_max=used) if duration else {}))


def sustained_window(args):
    return args.sustained_seconds if args.area in WRITES_TO_INDEXES and getattr(args, 'sustained_seconds', 0) else None


def fields_of(reply):
    if isinstance(reply, dict):
        pairs = list(reply.items())
    elif isinstance(reply, list):
        pairs = list(zip(reply[::2], reply[1::2]))
    else:
        return {}
    return {(key.decode('latin-1') if isinstance(key, bytes) else str(key)): value for key, value in pairs}


def figure(value):
    if isinstance(value, bytes):
        value = value.decode('latin-1')
    try:
        found = float(value)
    except (TypeError, ValueError):
        return None
    return found if found == found else None


def gc_cycles(port, names):
    found = {}
    conn = Conn(port, timeout=120)
    try:
        for name in names:
            try:
                info = conn.call('FT.INFO', name)
            except ServerError as error:
                found[name] = dict(error=str(error))
                continue
            stats = fields_of(fields_of(info).get('gc_stats'))
            found[name] = {field: figure(stats.get(field)) for field in ('total_cycles', 'total_ms_run', 'bytes_collected')}
    finally:
        conn.close()
    return found


def window_check(before, after):
    collections, reported = {}, False
    for name, row in sorted(after.items()):
        first, last = (before.get(name) or {}).get('total_cycles'), row.get('total_cycles')
        if first is not None and last is not None:
            reported = True
            collections[name] = last - first
    count = sum(collections.values())
    valid = not reported or count >= 1
    return dict(gc_before=before, gc_after=after, collections=collections, collections_reported=reported, window_valid=valid,
                **({} if valid else dict(window_invalid='the engine reports index collections and none ran in the window')))


def tally(rows):
    errors, within = {}, {}
    for row in rows:
        target = row.get('target')
        for level in row.get('levels', []) + row.get('sustained', []):
            for shape, entry in level['by_shape'].items():
                if entry['errors']:
                    errors.setdefault(target, {})[shape] = errors.setdefault(target, {}).get(shape, 0) + entry['errors']
                if entry.get('within_named_difference'):
                    within.setdefault(target, {})[shape] = within.setdefault(target, {}).get(shape, 0) + entry['within_named_difference']
        for shape, count in (row.get('warmup') or {}).get('errors_by_shape', {}).items():
            errors.setdefault(target, {})[shape] = errors.setdefault(target, {}).get(shape, 0) + count
    return errors, within


def concurrent_writes(rows):
    counts = {}
    for row in rows:
        for level in row.get('levels', []) + row.get('sustained', []):
            for shape, entry in level['by_shape'].items():
                if entry.get('within_concurrent_write'):
                    target = counts.setdefault(row.get('target'), {})
                    target[shape] = target.get(shape, 0) + entry['within_concurrent_write']
    return counts


def percentiles(values):
    ordered = sorted(values)
    if not ordered:
        return {}
    return {('p%g' % q): ordered[min(len(ordered) - 1, max(0, int(round(len(ordered) * q / 100 + .5)) - 1))] for q in (50, 90, 99, 99.9)} | dict(max=ordered[-1], mean=statistics.fmean(ordered))


def verify(args, corpus, shape_list, plans, folder, wide=None):
    ports = dict(eski=args.port, **{'redis-search': args.port + 1})
    engines = {}
    replies = {}
    supports = {}
    shape_support = {shape['name']: shape.get('support') for shape in shape_list}
    try:
        for target in TARGETS:
            engines[target] = start(target, args, ports[target], folder / ('verify-' + target))
        distinct = {}
        for plan in plans.values():
            for item in plan:
                distinct.setdefault(key_of(item['request']), (item['shape'], item['request']))
        for plan in (wide or {}).values():
            for shape, request in plan_items(plan):
                distinct.setdefault(key_of(request), (shape, request))
        for target in TARGETS:
            conn = Conn(ports[target], timeout=120)
            try:
                load(conn, corpus, args.area)
                build_indexes(conn, args.area)
                replies[target] = dict(zip(distinct, execute_all(conn, [request for _, request in distinct.values()], args.area in WRITES_TO_INDEXES)))
                supports[target] = {key: [normalize(call(conn, argv)) for argv in shape_support[shape](request)]
                                    for key, (shape, request) in distinct.items() if shape_support.get(shape)}
            finally:
                conn.close()
    finally:
        for handle, _, _ in engines.values():
            handle.stop()
    by_shape = {shape['name']: dict(checked=0, equal=0, within_named_difference=0, beyond_named_difference=0, differences=[],
                                    difference=shape['difference']) for shape in shape_list}
    shape_truth = {shape['name']: shape.get('truth') for shape in shape_list}
    for key, (shape, request) in distinct.items():
        row = by_shape[shape]
        row['checked'] += 1
        reference = replies['redis-search'][key]
        if args.corrupt_check == shape and row['checked'] == 1:
            reference = reference + ['deliberately wrong expectation']
        if replies['eski'][key] == reference:
            row['equal'] += 1
            continue
        truth = shape_truth[shape](request) if shape_truth.get(shape) else None
        if shape_support.get(shape):
            truth = dict(request=request[0], eski=supports['eski'][key], reference=supports['redis-search'][key])
        if row['difference'] and within_difference(row['difference'], replies['eski'][key], reference, truth):
            row['within_named_difference'] += 1
        else:
            row['beyond_named_difference'] += 1
        if len(row['differences']) < 5:
            row['differences'].append(dict(request=[[part if isinstance(part, str) else repr(part) for part in argv] for argv in request],
                                           eski=replies['eski'][key], reference=reference))
    expected = {target: replies[target] for target in TARGETS}
    (folder / 'verification.json').write_text(json.dumps(by_shape, indent=1, default=repr) + '\n')
    return by_shape, expected


def measure(args, corpus, plans, verified, timed_shapes, folder, rows, differences=None, targets=TARGETS, truths=None, races=None, wide=None):
    differences = differences or {}
    wide_shares = {level: plan_shares(plan, timed_shapes) for level, plan in (wide or {}).items()}
    for rep in range(1, args.repetitions + 1):
        order = TARGETS if rep % 2 else tuple(reversed(TARGETS))
        for target in [target for target in order if target in targets]:
            expected = verified[target]
            for variant in (('noindex', 'index') if args.area == 'json' else ('index',)):
                directory = folder / ('rep-%d-%s-%s' % (rep, target, variant))
                directory.mkdir()
                handle, pid, container = start(target, args, args.port, directory / 'server')
                row = dict(rep=rep, target=target, variant=variant, order=list(order))
                if target == 'eski':
                    row['eski_runtime'] = 'container' if getattr(args, 'eski_image', None) else 'native'
                rows.append(row)
                try:
                    conn = Conn(args.port, timeout=120)
                    row['memory_empty'] = memory(conn, pid, container)
                    row['load'] = load(conn, corpus, args.area)
                    row['memory_loaded'] = memory(conn, pid, container)
                    if variant == 'index':
                        row['index_build'] = build_indexes(conn, args.area)
                        row['memory_indexed'] = memory(conn, pid, container)
                        if 'used_memory' in row['memory_indexed'] and 'used_memory' in row['memory_loaded']:
                            row['index_bytes'] = row['memory_indexed']['used_memory'] - row['memory_loaded']['used_memory']
                    if 'used_memory' in row['memory_loaded'] and 'used_memory' in row['memory_empty']:
                        row['bytes_per_document'] = (row['memory_loaded']['used_memory'] - row['memory_empty']['used_memory']) / max(1, row['load']['commands'])
                    warm = [(p['shape'], p['request']) for p in plans['warmup'] if p['shape'] in timed_shapes]
                    failed = {}
                    examples = []
                    for number, (shape, request) in enumerate(warm):
                        got = execute(conn, request)
                        wanted = expected[key_of(request)]
                        if judged(differences.get(shape), got, wanted, (truths or {}).get(key_of(request)), target == 'redis-search') == 'error':
                            failed[shape] = failed.get(shape, 0) + 1
                            if len(examples) < ERROR_EXAMPLES:
                                examples.append(error_record(number, shape, request, got, wanted))
                    row['warmup'] = dict(requests=len(warm), errors=sum(failed.values()), errors_by_shape=failed, error_examples=examples)
                    conn.close()
                    row['levels'] = []
                    for level in args.connections:
                        plan = [p for p in plans[level] if p['shape'] in timed_shapes]
                        level_dir = directory / ('connections-%d' % level)
                        level_dir.mkdir()
                        row['levels'].append(timed(args.port, plan, expected, level, level_dir, differences, truths, target == 'redis-search', races))
                    if sustained_window(args) and variant == 'index':
                        row['sustained'] = []
                        for level in args.connections:
                            level_dir = directory / ('sustained-connections-%d' % level)
                            level_dir.mkdir()
                            before = gc_cycles(args.port, list(index_specs(args.area)))
                            found = timed(args.port, None, expected, level, level_dir, differences, truths, target == 'redis-search', races,
                                          sustained_window(args), wide_shares[level])
                            found.update(window_check(before, gc_cycles(args.port, list(index_specs(args.area)))))
                            if target == 'redis-search' and not found['collections_reported']:
                                found.update(window_valid=False, window_invalid='the competitor reported no index collections')
                            if found.get('plan_exhausted_connections'):
                                found.update(window_valid=False, window_invalid='%d connections reached the end of the window\'s plan of %d requests before '
                                                                                'the window ended; no request is sent twice, so --sustained-rate must be '
                                                                                'raised' % (found['plan_exhausted_connections'], found['plan_requests']))
                            row['sustained'].append(found)
                    conn = Conn(args.port, timeout=120)
                    row['memory_after'] = memory(conn, pid, container)
                    conn.close()
                finally:
                    handle.stop()


def main():
    parser = argparse.ArgumentParser(description='Search, aggregation, vector, hybrid and JSON workloads on Eski and on the pinned Redis 8.12.0 image: '
                                     'the same seeded corpus and the same requests go to both, every distinct request is first sent to both engines '
                                     'and its replies compared, only requests whose replies were compared are timed, the engine order alternates by '
                                     'repetition, and every repetition keeps raw per-request latencies, error counts, load and index build times and memory.')
    parser.add_argument('--area', required=True, choices=('search-hash', 'search-json', 'full-text', 'vector-search', 'hybrid', 'aggregate', 'json',
                                                          'by-design'))
    parser.add_argument('--server', type=Path, required=True)
    parser.add_argument('--image', required=True, help='local image ID of the pinned Redis 8.12.0 image')
    parser.add_argument('--server-cpus', required=True)
    parser.add_argument('--port', type=int, required=True, help='first of two loopback ports')
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--documents', type=int, default=20000)
    parser.add_argument('--requests', type=int, default=5000, help='timed requests per connection level')
    parser.add_argument('--warmup', type=int, default=500)
    parser.add_argument('--repetitions', type=int, default=4)
    parser.add_argument('--connections', default='1,8')
    parser.add_argument('--seed', type=int, default=9137)
    parser.add_argument('--server-memory', default='8g')
    parser.add_argument('--sustained-seconds', type=int, default=SUSTAINED_SECONDS,
                        help='the json area: after the request-count levels of the indexed variant, each connection level runs again for this many '
                             'seconds on a plan of its own drawn from the same seeded generator, so the window holds the periodic index upkeep of '
                             'every engine; 0 leaves it out')
    parser.add_argument('--sustained-rate', type=int, default=SUSTAINED_RATE,
                        help='the highest request rate a sustained window\'s plan is drawn for: each level\'s plan holds the window\'s seconds times '
                             'this rate, or %d requests per second per connection where that is lower, so no request is sent twice in a window; a '
                             'connection that reaches the end of its plan ends its window, which is then invalid' % SUSTAINED_CONNECTION_RATE)
    parser.add_argument('--verify-only', action='store_true',
                        help='only the comparison of every distinct request with the reference: those of the request-count plans and, in the json '
                             'area, those of the sustained window plans, which are drawn as for a timed run; nothing is timed')
    parser.add_argument('--corrupt-check', help='deliberately corrupt the expected reply of the first request of this shape, to prove the check fails')
    reference_options(parser)
    eski_image_option(parser)
    args = parser.parse_args()
    args.connections = [int(v) for v in args.connections.split(',')]
    if args.documents < TAGS or args.requests < 1 or args.repetitions < 1 or min(args.connections) < 1 or args.sustained_seconds < 0 or args.sustained_rate < 1:
        parser.error('invalid sizes')
    args.out = args.out.resolve()
    args.out.mkdir(parents=True)
    signal.signal(signal.SIGTERM, interrupted)
    args.eski_image, eski_runtime = eski_container(args)
    corpus = Corpus(args.documents, args.seed)
    shape_list = shapes(args.area, corpus)
    plans = {level: plan_requests(args.area, corpus, shape_list, args.requests, level, args.seed + level) for level in args.connections}
    plans['warmup'] = plan_requests(args.area, corpus, shape_list, args.warmup, 1, args.seed - 1)
    window = sustained_window(args)
    wide = {} if not window else {
        level: sustained_plan(args.area, corpus, shape_list, sustained_length(window, args.sustained_rate, level), level, sustained_seed(args.seed, level))
        for level in args.connections}
    summary = dict(schema=SCHEMA, area=args.area, documents=args.documents, seed=args.seed, requests=args.requests, warmup=args.warmup,
                   sustained_seconds=sustained_window(args), sustained_rate=args.sustained_rate if sustained_window(args) else None,
                   sustained_plan={str(level): dict(requests=plan['requests'], distinct=plan['distinct'], seconds=round(plan['seconds'], 3),
                                                    seed=sustained_seed(args.seed, level)) for level, plan in wide.items()},
                   repetitions=args.repetitions, connections=args.connections, reference_image=args.image,
                   server=str(args.server), eski_container=eski_runtime,
                   server_cpus=args.server_cpus, client_cpus=sorted(os.sched_getaffinity(0)), indexes=index_specs(args.area),
                   shapes=[dict(name=s['name'], kind=s['kind'], difference=s['difference'], documented=KNOWN_DIFFERENCES.get(s['difference']),
                                race=s['race'], race_documented=CONCURRENT_WRITES.get(s['race'])) for s in shape_list],
                   normalizations=NORMALIZATIONS, timed=not args.verify_only, rows=[], exit_code=1)
    report = args.out / 'summary.json'
    try:
        verification, expected = verify(args, corpus, shape_list, plans, args.out, wide)
        summary['verification'] = verification
        unequal = [name for name, row in verification.items() if row['beyond_named_difference']]
        unexpected = [name for name in unequal if name not in KNOWN_UNEQUAL]
        timed_shapes = {name for name, row in verification.items() if not row['beyond_named_difference']}
        summary['dropped_shapes'] = {name: 'replies differ from the reference: %d of %d equal%s' % (
            verification[name]['equal'], verification[name]['checked'], '; ' + KNOWN_UNEQUAL[name] if name in KNOWN_UNEQUAL else '; not expected') for name in unequal}
        summary['unexpected_differences'] = unexpected
        summary['timed_shapes'] = sorted(timed_shapes)
        summary['timed_targets'] = timed_targets(args, summary)
        if not args.verify_only and timed_shapes:
            truth_of = {s['name']: s['truth'] for s in shape_list if s.get('truth')}
            truths = {key_of(item['request']): truth_of[item['shape']](item['request']) for plan in plans.values() for item in plan
                      if item['shape'] in truth_of}
            truths.update({key_of(request): truth_of[shape](request) for plan in wide.values() for shape, request in plan_items(plan) if shape in truth_of})
            measure(args, corpus, plans, expected, timed_shapes, args.out, summary['rows'], {s['name']: s['difference'] for s in shape_list},
                    summary['timed_targets'], truths, {s['name']: s['race'] for s in shape_list if s['race']}, wide)
        summary['timed_errors_by_target'], summary['timed_within_named_difference_by_target'] = tally(summary['rows'])
        summary['timed_within_concurrent_write_by_target'] = concurrent_writes(summary['rows'])
        errors = sum(count for shapes in summary['timed_errors_by_target'].values() for count in shapes.values())
        summary['timed_errors'] = errors
        summary['exit_code'] = int(bool(unexpected) or not timed_shapes or bool(errors))
    except KeyboardInterrupt:
        summary['error'] = 'interrupted'
        summary['exit_code'] = 130
        raise
    finally:
        report.write_text(json.dumps(summary, indent=1, default=repr) + '\n')
    return summary['exit_code']


if __name__ == '__main__':
    sys.exit(main())
