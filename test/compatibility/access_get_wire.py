from functools import partial
from pathlib import Path
import socket
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import scoped_log as sl
from wire_compare import ServerError, encode, run

LIVE = b'live\x00value'
TOP_ERROR = 'ERR this command needs a label that dominates the whole label scheme'
KEYMISS = b'__keyevent@0__:keymiss'


def compare_counters(pair, prefix):
    fields = {b'keyspace_hits', b'keyspace_misses', b'expired_keys', b'evicted_keys'}
    results = []
    for client in pair.sockets[0]:
        client.send(*prefix, 'INFO', 'stats')
        _, info = client.frame()
        lines = [line for line in info.split(b'\r\n') if line.partition(b':')[0] in fields]
        results.append(lines)
    if len(results[0]) != len(fields) or results[0] != results[1]:
        raise AssertionError(results)
    pair.rows += len(fields)


def exercise(pair, mode):
    scoped = bool(mode)
    owners = scoped and sl.MODES[mode]['owners']
    admin = sl.top(mode) if scoped else ()
    low = sl.at(mode, sl.MODES[mode]['low'], 'alpha') if scoped else ()
    other = sl.at(mode, sl.MODES[mode]['top'], 'beta') if scoped else ()
    if scoped:
        pair.call('ACL', 'SETUSER', 'default', *(sl.OWNER_OPERATOR if owners else sl.OPERATOR))
    app = pair.connect()
    privileges = ['on', 'nopass', '~*', '&*', '+@all']
    if scoped:
        privileges.extend(['clearance:*', 'trust:*'])
    if owners:
        privileges.append('owner:alpha')
    pair.call(*admin, 'ACL', 'SETUSER', 'app', *privileges)
    pair.call('AUTH', 'app', 'x', connection=app)
    pair.call('SET', 'mine', b'live\x00value', connection=app)
    if pair.call('GET', 'mine', connection=app) != b'live\x00value':
        raise AssertionError('implicit GET missed its own write')
    pair.call(*low, 'SET', 'low-only', 'lower')
    pair.call(*other, 'SET', 'other-only', 'other')
    pair.call(*low, 'LPUSH', 'list', 'x')
    bad = pair.call(*low, 'GET', 'list', allow_errors=True)
    if not isinstance(bad, ServerError) or 'WRONGTYPE' not in str(bad):
        raise AssertionError(bad)
    pair.call(*admin, 'DEBUG', 'SET-ACTIVE-EXPIRE', 0)
    for policy in ('noeviction', 'allkeys-lfu'):
        pair.call(*admin, 'CONFIG', 'SET', 'maxmemory-policy', policy)
        for n in range(32):
            scope = low if n % 2 == 0 else other
            pair.batch([(*scope, 'GET', key) for key in ('low-only', 'other-only', 'missing', 'list')], allow_errors=True)
            pair.batch([('GET', 'mine'), ('GET', 'missing')], connection=app)
            pair.call(*scope, 'RANDOMKEY')
        if policy == 'allkeys-lfu':
            for scope in (low, other):
                for key in ('low-only', 'other-only', 'list'):
                    pair.call(*scope, 'OBJECT', 'FREQ', key)
        if owners:
            for owner in ('alpha', 'beta'):
                pair.call(*admin, 'OWNERS', 'INFO', owner)
    pair.call(*low, 'SET', 'short', 'temporary', 'PX', 5)
    time.sleep(0.1)
    if pair.call(*low, 'GET', 'short') is not None:
        raise AssertionError('lazy expiry left a value visible')
    pair.call(*low, 'EXISTS', 'short')
    if owners:
        pair.call(*admin, 'OWNERS', 'INFO', 'alpha')
    pair.batch([('MULTI',), ('GET', 'mine'), ('EXEC',)], connection=app)
    pair.call('EVAL_RO', "return redis.call('GET',KEYS[1])", 1, 'mine', connection=app)
    pair.call(*admin, 'ACL', 'SETUSER', 'app', '-get')
    if not isinstance(pair.call('GET', 'mine', connection=app, allow_errors=True), ServerError):
        raise AssertionError('revoked GET succeeded')
    pair.call(*admin, 'ACL', 'SETUSER', 'app', '+get')
    pair.call('GET', 'mine', connection=app)
    compare_counters(pair, admin)


def expect(value, wanted, what):
    if value != wanted:
        raise AssertionError(f'{what}: {value!r} != {wanted!r}')


