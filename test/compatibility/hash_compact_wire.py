from contextlib import ExitStack
from functools import partial
from pathlib import Path
import random
import shutil
import struct
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import scoped_log as sl
from wire_compare import Comparison, run
from support import Server, ServerError

WORDS = ('amber', 'basil', 'cedar', 'delta', 'ember', 'fennel', 'gamma', 'harbor', 'indigo', 'juniper', 'kestrel', 'lumen')
SEED = ('--debug-hash-seed', '11')
LOG = ('--appendonly', 'yes', '--appendfsync', 'always', '--aof-use-rdb-preamble', 'no', '--auto-aof-rewrite-percentage', '0')
FINISH = 12
SCRIPT = ("local before = redis.call('HGETALL', KEYS[1]) redis.call('HSET', KEYS[1], 'tag', ARGV[1]) "
          "return {before, redis.call('HKEYS', KEYS[1]), redis.call('HRANDFIELD', KEYS[1], 2), redis.call('HSCAN', KEYS[1], 0, 'COUNT', 2)}")


def text(rng, size):
    return ''.join(rng.choice('abcdefghijklmnopqrstuvwxyz') for _ in range(size))


def vector(rng):
    return struct.pack('<16f', *[round(rng.uniform(-1, 1) * 1024) / 1024 for _ in range(16)])


def document(rng, number):
    return ('title', ' '.join(rng.choices(WORDS, k=3)), 'body', ' '.join(rng.choices(WORDS, k=12)),
            'tag', 't%d' % (number % 16), 'num', number, 'vec', vector(rng))


def both(pair, *command, connection=0):
    values = []
    for client in pair.sockets[connection]:
        client.send(*command)
        values.append(client.frame()[1])
    return values


def fields_of(value):
    return dict(line.split(':', 1) for line in value.decode().splitlines() if ':' in line and not line.startswith('#'))


def frames_until(pair, connection, last):
    seen = []
    for client in pair.sockets[connection]:
        frames = []
        while True:
            wire, value = client.frame()
            frames.append(wire)
            if last(value):
                break
        seen.append(frames)
    if seen[0] != seen[1]:
        raise AssertionError(f'pushed frames differ: {seen[0][-4:]!r} != {seen[1][-4:]!r}')
    pair.rows += len(seen[0])
    return seen[0]


def scanned(pair, scope, key):
    for count in (1, 2, 3, 10, 100):
        for extra in ((), ('NOVALUES',), ('MATCH', '*a*')):
            cursor, pages = 0, 0
            while True:
                reply = pair.call(*scope, 'HSCAN', key, cursor, 'COUNT', count, *extra)
                cursor, pages = int(reply[0]), pages + 1
                if cursor == 0:
                    break
                if pages > 4096:
                    raise AssertionError(f'HSCAN of {key} does not end')


def glance(pair, key, scope=()):
    pair.batch([scope + command for command in (
        ('HGETALL', key), ('HLEN', key), ('OBJECT', 'ENCODING', key), ('HSCAN', key, 0, 'COUNT', 2),
        ('HRANDFIELD', key, -3, 'WITHVALUES'), ('HRANDFIELD', key, 2), ('HRANDFIELD', key))])


def observe(pair, key, scope=(), debug=True):
    names = pair.call(*scope, 'HKEYS', key)
    probes = list(names[:6]) + ['no-such-field']
    commands = [('HLEN', key), ('HGETALL', key), ('HVALS', key), ('OBJECT', 'ENCODING', key), ('TYPE', key),
                ('HMGET', key, *probes), ('HEXISTS', key, probes[0]), ('HSTRLEN', key, probes[0]), ('HGET', key, probes[-1]),
                ('HRANDFIELD', key), ('HRANDFIELD', key, 3), ('HRANDFIELD', key, 3, 'WITHVALUES'), ('HRANDFIELD', key, -7),
                ('HRANDFIELD', key, -7, 'WITHVALUES'), ('HRANDFIELD', key, 1000), ('HRANDFIELD', key, 1000, 'WITHVALUES'),
                ('HPEXPIRETIME', key, 'FIELDS', len(probes), *probes), ('HPTTL', key, 'FIELDS', 1, 'no-such-field'), ('DUMP', key)]
    pair.batch([scope + command for command in commands])
    scanned(pair, scope, key)
    if not debug:
        return
    pair.batch([('DEBUG', 'HTSTATS-KEY', key), ('DEBUG', 'HTSTATS-KEY', key, 'full'), ('DEBUG', 'DIGEST-VALUE', key)], allow_errors=True)
    old, new = both(pair, 'DEBUG', 'OBJECT', key)
    if isinstance(old, ServerError) or isinstance(new, ServerError):
        if str(old) != str(new):
            raise AssertionError(f'DEBUG OBJECT {key}: {old!r} != {new!r}')
        return
    shape = [[part for part in value.split() if part.startswith(('encoding:', 'serializedlength:'))] for value in (old, new)]
    if len(shape[0]) != 2 or shape[0] != shape[1]:
        raise AssertionError(f'DEBUG OBJECT {key}: {old!r} != {new!r}')


