from functools import partial
import json
from pathlib import Path
import re
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import scoped_log as sl
from wire_compare import run

PACKED_ARRAY_OWN_BYTES = range(9, 13)
PATHS_OF_ANY_DOCUMENT = ((), ('$',), ('.',), ('$.*',), ('$..*',), ('$.nope',), ('.nope',), ('$[0]',))
PACK_WAIT_SECONDS = 90
SCOPED_DOCUMENTS = 300


def figures(pair, key, *path):
    frames = []
    for client in pair.sockets[0]:
        client.send('JSON.DEBUG', 'MEMORY', key, *path)
        frames.append(client.frame())
    (before, _), (after, value) = frames
    if re.sub(rb':-?\d+\r\n', b':0\r\n', before) != re.sub(rb':-?\d+\r\n', b':0\r\n', after):
        raise AssertionError(f'row {pair.rows}, JSON.DEBUG MEMORY {key} {path}: {before[:256]!r} and {after[:256]!r} differ in shape')
    pair.rows += 1
    return value


def object_own_bytes(value):
    return 2 + sum(1 + len(name.encode()) for name in value)


def record_figures(pair, key, value):
    whole = figures(pair, key)
    if figures(pair, key, '$') != [whole] or figures(pair, key, '.') != whole:
        raise AssertionError(f'{key}: the root path and the form without a path disagree')
    parts = []
    for name, child in value.items():
        part = figures(pair, key, f'$.{name}')
        if len(part) != 1 or not 0 < part[0] < whole:
            raise AssertionError(f'{key}: $.{name} occupies {part} of {whole}')
        parts.append(part[0])
        if isinstance(child, dict):
            inner = [figures(pair, key, f'$.{name}.{below}')[0] for below in child]
            if min(inner) <= 0 or object_own_bytes(child) + sum(inner) != part[0]:
                raise AssertionError(f'{key}: $.{name} is {part[0]}, its members are {inner}')
        elif isinstance(child, list):
            items = figures(pair, key, f'$.{name}[*]')
            if len(items) != len(child) or len(set(items)) != 1 or items[0] <= 0 or part[0] - sum(items) not in PACKED_ARRAY_OWN_BYTES:
                raise AssertionError(f'{key}: $.{name} is {part[0]}, its items are {items}')
    if object_own_bytes(value) + sum(parts) != whole or figures(pair, key, '$.*') != parts:
        raise AssertionError(f'{key}: the document is {whole}, its members are {parts}')
    for path in PATHS_OF_ANY_DOCUMENT:
        figures(pair, key, *path)


def observe(pair, key, record=None, exact=True):
    pair.batch([('JSON.GET', key), ('JSON.GET', key, '$..*'), ('JSON.TYPE', key, '$'),
                ('JSON.OBJKEYS', key, '$'), ('DUMP', key)])
    if record is not None:
        record_figures(pair, key, record)
    elif exact:
        pair.batch([('JSON.DEBUG', 'MEMORY', key, *path) for path in PATHS_OF_ANY_DOCUMENT], allow_errors=True)
    else:
        for path in PATHS_OF_ANY_DOCUMENT:
            figures(pair, key, *path)


def usage(pair, key):
    return pair.sockets[0][1].call('MEMORY', 'USAGE', key)


def changes(client):
    text = client.call('INFO', 'persistence').decode()
    return next(line for line in text.splitlines() if line.startswith('rdb_changes_since_last_save:'))


def same_changes(pair, when):
    counted = [changes(client) for client in pair.sockets[0]]
    if counted[0] != counted[1]:
        raise AssertionError(f'the change counters differ {when}: {counted}')