def login(pair, admin, name, rules, owner=None):
    privileges = ['on', 'nopass', '~*', '&*', '+@all', *rules]
    if owner:
        privileges.append('owner:' + owner)
    expect(pair.call(*admin, 'ACL', 'SETUSER', name, *privileges), 'OK', 'ACL SETUSER ' + name)
    connection = pair.connect()
    expect(pair.call('AUTH', name, 'x', connection=connection), 'OK', 'AUTH ' + name)
    return connection


def without_id(value):
    if isinstance(value, dict):
        return {key: item for key, item in value.items() if key != b'id'}
    return value


def pipeline(pair, connection, commands, hello_rows=(), allow_errors=False):
    clients = pair.sockets[connection]
    request = b''.join(encode(cmd) for cmd in commands)
    for client in clients:
        client.socket.sendall(request)
    values = []
    for n, cmd in enumerate(commands):
        left, value = clients[0].frame()
        right, other = clients[1].frame()
        same = without_id(value) == without_id(other) if n in hello_rows else left == right
        if not same:
            raise AssertionError(f'row {pair.rows}, {cmd[:2]!r}: {left[:256]!r} != {right[:256]!r}')
        if isinstance(value, ServerError) and not allow_errors:
            raise AssertionError(f'unexpected reference error for {cmd[:2]!r}: {value}')
        pair.rows += 1
        values.append(value)
    return values


def receive(pair, connection):
    left, value = pair.sockets[connection][0].frame()
    right, _ = pair.sockets[connection][1].frame()
    if left != right:
        raise AssertionError(f'row {pair.rows}, unrequested frame: {left[:256]!r} != {right[:256]!r}')
    pair.rows += 1
    return value


def closed(pair, connection, *cmd):
    for client in pair.sockets[connection]:
        client.socket.settimeout(5)
        try:
            client.send(*cmd)
            client.frame()
        except socket.timeout:
            raise AssertionError(f'{cmd[:1]!r} was neither answered nor followed by a close')
        except (EOFError, OSError):
            continue
        raise AssertionError(f'{cmd[:1]!r} was answered on a connection that should be closed')
    pair.rows += 1


def counter(pair, prefix, field):
    values = []
    for client in pair.sockets[0]:
        client.send(*prefix, 'INFO', 'stats')
        _, info = client.frame()
        values.append([int(line.partition(b':')[2]) for line in info.split(b'\r\n') if line.partition(b':')[0] == field])
    if len(values[0]) != 1 or values[0] != values[1]:
        raise AssertionError((field, values))
    pair.rows += 1
    return values[0][0]


def scan_all(pair, connection):
    cursor = b'0'
    for _ in range(100000):
        cursor, _ = pair.call('SCAN', cursor, 'COUNT', 100, connection=connection)
        if cursor == b'0':
            return
    raise AssertionError('SCAN did not finish')


def watchers(pair, owners, admin, low, scope, app):
    spy = login(pair, admin, 'spy', ('clearance:*',), 'bob' if owners else None)
    tracker = pair.connect()
    expect(pair.call('AUTH', 'spy', 'x', connection=tracker), 'OK', 'AUTH spy')
    pipeline(pair, tracker, [('HELLO', 3)], hello_rows={0})
    expect(pair.call('CLIENT', 'TRACKING', 'ON', connection=tracker), 'OK', 'CLIENT TRACKING ON')
    pair.batch([('GET', 'mine'), ('GET', 'low-only')], connection=tracker)
    expect(pair.call('WATCH', 'mine', 'low-only', connection=spy), 'OK', 'WATCH')
    reads = [('GET', 'mine'), ('GET', 'missing')] * 32
    for policy in ('noeviction', 'allkeys-lfu'):
        expect(pair.call(*admin, 'CONFIG', 'SET', 'maxmemory-policy', policy), 'OK', 'maxmemory-policy')
        expect(pair.batch(reads, connection=app), [LIVE, None] * 32, 'GET beside a watcher and a tracker')
        expect(pair.call(*low, 'GET', 'low-only'), b'lower', 'GET low-only')
        if policy == 'noeviction':
            values = pair.batch([('MULTI',), ('GET', 'mine'), ('EXEC',)], connection=spy)
            if not isinstance(values[2], list):
                raise AssertionError(f'a GET elsewhere aborted the watching transaction: {values!r}')
            expect(pair.call('UNWATCH', connection=spy), 'OK', 'UNWATCH')
            expect(pair.call('WATCH', 'mine', 'low-only', connection=spy), 'OK', 'WATCH again')
        else:
            pair.call(*low, 'RANDOMKEY')
            pair.call(*scope, 'OBJECT', 'FREQ', 'mine')
    expect(pair.call(*admin, 'CONFIG', 'SET', 'maxmemory-policy', 'noeviction'), 'OK', 'maxmemory-policy')
    expect(pair.call('PING', connection=tracker), 'PONG', 'the tracker received an invalidation')
    compare_counters(pair, admin)