def lighter(pair, key, margin=0):
    old, new = both(pair, 'MEMORY', 'USAGE', key)
    if not isinstance(old, int) or not isinstance(new, int) or new + margin >= old:
        raise AssertionError(f'MEMORY USAGE {key}: base {old!r}, candidate {new!r}, wanted at least {margin + 1} bytes less')
    return old, new


def searches(pair, probe):
    pair.batch([('FT.SEARCH', 'docs', '*', 'LIMIT', 0, 100),
                ('FT.SEARCH', 'docs', '@tag:{t3}', 'LIMIT', 0, 100),
                ('FT.SEARCH', 'docs', 'amber', 'RETURN', 2, 'title', 'num', 'SORTBY', 'num', 'ASC', 'LIMIT', 0, 100),
                ('FT.SEARCH', 'docs', '@num:[5 30]', 'SORTBY', 'num', 'DESC', 'LIMIT', 0, 100),
                ('FT.SEARCH', 'docs', '*=>[KNN 5 @vec $v AS d]', 'PARAMS', 2, 'v', probe, 'SORTBY', 'd', 'RETURN', 1, 'd', 'DIALECT', 2),
                ('FT.AGGREGATE', 'docs', '*', 'LOAD', '*', 'SORTBY', 2, '@num', 'ASC', 'LIMIT', 0, 100)], allow_errors=True)


def census(pair, scope=()):
    pair.batch([scope + ('DBSIZE',), scope + ('DEBUG', 'DIGEST')])
    old, new = both(pair, *scope, 'KEYS', '*')
    if not isinstance(old, list) or not isinstance(new, list) or sorted(old) != sorted(new):
        raise AssertionError(f'KEYS: {old!r} != {new!r}')
    pair.rows += 1


def counters(pair):
    for section, names in (('persistence', ('rdb_changes_since_last_save',)),
                           ('stats', ('expired_keys', 'expired_subkeys', 'keyspace_hits', 'keyspace_misses')), ('keyspace', ('db0',))):
        old, new = (fields_of(value) for value in both(pair, 'INFO', section))
        for name in names:
            if name in old or name in new:
                if old.get(name) != new.get(name):
                    raise AssertionError(f'INFO {section} {name}: {old.get(name)!r} != {new.get(name)!r}')
                pair.rows += 1