def compare(pair, protocol):
    if protocol == 3:
        pair.call('HELLO', 3)
    pair.call('DEBUG', 'PAUSE-CRON', 1)
    keys = []
    values = [
        {'title': 'alpha beta', 'body': 'a sample document', 'tag': 'x', 'num': 33,
         'tags': ['a', 'b'], 'vec': [n / 1024 for n in range(-8, 8)]},
        {'name': 'user0000123', 'age': 33, 'active': True, 'score': 57.5,
         'tags': ['one', 'two', 'three'], 'address': {'city': 'cedar', 'zip': '00123'}},
        {'': None, 'binary\x00name': 'zero\x00byte', 'long': 'é' * 57,
         'array': [False, {}, [], 0, -0.0], 'n': 2**64 - 1},
        {f'f{j}': j for j in range(16)}, {f'f{j}': j for j in range(17)},
        {'fp': [1.125, -0.0, 2.0, 0.1], 'leaf': ['z']},
    ]
    records = {}
    for i, value in enumerate(values):
        key = f'doc:{i}'
        keys.append(key)
        args = ('FPHA', 'FP32') if i == 5 else ()
        pair.call('JSON.SET', key, '$', json.dumps(value, separators=(',', ':')), *args)
        if i not in (2, 4):
            records[key] = value
        observe(pair, key, records.get(key))
        blob = pair.call('DUMP', key)
        pair.call('RESTORE', key + ':old', 0, blob)
        pair.call('COPY', key, key + ':copy')
        for copy in (key + ':old', key + ':copy'):
            observe(pair, copy, records.get(key))
            pair.call('JSON.SET', copy, '$.marker', 'true')
            observe(pair, copy)
        if pair.call('JSON.SET', key, '$', 'null', 'NX') is not None:
            raise AssertionError('NX overwrote an existing document')
        observe(pair, key, records.get(key))
    pair.call('FT.CREATE', 'docs', 'ON', 'JSON', 'PREFIX', 1, 'view:', 'SCHEMA',
              '$.name', 'AS', 'name', 'TEXT', '$.n', 'AS', 'n', 'NUMERIC', 'SORTABLE')
    for n in range(12):
        pair.call('JSON.SET', f'view:{n}', '$', json.dumps({'name': f'word {n}', 'n': n, 'obj': {'x': n}}))
    for fields in [('$',), ('name', 'n', '$.obj')]:
        pair.call('FT.SEARCH', 'docs', 'word', 'SORTBY', 'n', 'ASC', 'RETURN', len(fields), *fields, 'LIMIT', 0, 12)
    pair.call('JSON.MSET', keys[0], '$.num', '9', keys[0], '$.num', '8', keys[1], '$.age', '7')
    pair.call('JSON.MGET', *keys, '$')
    pair.call('JSON.MSET', keys[0], '$.num', '7', keys[1], '$.age', '7')
    pair.call('JSON.ARRAPPEND', keys[0], '$.tags', '"extra"')
    pair.call('JSON.ARRPOP', keys[0], '$.tags')
    pair.call('JSON.NUMINCRBY', keys[0], '$.num', '1')
    pair.call('JSON.DEL', keys[1], '$.address.city')
    pair.call('JSON.MERGE', keys[1], '$', '{"address":{"code":2}}')
    pair.call('JSON.ARRAPPEND', keys[5], '$.leaf', '"a string of more than eight bytes"')
    del records[keys[0]], records[keys[1]], records[keys[5]]
    for key in keys:
        observe(pair, key, records.get(key))

    packs = {keys[0]: values[0], keys[1]: dict(values[1], address={'zip': '00123', 'code': 2})}
    for i in (0, 1, 5):
        for copy in (f'doc:{i}:old', f'doc:{i}:copy'):
            packs[copy] = dict(values[i], marker=True)
    stays = [key for key in keys + [f'{key}:{kind}' for key in keys for kind in ('old', 'copy')]
             if key not in packs and key not in records]
    trees = {key: usage(pair, key) for key in list(packs) + stays}
    held = {key: usage(pair, key) for key in records}
    watcher = pair.connect()
    pair.batch([('WATCH', *packs, *stays, *records)], connection=watcher)
    same_changes(pair, 'before the pass')
    pair.call('DEBUG', 'PAUSE-CRON', 0)
    left, end = set(packs), time.monotonic() + PACK_WAIT_SECONDS
    while left:
        left = {key for key in left if usage(pair, key) >= trees[key]}
        if left and time.monotonic() >= end:
            raise AssertionError(f'not packed again after {PACK_WAIT_SECONDS} seconds: {sorted(left)}')
        time.sleep(0.2)
    time.sleep(2.5)
    pair.call('DEBUG', 'PAUSE-CRON', 1)
    for key in stays:
        if usage(pair, key) != trees[key]:
            raise AssertionError(f'{key} moved from {trees[key]} to {usage(pair, key)} bytes although the record cannot hold it')
    for key, size in held.items():
        if usage(pair, key) != size:
            raise AssertionError(f'{key} moved from {size} to {usage(pair, key)} bytes although nothing wrote it')
    same_changes(pair, 'after the pass')
    pair.batch([('MULTI',), ('JSON.GET', keys[0], '$.num'), ('EXEC',)], connection=watcher)
    for key, value in packs.items():
        observe(pair, key, value)
    for key in stays:
        observe(pair, key)
    for key, value in records.items():
        observe(pair, key, value)
    pair.call('JSON.MGET', *keys, '$')
    for fields in [('$',), ('name', 'n', '$.obj')]:
        pair.call('FT.SEARCH', 'docs', 'word', 'SORTBY', 'n', 'ASC', 'RETURN', len(fields), *fields, 'LIMIT', 0, 12)
    for key, value in packs.items():
        if 'marker' in value:
            pair.call('JSON.TOGGLE', key, '$.marker')
        else:
            pair.call('JSON.NUMINCRBY', key, '$.num' if 'num' in value else '$.age', 1)
        pair.call('JSON.ARRAPPEND', key, '$.tags' if 'tags' in value else '$.leaf', '"z"')
        observe(pair, key, exact=False)
    pair.call('DEBUG', 'PAUSE-CRON', 0)