def keymiss(pair, admin, app):
    expect(pair.call(*admin, 'CONFIG', 'SET', 'notify-keyspace-events', 'KEm'), 'OK', 'notify-keyspace-events')
    sub = pair.connect()
    expect(pair.call('AUTH', 'app', 'x', connection=sub), 'OK', 'AUTH app')
    expect(pair.call('SUBSCRIBE', KEYMISS, connection=sub), [b'subscribe', KEYMISS, 1], 'SUBSCRIBE')
    expect(pair.batch([('GET', 'missing'), ('GET', 'mine')], connection=app), [None, LIVE], 'GET with notifications on')
    expect(receive(pair, sub), [b'message', KEYMISS, b'missing'], 'keymiss message')
    expect(pair.call('PING', connection=sub), [b'pong', b''], 'a second message')
    expect(pair.call(*admin, 'CONFIG', 'SET', 'notify-keyspace-events', ''), 'OK', 'notify-keyspace-events')


def no_touch(pair, admin, scope, app):
    expect(pair.call(*admin, 'CONFIG', 'SET', 'maxmemory-policy', 'allkeys-lfu'), 'OK', 'maxmemory-policy')
    expect(pair.call('SADD', 'members', *('m%d' % n for n in range(16)), connection=app), 16, 'SADD')
    expect(pair.call('CLIENT', 'NO-TOUCH', 'ON', connection=app), 'OK', 'CLIENT NO-TOUCH ON')
    commands = []
    for n in range(32):
        commands.append(('GET', 'mine'))
        if n % 4 == 3:
            commands.extend([('RANDOMKEY',), ('SRANDMEMBER', 'members'), ('SRANDMEMBER', 'members', -3)])
    values = pair.batch(commands, connection=app)
    expect([value for value, cmd in zip(values, commands) if cmd[0] == 'GET'], [LIVE] * 32, 'GET under NO-TOUCH')
    expect(pair.call('CLIENT', 'NO-TOUCH', 'OFF', connection=app), 'OK', 'CLIENT NO-TOUCH OFF')
    expect(pair.batch([('GET', 'mine')] * 8, connection=app), [LIVE] * 8, 'GET after NO-TOUCH')
    pair.call(*scope, 'OBJECT', 'FREQ', 'mine')
    pair.batch([('RANDOMKEY',), ('SRANDMEMBER', 'members', 5)], connection=app)
    expect(pair.call(*admin, 'CONFIG', 'SET', 'maxmemory-policy', 'noeviction'), 'OK', 'maxmemory-policy')


def ttl_churn(pair, owners, admin, app):
    expect(pair.call('SET', 't', 'v', 'EX', 1000, connection=app), 'OK', 'SET EX')
    expect(pair.batch([('GET', 'mine')] * 5, connection=app), [LIVE] * 5, 'GET beside a deadline')
    expect(pair.call('PERSIST', 't', connection=app), 1, 'PERSIST')
    expect(pair.batch([('GET', 'mine')] * 5, connection=app), [LIVE] * 5, 'GET after PERSIST')
    if owners:
        pair.call(*admin, 'OWNERS', 'INFO', 'alpha')
    expired = counter(pair, admin, b'expired_keys')
    expect(pair.call('SET', 't', 'v', 'PX', 5, connection=app), 'OK', 'SET PX')
    time.sleep(0.1)
    expect(pair.batch([('GET', 'mine'), ('GET', 't')], connection=app), [LIVE, None], 'GET past the deadline')
    expect(counter(pair, admin, b'expired_keys'), expired + 1, 'expired_keys')
    if owners:
        pair.call(*admin, 'OWNERS', 'INFO', 'alpha')