def build(pair, rng, scope=()):
    keys = []
    for number in range(48):
        key = f'doc:{number}'
        pair.call(*scope, 'HSET', key, *document(rng, number))
        keys.append(key)
    for number in range(8):
        key = f'nx:{number}'
        pair.batch([scope + command for command in (
            ('HSETNX', key, 'first', text(rng, 70 + number)), ('HSETNX', key, 'first', 'again'), ('HSET', key, 'second', number),
            ('HSETNX', key, 'third', ''), ('HINCRBY', key, 'second', 5))])
        keys.append(key)
    for number in range(8):
        key = f'inc:{number}'
        pair.batch([scope + command for command in (
            ('HSET', key, 'a', 1, 'b', 2, 'c', 'x'), ('HINCRBY', key, 'a', 10), ('OBJECT', 'ENCODING', key),
            ('HSET', key, 'long', text(rng, 65 + number)), ('OBJECT', 'ENCODING', key), ('HINCRBY', key, 'a', -3),
            ('HINCRBYFLOAT', key, 'b', '1.5'), ('HINCRBY', key, 'c', 1), ('HINCRBY', key, 'new', 7), ('HINCRBYFLOAT', key, 'long', 1))],
            allow_errors=True)
        keys.append(key)
    for key, count in (('wide', 40), ('edge', 47), ('huge', 60)):
        arguments = []
        for field in range(count):
            arguments += [f'field{field}', text(rng, 10 + field % 9)]
        arguments[1] = text(rng, 80)
        pair.call(*scope, 'HSET', key, *arguments)
        keys.append(key)
    pair.call(*scope, 'HSET', 'fat', 'a', text(rng, 1000), 'b', text(rng, 1000), 'c', text(rng, 1000), 'd', text(rng, 1000), 'e', text(rng, 1000))
    keys.append('fat')
    pair.call(*scope, 'HSET', 'small', 'a', 1, 'b', 'two', 'c', 3)
    keys.append('small')
    return keys


def churn(pair, rng, step, key, scope=()):
    kind = step % 12
    far = sl.FAR + step
    if kind == 0:
        commands = [('HSET', key, 'tag', 't%d' % rng.randrange(10)), ('HSET', key, 'tag', 't%d' % rng.randrange(10, 16))]
    elif kind == 1:
        commands = [('HSET', key, 'title', ' '.join(rng.choices(WORDS, k=rng.randrange(1, 6))))]
    elif kind == 2:
        commands = [('HINCRBY', key, 'num', rng.randrange(-2000, 2000)), ('HINCRBY', key, 'tag', 1)]
    elif kind == 3:
        commands = [('HSET', key, 'extra', text(rng, 5)), ('HSET', key, 'extra', text(rng, 90)), ('HSET', key, 'extra', ''), ('HDEL', key, 'extra', 'absent')]
    elif kind == 4:
        commands = [('HSETNX', key, 'extra', 10), ('HSETNX', key, 'extra', 11), ('HINCRBYFLOAT', key, 'extra', '0.5'), ('HINCRBYFLOAT', key, 'body', 1),
                    ('HDEL', key, 'extra')]
    elif kind == 5:
        commands = [('HDEL', key, 'vec'), ('HGETALL', key), ('HSET', key, 'vec', vector(rng))]
    elif kind == 6:
        commands = [('HPEXPIREAT', key, far, 'FIELDS', 2, 'tag', 'absent'), ('HPEXPIRETIME', key, 'FIELDS', 1, 'tag'), ('OBJECT', 'ENCODING', key),
                    ('HGETALL', key), ('HSCAN', key, 0, 'COUNT', 2), ('HRANDFIELD', key, -3), ('HSET', key, 'title', text(rng, 9)),
                    ('HPERSIST', key, 'FIELDS', 1, 'tag'), ('HPERSIST', key, 'FIELDS', 1, 'tag')]
    elif kind == 7:
        commands = [('HPEXPIREAT', key, 1, 'FIELDS', 1, 'tag'), ('HGETALL', key), ('HSET', key, 'tag', 't1')]
    elif kind == 8:
        commands = [('HSET', key, 'body', ' '.join(rng.choices(WORDS, k=rng.randrange(12, 30))))]
    elif kind == 9:
        commands = [('HDEL', key, 'title', 'body', 'tag', 'num', 'vec', 'extra'), ('EXISTS', key), ('HGETALL', key), ('HSET', key, *document(rng, step))]
    elif kind == 10:
        commands = [('HPEXPIREAT', key, far, 'FIELDS', 1, 'num'), ('HSET', key, 'num', step), ('OBJECT', 'ENCODING', key),
                    ('HPEXPIREAT', key, far, 'FIELDS', 1, 'num'), ('HINCRBY', key, 'num', 1), ('HDEL', key, 'num'), ('HSET', key, 'num', step)]
    else:
        commands = [('DEL', key), ('HSETNX', key, 'body', ' '.join(rng.choices(WORDS, k=13))),
                    ('HSET', key, 'title', 'one', 'tag', 't2', 'num', step, 'vec', vector(rng))]
    values = pair.batch([scope + command for command in commands], allow_errors=True)
    wanted = {6: [1, -2], 7: [2], 10: [1]}.get(kind)
    if wanted is not None and values[0] != wanted:
        raise AssertionError(f'step {step}: {commands[0][:2]!r} answered {values[0]!r}')