def scoped(pair, mode):
    owners = sl.MODES[mode]['owners']
    pair.call('ACL', 'SETUSER', 'default', *(sl.OWNER_OPERATOR if owners else sl.OPERATOR))
    low, top = sl.MODES[mode]['low'], sl.top(mode)
    who = sl.at(mode, low, 'u1' if owners else None)
    names = [f'mine:{n}' for n in range(SCOPED_DOCUMENTS)]

    def dataset():
        client = pair.sockets[0][1]
        try:
            text = client.call(*top, 'INFO', 'memory').decode()
        except sl.ServerError:
            text = client.call('INFO', 'memory').decode()
        return int(next(line for line in text.splitlines() if line.startswith('used_memory_dataset:')).split(':')[1])

    def seen():
        for name in names[::37]:
            pair.batch([(*who, 'JSON.GET', name), (*who, 'JSON.DEBUG', 'MEMORY', name),
                        (*who, 'JSON.DEBUG', 'MEMORY', name, '$'), (*who, 'JSON.DEBUG', 'MEMORY', name, '$.*'),
                        (*who, 'JSON.DEBUG', 'MEMORY', name, '$.tags[0]'), (*who, 'MEMORY', 'USAGE', name)])
        scope = [(*top, 'DEBUG', 'CHARGE-CHECK'), (*top, 'DEBUG', 'DIGEST')]
        if sl.MODES[mode]['labelled']:
            scope.append((*top, 'LABEL', 'QUOTA', low))
        if owners:
            scope.append((*top, 'OWNERS', 'QUOTA', 'u1'))
        pair.batch(scope, allow_errors=True)

    written = pair.batch([(*who, 'JSON.SET', name, '$', json.dumps({'n': n, 'name': f'user{n:07}', 'tags': ['a', 'b']},
                                                                    separators=(',', ':'))) for n, name in enumerate(names)])
    if set(written) != {'OK'}:
        raise AssertionError(f'the scoped documents were not written: {written[:3]}')
    packed = dataset()
    seen()
    pair.batch([(*who, 'JSON.NUMINCRBY', name, '$.n', 1) for name in names])
    opened = dataset()
    if opened - packed < 100 * SCOPED_DOCUMENTS:
        raise AssertionError(f'path writes moved the data set from {packed} to {opened} bytes only')
    seen()
    end = time.monotonic() + PACK_WAIT_SECONDS
    while dataset() > packed + (opened - packed) // 4:
        if time.monotonic() >= end:
            raise AssertionError(f'the data set stayed at {dataset()} bytes, {packed} packed and {opened} opened')
        time.sleep(0.2)
    seen()
    pair.batch([(*who, 'JSON.NUMINCRBY', name, '$.n', 1) for name in names])
    seen()


def foreign(pair):
    pair.call('ACL', 'SETUSER', 'default', *sl.OPERATOR)
    low, high = sl.at('labels', 'U'), sl.at('labels', 'S')
    pair.call(*low, 'JSON.SET', 'foreign', '$', '{"n":7,"name":"short"}')
    if pair.call(*high, 'JSON.SET', 'foreign', '$', 'null', 'NX') is not None:
        raise AssertionError('foreign root NX overwrote a document')
    pair.call(*high, 'JSON.SET', 'foreign', '$', '{', 'NX', allow_errors=True)
    pair.call(*high, 'JSON.GET', 'foreign', '$')
    pair.call(*low, 'JSON.GET', 'foreign', '$')
    for path in PATHS_OF_ANY_DOCUMENT:
        pair.call(*low, 'JSON.DEBUG', 'MEMORY', 'foreign', *path, allow_errors=True)


if __name__ == '__main__':
    run([(f'compact and restored documents RESP{proto}', ('--debug-hash-seed', '29'),
          partial(compare, protocol=proto)) for proto in (2, 3)] +
        [('foreign root NX', (*sl.SCHEME, *sl.SEEDS), foreign)] +
        [(f'scoped documents across the pass, {mode}', (*sl.MODES[mode]['args'], *sl.SEEDS), partial(scoped, mode=mode))
         for mode in ('labels', 'owners', 'both')])