def settled_reads(pair, admin, app, name):
    value = b'value-' + name.encode()
    expect(pair.batch([('GET', name)] * 10, connection=app), [value] * 10, 'GET ' + name)
    pair.call(*admin, 'OWNERS', 'INFO', 'alpha')
    pair.call('MEMORY', 'USAGE', name, connection=app)
    scan_all(pair, app)
    pair.call('DBSIZE', connection=app)


def partition_states(pair, admin, app):
    twenty = ['k%d' % n for n in range(20)]
    ten = ['k%d' % n for n in range(10)]
    for db, written, kept in ((1, twenty, ('k0', 'k1')), (2, ten, ('k8', 'k9')), (4, ten, ('k0', 'k1'))):
        expect(pair.call('SELECT', db, connection=app), 'OK', 'SELECT')
        expect(pair.batch([('SET', name, 'value-' + name) for name in written], connection=app), ['OK'] * len(written), 'SET')
        gone = [name for name in written if name not in kept]
        expect(pair.call('DEL', *gone, connection=app), len(gone), 'DEL')
        settled_reads(pair, admin, app, kept[0])
    for step in range(50):
        pairs = []
        for n in range(step * 100, step * 100 + 100):
            pairs.extend(('w%d' % n, 'v'))
        expect(pair.batch([('MSET', *pairs), ('GET', 'k0'), ('GET', 'k0')], connection=app), ['OK', b'value-k0', b'value-k0'],
               'GET while the partition grows')
        if step % 5 == 4:
            pair.call(*admin, 'OWNERS', 'INFO', 'alpha')
            scan_all(pair, app)
    pair.call('DBSIZE', connection=app)
    expect(pair.call('SELECT', 0, connection=app), 'OK', 'SELECT')


def identities(pair, mode, admin):
    expect(pair.call(*sl.at(mode, 'S//A/B'), 'SET', 'k', 's'), 'OK', 'SET k high')
    expect(pair.call(*sl.at(mode, 'U'), 'SET', 'k', 'u'), 'OK', 'SET k low')
    for name, clearance in (('lo', 'clearance:U'), ('hi', 'clearance:S//A/B')):
        expect(pair.call(*admin, 'ACL', 'SETUSER', name, 'on', 'nopass', '~*', '&*', '+@all', clearance), 'OK', 'ACL SETUSER ' + name)
    swap = pair.connect()
    commands = [('AUTH', 'lo', 'x'), ('GET', 'k'), ('LATENCY', 'LATEST'), ('AUTH', 'hi', 'x'), ('GET', 'k'), ('LATENCY', 'LATEST'),
                ('HELLO', 3, 'AUTH', 'lo', 'x'), ('GET', 'k'), ('RESET',), ('AUTH', 'hi', 'x'), ('GET', 'k')]
    values = pipeline(pair, swap, commands, hello_rows={6}, allow_errors=True)
    expect([values[n] for n in (1, 4, 7, 10)], [b'u', b's', b'u', b's'], 'GET across identity changes')
    expect(str(values[2]) if isinstance(values[2], ServerError) else values[2], TOP_ERROR, 'LATENCY LATEST below the top')


def queued(pair, owners, admin):
    queue = login(pair, admin, 'queue', ('clearance:*', 'trust:*'), 'alpha' if owners else None)
    expect(pair.batch([('MULTI',), ('GET', 'mine')], connection=queue), ['OK', 'QUEUED'], 'queued GET')
    expect(pair.call(*admin, 'ACL', 'SETUSER', 'queue', 'clearance:U'), 'OK', 'lowered clearance')
    closed(pair, queue, 'EXEC')


def label_alternation(pair, mode, app):
    commands = [('LABEL', 'AS', sl.MODES[mode]['low'], 'GET', 'low-only'), ('GET', 'mine')] * 8
    expect(pair.batch(commands, connection=app), [b'lower', LIVE] * 8, 'GET alternating a named and an implicit label')