def grow(pair, rng):
    anchor = text(rng, 90)
    pair.call('HSET', 'grow', 'f0', anchor)
    finish = [('HSET', 'grow', 'f0', anchor)] * FINISH
    for number in range(1, 34):
        pair.batch([('MULTI',), ('HSET', 'grow', f'f{number}', text(rng, number % 7)), ('HGETALL', 'grow'), ('HKEYS', 'grow'),
                    ('HSCAN', 'grow', 0, 'COUNT', 3), ('HSCAN', 'grow', 0, 'COUNT', 1, 'NOVALUES'), ('HRANDFIELD', 'grow', -5, 'WITHVALUES'),
                    ('HRANDFIELD', 'grow', 4), ('HLEN', 'grow')] + finish + [('HGETALL', 'grow'), ('HRANDFIELD', 'grow', 3), ('EXEC',)])
        observe(pair, 'grow')
    for number in range(33, 0, -1):
        pair.batch([('MULTI',), ('HDEL', 'grow', f'f{number}'), ('HGETALL', 'grow'), ('HSCAN', 'grow', 0, 'COUNT', 2), ('HRANDFIELD', 'grow', -4)]
                   + finish + [('HGETALL', 'grow'), ('EXEC',)])
        observe(pair, 'grow')
    arguments = []
    for field in range(60):
        arguments += [f'field{field}', '']
    anchor = text(rng, 70)
    finish = [('HSET', 'huge', 'field0', anchor)] * FINISH
    pair.call('HSET', 'huge', 'field0', anchor)
    for number in range(59, 1, -1):
        pair.batch([('MULTI',), ('HDEL', 'huge', f'field{number}'), ('HGETALL', 'huge'), ('HSCAN', 'huge', 0, 'COUNT', 5), ('HRANDFIELD', 'huge', -4)]
                   + finish + [('HKEYS', 'huge'), ('EXEC',)])
        if number % 6 == 0:
            observe(pair, 'huge')
    pair.batch([('MULTI',), ('HSET', 'huge', *arguments)] + finish + [('HGETALL', 'huge'), ('EXEC',)])
    observe(pair, 'huge')