def owner_rules(pair, admin, app):
    expect(pair.call('GET', 'mine', connection=app), LIVE, 'GET before the owner changes')
    expect(pair.call(*admin, 'ACL', 'SETUSER', 'app', 'owner:beta'), 'OK', 'ACL SETUSER app owner:beta')
    expect(pair.batch([('GET', 'mine'), ('SET', 'mine', 'beta-value'), ('GET', 'mine'), ('GET', 'mine')], connection=app),
           [None, 'OK', b'beta-value', b'beta-value'], 'GET after the owner changed in place')
    pair.call(*admin, 'OWNERS', 'INFO', 'beta')
    expect(pair.call(*admin, 'ACL', 'SETUSER', 'app', 'owner:alpha'), 'OK', 'ACL SETUSER app owner:alpha')
    commands = [('GET', 'mine'), ('LABEL', 'AS', 'OWNER', 'alpha', 'GET', 'mine'), ('GET', 'mine'), ('LABEL', 'AS', 'SHARED', 'GET', 'mine'),
                ('GET', 'mine'), ('LABEL', 'AS', 'OWNER', 'beta', 'GET', 'mine'), ('GET', 'mine')]
    values = pair.batch(commands, connection=app, allow_errors=True)
    expect([values[n] for n in (0, 1, 2, 4, 6)], [LIVE] * 5, 'GET around named owners')
    if not isinstance(values[3], ServerError) or not isinstance(values[5], ServerError):
        raise AssertionError(f'an owner outside the login was accepted: {values!r}')


def clearance_change(pair, mode, admin):
    owners = sl.MODES[mode]['owners']
    mover = login(pair, admin, 'mover', ('clearance:C',), 'alpha' if owners else None)
    expect(pair.call(*sl.at(mode, 'C', 'alpha'), 'SET', 'at-c', 'cee'), 'OK', 'SET at-c')
    reads = [('GET', 'at-c'), ('GET', 'low-only'), ('GET', 'mine')]
    expect(pair.batch(reads, connection=mover), [b'cee', b'lower', None], 'GET at C')
    expect(pair.call(*admin, 'ACL', 'SETUSER', 'mover', 'clearance:S//A/B'), 'OK', 'raised clearance')
    expect(pair.batch(reads, connection=mover), [b'cee', b'lower', LIVE], 'GET after the clearance rose')
    expect(pair.call(*admin, 'ACL', 'SETUSER', 'mover', 'clearance:U'), 'OK', 'lowered clearance')
    closed(pair, mover, 'GET', 'at-c')


def forget(pair, admin, app):
    pair.call(*admin, 'OWNERS', 'FORGET', 'alpha')
    expect(pair.batch([('GET', 'mine'), ('SET', 'mine', 'x'), ('GET', 'mine')], connection=app), [None, 'OK', b'x'],
           'GET after OWNERS FORGET')
    pair.call(*admin, 'OWNERS', 'INFO', 'alpha')


def cases(pair, mode):
    owners = sl.MODES[mode]['owners']
    labelled = sl.MODES[mode]['labelled']
    admin = sl.top(mode)
    low = sl.at(mode, sl.MODES[mode]['low'], 'alpha')
    scope = sl.at(mode, sl.MODES[mode]['top'], 'alpha')
    expect(pair.call('ACL', 'SETUSER', 'default', *(sl.OWNER_OPERATOR if owners else sl.OPERATOR)), 'OK', 'ACL SETUSER default')
    pair.call(*admin, 'DEBUG', 'SET-ACTIVE-EXPIRE', 0)
    expect(pair.call(*admin, 'CONFIG', 'SET', 'activerehashing', 'no'), 'OK', 'activerehashing')
    app = login(pair, admin, 'app', ('clearance:*', 'trust:*'), 'alpha' if owners else None)
    expect(pair.call('SET', 'mine', LIVE, connection=app), 'OK', 'SET mine')
    expect(pair.call(*low, 'SET', 'low-only', 'lower'), 'OK', 'SET low-only')
    watchers(pair, owners, admin, low, scope, app)
    keymiss(pair, admin, app)
    no_touch(pair, admin, scope, app)
    ttl_churn(pair, owners, admin, app)
    expect(pair.batch([('SELECT', 3), ('SET', 'z', 1), ('GET', 'z'), ('GET', 'mine'), ('SELECT', 0)], connection=app),
           ['OK', 'OK', b'1', None, 'OK'], 'another logical database')
    label_alternation(pair, mode, app)
    if owners:
        owner_rules(pair, admin, app)
    if labelled:
        clearance_change(pair, mode, admin)
    if owners:
        partition_states(pair, admin, app)
    if labelled:
        identities(pair, mode, admin)
        queued(pair, owners, admin)
    if owners:
        forget(pair, admin, app)
    compare_counters(pair, admin)


def scheme_growth(pair):
    admin = sl.top('labels')
    expect(pair.call('ACL', 'SETUSER', 'default', *sl.OPERATOR), 'OK', 'ACL SETUSER default')
    expect(pair.call(*admin, 'SET', 'k', 's'), 'OK', 'SET k')
    hi = login(pair, admin, 'hi', ('clearance:S//A/B',))
    full = login(pair, admin, 'full', ('clearance:*',))
    expect(pair.call('GET', 'k', connection=hi), b's', 'GET before the scheme grows')
    if isinstance(pair.call('LATENCY', 'LATEST', connection=hi, allow_errors=True), ServerError):
        raise AssertionError('a login at the top was refused before the scheme grew')
    expect(pair.call(*admin, 'CONFIG', 'SET', 'label-compartments', 'A,B,D'), 'OK', 'label-compartments')
    expect(pair.call('GET', 'k', connection=hi), b's', 'GET after the scheme grew')
    refused = pair.call('LATENCY', 'LATEST', connection=hi, allow_errors=True)
    expect(str(refused) if isinstance(refused, ServerError) else refused, TOP_ERROR, 'LATENCY LATEST below the new top')
    if isinstance(pair.call('LATENCY', 'LATEST', connection=full, allow_errors=True), ServerError):
        raise AssertionError('a clearance:* login lost the top when the scheme grew')


def visibility_churn(pair, mode):
    owners = sl.MODES[mode]['owners']
    admin = sl.top(mode)
    expect(pair.call('ACL', 'SETUSER', 'default', *(sl.OWNER_OPERATOR if owners else sl.OPERATOR)), 'OK', 'ACL SETUSER default')
    app = login(pair, admin, 'app', ('clearance:*', 'trust:*'), 'alpha' if owners else None)
    lo = login(pair, admin, 'lo', ('clearance:U',), 'alpha' if owners else None)
    expect(pair.call(*sl.at(mode, 'U', 'alpha'), 'SET', 'low-only', 'lower'), 'OK', 'SET low-only')
    expect(pair.call(*sl.at(mode, 'C', 'alpha'), 'SET', 'at-c', 'cee'), 'OK', 'SET at-c')
    expect(pair.call('SET', 'mine', LIVE, connection=app), 'OK', 'SET mine')
    reads = [('GET', 'mine'), ('GET', 'low-only'), ('GET', 'at-c'), ('GET', 'fresh'), ('GET', 'missing')]

    def check(fresh):
        expect(pair.batch(reads, connection=app), [LIVE, b'lower', b'cee', fresh, None], 'GET at the top')
        expect(pair.batch(reads, connection=lo), [None, b'lower', None, None, None], 'GET at U')

    check(None)
    expect(pair.call(*sl.at(mode, 'U//A', 'alpha'), 'SET', 'fresh', 'new'), 'OK', 'SET at a label not yet interned')
    check(b'new')
    compartments = ['A', 'B']
    if not owners:
        compartments += ['D', 'E', 'F']
        expect(pair.call(*admin, 'CONFIG', 'SET', 'label-compartments', ','.join(compartments)), 'OK', 'label-compartments')
    markings = []
    for level in ('U', 'C', 'S'):
        for mask in range(1 << len(compartments)):
            names = [name for bit, name in enumerate(compartments) if mask >> bit & 1]
            for trust in ('', ';VETTED'):
                markings.append(level + ('//' + '/'.join(names) if names else '') + trust)
    for n, marking in enumerate(markings):
        pair.call(*sl.at(mode, marking, 'alpha'), 'GET', 'low-only')
        if n % 80 == 15:
            check(b'new')
    check(b'new')
    for marking in markings[:8]:
        pair.call(*sl.at(mode, marking, 'alpha'), 'GET', 'low-only')
    check(b'new')


def options(mode):
    settings = ('--debug-hash-seed', '11', '--lfu-decay-time', '0')
    return settings + ((*sl.MODES[mode]['args'], '--label-stream-seed', '5') if mode else ())


if __name__ == '__main__':
    scenarios = [(mode or 'off', options(mode), partial(exercise, mode=mode)) for mode in ('', 'labels', 'owners', 'both')]
    scenarios += [(mode + ' cases', options(mode), partial(cases, mode=mode)) for mode in ('labels', 'owners', 'both')]
    scenarios.append(('labels scheme growth', options('labels'), scheme_growth))
    scenarios += [(mode + ' visibility churn', options(mode), partial(visibility_churn, mode=mode)) for mode in ('labels', 'both')]
    run(scenarios)