def check_plain(pair, options):
    rng = random.Random(30)
    watcher, listener, tracker = (pair.connect() for _ in range(3))
    probe = vector(rng)
    pair.call('FT.CREATE', 'docs', 'ON', 'HASH', 'PREFIX', 1, 'doc:', 'SCHEMA', 'title', 'TEXT', 'body', 'TEXT', 'tag', 'TAG',
              'num', 'NUMERIC', 'SORTABLE', 'vec', 'VECTOR', 'FLAT', 6, 'TYPE', 'FLOAT32', 'DIM', 16, 'DISTANCE_METRIC', 'L2')
    keys = build(pair, rng)
    for key in keys:
        observe(pair, key)
    docs = [key for key in keys if key.startswith('doc:')]
    for key in docs:
        lighter(pair, key, 100)
    for key in ('wide', 'edge'):
        lighter(pair, key, 500)
    searches(pair, probe)
    pair.call('RPUSH', 'ids', *range(48))
    pair.batch([('SORT', 'ids', 'BY', 'doc:*->num', 'GET', '#', 'GET', 'doc:*->title', 'GET', 'doc:*->tag'),
                ('SORT', 'ids', 'BY', 'doc:*->title', 'ALPHA', 'LIMIT', 0, 20, 'GET', 'doc:*->body')])
    pair.batch([('HSET', 'fat', 'e', 'short'), ('OBJECT', 'ENCODING', 'fat'), ('HGETALL', 'fat')])
    observe(pair, 'fat')
    lighter(pair, 'fat', 100)
    grow(pair, rng)
    keys.append('grow')
    pair.call('CONFIG', 'SET', 'notify-keyspace-events', 'KEA')
    pair.batch([('SUBSCRIBE', 'marker'), ('PSUBSCRIBE', '__key*__:*')], connection=listener)
    both(pair, 'HELLO', 3, connection=tracker)
    pair.call('CLIENT', 'TRACKING', 'on', connection=tracker)
    for step in range(360):
        key = docs[(step * 7) % len(docs)]
        if step % 40 == 3:
            pair.call('WATCH', key, connection=watcher)
            pair.call('HGET', key, 'tag', connection=tracker)
        churn(pair, rng, step, key)
        glance(pair, key)
        if step % 40 == 3:
            pair.batch([('MULTI',), ('HGETALL', key), ('EXEC',)], connection=watcher)
            pair.batch([('WATCH', key), ('MULTI',), ('HLEN', key), ('EXEC',)], connection=watcher)
            for client in pair.sockets[tracker]:
                client.send('PING')
            frames_until(pair, tracker, lambda value: value == 'PONG')
        if step % 9 == 0:
            observe(pair, key)
        if step % 30 == 7:
            pair.call('EVAL', SCRIPT, 1, key, 't%d' % (step % 16))
            pair.batch([('COPY', key, 'copied'), ('RENAME', key, 'renamed'), ('RENAME', 'renamed', key)])
            observe(pair, 'copied')
            payload = pair.call('DUMP', key)
            pair.batch([('DEL', 'copied', 'restored'), ('RESTORE', 'restored', 0, payload)])
            observe(pair, 'restored')
            lighter(pair, 'restored', 100)
        if step % 45 == 20:
            pair.call('PUBLISH', 'marker', 'done')
            frames_until(pair, listener, lambda value: isinstance(value, list) and value[:1] == [b'message'])
        if step % 120 == 60:
            searches(pair, probe)
            pair.call('DEBUG', 'RELOAD')
            for name in keys:
                observe(pair, name)
    pair.call('PUBLISH', 'marker', 'done')
    frames_until(pair, listener, lambda value: isinstance(value, list) and value[:1] == [b'message'])
    searches(pair, probe)
    census(pair)
    counters(pair)
    pair.batch([('HSET', 'reap', 'keep', text(rng, 70), 'gone', 'x'), ('HPEXPIRE', 'reap', 60, 'FIELDS', 1, 'gone'), ('OBJECT', 'ENCODING', 'reap')])
    time.sleep(0.5)
    pair.batch([('HGET', 'reap', 'gone'), ('HGETALL', 'reap'), ('OBJECT', 'ENCODING', 'reap')])
    lighter(pair, 'reap', 100)
    keys += ['reap', 'restored']
    for key in keys:
        observe(pair, key)
    used = [int(fields_of(value)['used_memory']) for value in both(pair, 'INFO', 'memory')]
    if used[1] >= used[0]:
        raise AssertionError(f'used_memory: base {used[0]}, candidate {used[1]}')
    print(f'used_memory: base {used[0]}, candidate {used[1]}', flush=True)
    pair.call('SAVE')
    files = [server.directory / 'dump.rdb' for server in pair.servers]
    with ExitStack() as stack:
        crossed = []
        for server, source in zip(pair.servers, reversed(files)):
            other = Server(server.binary, workers=0, arguments=options)
            shutil.copyfile(source, other.directory / 'dump.rdb')
            crossed.append(stack.enter_context(other))
        swapped = Comparison(*crossed)
        swapped.connect()
        census(swapped)
        for key in keys:
            observe(swapped, key)
        searches(swapped, probe)
        pair.rows += swapped.rows


def check_scoped(pair, mode):
    opts = sl.MODES[mode]
    rng = random.Random(31)
    pair.call('ACL', 'SETUSER', 'default', *(sl.OWNER_OPERATOR if opts['owners'] else sl.OPERATOR))
    low = sl.at(mode, opts['low'], 'a')
    top = sl.top(mode)
    keys = build(pair, rng, low)
    docs = [key for key in keys if key.startswith('doc:')]

    def charges():
        pair.batch([low + ('MEMORY', 'USAGE', key) for key in keys])
        pair.call(*top, 'DEBUG', 'CHARGE-CHECK')
        if opts['labelled']:
            pair.call(*top, 'LABEL', 'QUOTA', opts['low'], allow_errors=True)
        if opts['owners']:
            pair.call(*top, 'OWNERS', 'QUOTA', 'a', allow_errors=True)

    charges()
    for key in keys:
        observe(pair, key, low, debug=False)
    for step in range(240):
        key = docs[(step * 5) % len(docs)]
        churn(pair, rng, step, key, low)
        glance(pair, key, low)
        pair.call(*low, 'MEMORY', 'USAGE', key)
        if step % 9 == 0:
            observe(pair, key, low, debug=False)
        if step % 60 == 30:
            charges()
    charges()
    for key in keys:
        observe(pair, key, low, debug=False)
    census(pair, top)


def base_commands(server):
    folder = server.directory / 'appendonlydir'
    data = None
    for line in (folder / 'appendonly.aof.manifest').read_text().splitlines():
        parts = line.split()
        if 'file' in parts and 'type' in parts and parts[parts.index('type') + 1] == 'b':
            data = (folder / parts[parts.index('file') + 1]).read_bytes()
    if data is None:
        raise AssertionError('the manifest names no base file')
    by_key, at = {}, 0
    while at < len(data):
        if data[at:at + 1] != b'*':
            raise AssertionError(f'the rewritten file is not a command log at byte {at}')
        end = data.index(b'\r\n', at)
        count = int(data[at + 1:end])
        at = end + 2
        words = []
        for _ in range(count):
            end = data.index(b'\r\n', at)
            size = int(data[at + 1:end])
            words.append(data[end + 2:end + 2 + size])
            at = end + 2 + size + 2
        by_key.setdefault(words[1] if len(words) > 1 else b'', []).append(words)
    return by_key


def check_log(pair):
    rng = random.Random(32)
    keys = build(pair, rng)
    docs = [key for key in keys if key.startswith('doc:')]
    for step in range(120):
        churn(pair, rng, step, docs[(step * 5) % len(docs)])
    for step in range(0, 24, 2):
        pair.call('HPEXPIREAT', docs[step], sl.FAR + step, 'FIELDS', 1, 'title')
    pair.call('DEBUG', 'LOADAOF')
    for key in keys:
        observe(pair, key)
    before = [int(fields_of(value)['aof_rewrites']) for value in both(pair, 'INFO', 'persistence')]
    both(pair, 'BGREWRITEAOF')
    end = time.monotonic() + 60
    while True:
        states = [fields_of(value) for value in both(pair, 'INFO', 'persistence')]
        if all(int(state['aof_rewrites']) > count and state['aof_rewrite_in_progress'] == '0' and state['aof_rewrite_scheduled'] == '0'
               for state, count in zip(states, before)):
            break
        if time.monotonic() > end:
            raise AssertionError('the append-only rewrite did not finish')
        time.sleep(0.02)
    old, new = (base_commands(server) for server in pair.servers)
    if old != new:
        differing = sorted(key for key in set(old) | set(new) if old.get(key) != new.get(key))
        raise AssertionError(f'the rewritten files differ for {differing[:8]!r}')
    if not any(words[0].upper() == b'HMSET' for group in old.values() for words in group):
        raise AssertionError('the rewritten file holds no hash')
    pair.rows += len(old)
    pair.call('DEBUG', 'LOADAOF')
    for key in keys:
        observe(pair, key)
    census(pair)


def check_workers(pair):
    rng = random.Random(33)
    keys = build(pair, rng)
    docs = [key for key in keys if key.startswith('doc:')]
    for key in keys:
        observe(pair, key, debug=False)
    for step in range(240):
        key = docs[(step * 5) % len(docs)]
        churn(pair, rng, step, key)
        glance(pair, key)
        if step % 9 == 0:
            observe(pair, key, debug=False)
    for key in keys:
        observe(pair, key, debug=False)
    census(pair)


if __name__ == '__main__':
    run([('plain', SEED, partial(check_plain, options=SEED)), ('append-only file', SEED + LOG, check_log)]
        + [(mode, (*sl.MODES[mode]['args'], *sl.SEEDS), partial(check_scoped, mode=mode)) for mode in ('labels', 'owners', 'both')]
        + [('keyspace workers', SEED + ('--keyspace-threads', '2'), check_workers)])
