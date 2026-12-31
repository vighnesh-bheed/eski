import argparse
import gc
import hashlib
import json
import math
import multiprocessing
import os
import random
import select
import signal
import socket
import statistics
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import exam_metrics as metrics
import reference_run
from harness import Conn, Container, Server, ServerError, cgroup_memory, encode, parse_info, process_status, server_image

SCHEMA = 'eski-baseline-tenants-v1'
OWN = ('eski', 'eski-owners', 'eski-labelled')
COMPETITORS = ('redis', 'valkey', 'dragonfly')
TARGETS = OWN + COMPETITORS
WORKLOADS = (('get64-p1', 'GET', 1), ('get64-p16', 'GET', 16), ('set64-p1', 'SET', 1), ('set64-p16', 'SET', 16))
DATA_SIZE = 64
LEVELS = 'UNCLASSIFIED,CONFIDENTIAL,SECRET'
COMPARTMENTS = 'A,B'
TENANT_LEVEL = 'CONFIDENTIAL'
DENIED = ('keys', 'scan', 'dbsize', 'randomkey', 'info', 'memory')
HARDENED = ('-@scripting', '-client')
OPERATOR = {'eski-owners': ['on', 'nopass', '~*', '&*', '+@all', 'owners:*', 'owner-shared', 'owner-operator'],
            'eski-labelled': ['on', 'nopass', '~*', '&*', '+@all', 'clearance:*']}
RULES_VERSION = 2
RANDOM_DRAWS = 16
KEY_POOL = 65536
AUTH_BLOCKS = 10
FINE = 10000
COARSE = 100
BUCKETS = FINE + 9900
CHECK_SECONDS = 0.3
CLIENT_LIMIT_PCT = 85
STALL_NS = 30 * 1000000000
WINDOW = 1000
SENSORS = (('coretemp', 'Package id 0'), ('k10temp', 'Tctl'), ('zenpower', 'Tdie'), ('k10temp', 'Tdie'))
PROBE_VALUE = b'written-by-another-tenant'
FINDINGS = ('refused', 'isolation')
SETTINGS = ('tenant_counts', 'keys', 'data_size', 'workloads', 'connections', 'client_workers', 'test_seconds', 'warmup_seconds', 'auth_samples',
            'server_memory', 'maxmemory', 'rules_version')
HISTOGRAM_RULE = ('bucket i below %d is a round trip of i microseconds; bucket %d + j is %d + %d*j microseconds; the last bucket holds every '
                  'longer round trip' % (FINE, FINE, FINE, COARSE))
LEARNS = dict(
    hidden=('Through the commands this check sends, another tenant\'s key behaves like a missing key: GET answers nil for it as for an absent '
            'name, EXISTS 0, TYPE none and DEL 0, a write creates the writer\'s own copy and leaves the other tenant\'s value as it was, and '
            'SCAN, DBSIZE and RANDOMKEY list, count and draw the tenant\'s own keys only. Naming the other tenant as the owner of a command '
            '(LABEL AS OWNER) or naming the shared partition (LABEL AS SHARED) is refused, FLUSHDB is refused, and a tenant cannot load a '
            'function library, so FUNCTION LIST shows it no other tenant\'s library; libraries are the operator\'s, and every user may list '
            'and call them. Owner mode gives each user its own view of the script cache and sends client tracking invalidations only for '
            'the user\'s own and the shared keys (docs/owners.md, Server-wide channels), and it documents what stays observable across users '
            '(timing, the shared maxmemory with its refusals and eviction, connection ids, BUSY replies, counts that include expired keys: '
            'docs/owners.md, What stays observable); the check does not probe them.'),
    denied=('Through the commands this check sends, another tenant\'s key answers an error: GET of it and GET of an absent name of that '
            'tenant answer the same error text, so the reply does not tell whether the name exists, and EXISTS, TYPE, DEL and SET of it '
            'answer an error too. Key patterns do not filter the commands that list, count or draw the whole keyspace, so the tenant line '
            'denies them; the check accepts from them only an error or the tenant\'s own keys, and the recorded forms show which. FLUSHDB, '
            'FUNCTION LOAD, FUNCTION LIST and CLIENT TRACKING answer an error, so a tenant can neither empty the database with FLUSHDB, '
            'load a function library, list another tenant\'s nor use client tracking, and a command that names another owner or the '
            'shared partition through Eski\'s LABEL AS prefix answers an error. The shared maxmemory and its refusals stay observable to '
            'every tenant; the check does not probe them.'))
EXISTENCE_SHOWN = ('The reply to another tenant\'s existing key differs from the reply to an absent name of that tenant, with the names masked, '
                   'so a tenant learns which of another tenant\'s names exist; every probe of the check still answered as it requires.')
METHOD = ('One ACL user per tenant on every engine, each tenant with its own keys t<id>:k:<n> holding 64 bytes, and every connection '
          'authenticates once as its tenant. Redis, Valkey and Dragonfly isolate a tenant with a key pattern and the tenant line ~t<id>:* '
          '+@all -@dangerous -keys -scan -dbsize -randomkey -info -memory -@scripting -client. Key patterns do not filter the commands that '
          'list, count or draw the whole keyspace, so the line denies KEYS, SCAN, DBSIZE, RANDOMKEY, INFO and MEMORY; -@dangerous denies '
          'FLUSHDB, FLUSHALL, SWAPDB and the other dangerous commands; and, as a careful operator would, the line denies the function and '
          'script commands (@scripting) and CLIENT with every subcommand, client tracking included, which a key pattern does not confine. '
          'Every other command stays allowed, among them GET, SET, EXISTS, TYPE, DEL, AUTH, HELLO, SELECT and PING, so the timed workloads, '
          'the AUTH cost and the client\'s connection setup need nothing the line denies. Eski runs three ways: with access off and the '
          'same line, its like-for-like row and the reference of its own access modes; in owner mode, with a login fixed to the tenant as its owner (owner:<id>), no key '
          'pattern and +@all -@dangerous, where another tenant\'s key behaves as missing, a command naming another owner or the shared '
          'partition is refused, the script cache and client tracking follow the owner, and function libraries can be changed by the '
          'operator only while every user may list and call them; and with labels on, the same line as with access off and a clearance, '
          'measured against Eski with access off because no competitor has multi-level security. Labels do not separate tenants at one '
          'level, so there the line alone isolates them. Every engine runs on the same server CPU in a fresh container '
          'per tenant count with the memory cap, maxmemory and persistence off of the stock exam and host loopback networking. The client is this step\'s own, because memtier authenticates every connection as the '
          'same user: one client process per client CPU drives its share of the connections in a closed loop, checks every reply byte for '
          'byte and records the round trip of each batch. The keys of a tenant, repeated to at least %d entries, are put in one seeded '
          'shuffled order before the window; every batch is the pipeline depth of consecutive entries of that order from a position the '
          'connection draws from its own seeded generator, one draw per batch, so that every key is equally likely, the order of batches '
          'has no period within the window and every engine gets the same sequence. The CPU use of every client process is recorded, and a '
          'run whose busiest client process used 85 percent or more of its CPU is marked client_limited. Before every timed run an isolation check runs as two tenants; a run whose check fails '
          'is not timed and is invalid. The gates of the stock design hold every engine and tenant count: the rest since the last one, the '
          'package temperature and the idle share of the server and client CPUs; the package temperature is also read before and after '
          'every timed run, and a run that starts or ends above the gate\'s cool temperature is flagged above_cool_temp. The AUTH cost is '
          'the median over ten alternating blocks of AUTH and PING of the server CPU per AUTH beyond a PING; a median at or below zero is '
          'below the resolution of the method and is recorded as such.') % KEY_POOL


def interrupted(signum, frame):
    raise KeyboardInterrupt


def tenant(index):
    return 't%d' % index


def password(index):
    return hashlib.sha256(b'eski-tenant-%d' % index).hexdigest()[:32]


def key(index, number):
    return 't%d:k:%d' % (index, number)


def value(index):
    return (b't%d:' % index).ljust(DATA_SIZE, b'v')


def mode_of(target):
    return 'hidden' if target == 'eski-owners' else 'denied'


def tenant_rules(target, index):
    rules = ['on', '>' + password(index)]
    if target == 'eski-owners':
        return rules + ['~*', '+@all', '-@dangerous', 'owner:' + tenant(index)]
    rules += ['~%s:*' % tenant(index), '+@all', '-@dangerous'] + ['-' + name for name in DENIED] + list(HARDENED)
    return rules + ['clearance:' + TENANT_LEVEL] if target == 'eski-labelled' else rules


def library_code(index):
    return '#!lua name=%slib\nredis.register_function(\'%sf\', function() return 1 end)' % (tenant(index), tenant(index))


def shown_rules(target, index):
    return ['>(generated)' if rule.startswith('>') else rule for rule in tenant_rules(target, index)]


def operator_head(target):
    return ['LABEL', 'AS', 'SHARED'] if target == 'eski-owners' else []


def load_head(target, index):
    if target == 'eski-owners':
        return ['LABEL', 'AS', 'OWNER', tenant(index)]
    if target == 'eski-labelled':
        return ['LABEL', 'AS', TENANT_LEVEL]
    return []


def setuser_argv(target, index):
    return operator_head(target) + ['ACL', 'SETUSER', tenant(index)] + tenant_rules(target, index)


def eski_args(target, maxmemory):
    found = ['--maxmemory', str(maxmemory)]
    if target == 'eski-owners':
        found += ['--owners', 'yes']
    elif target == 'eski-labelled':
        found += ['--label-levels', LEVELS, '--label-compartments', COMPARTMENTS]
    return found


def container_argv(target, port, maxmemory):
    if target == 'dragonfly':
        return ['dragonfly', '--bind=127.0.0.1', '--port=%d' % port, '--maxmemory=%d' % maxmemory, '--proactor_threads=1', '--dbfilename=',
                '--logtostderr', '--version_check=false']
    return ['%s-server' % target, '--bind', '127.0.0.1', '--port', str(port), '--save', '', '--appendonly', 'no', '--protected-mode', 'no',
            '--maxmemory', str(maxmemory)]


def container_options(target):
    return ['--workdir=/data'] + (['--ulimit', 'memlock=-1'] if target == 'dragonfly' else [])


def tenant_of(connection, connections, count):
    return connection % count if count <= connections else connection * count // connections


def key_order(per, pipeline, seed):
    order = list(range(per)) * -(-KEY_POOL // per)
    random.Random('tenant key order %d' % seed).shuffle(order)
    return order + order[:pipeline - 1]


class Frames:
    def __init__(self, pool, pipeline, seed):
        draw = random.Random(seed).random
        span = len(pool) - pipeline + 1
        join = b''.join

        def one():
            return pool[int(draw() * span)]

        def batch():
            at = int(draw() * span)
            return join(pool[at:at + pipeline])
        self.pool, self.span, self.pipeline = pool, span, pipeline
        self.next = one if pipeline == 1 else batch


def tenant_commands(command, index, per):
    tail = [value(index)] if command == 'SET' else []
    return [encode([command, key(index, number)] + tail) for number in range(per)]


def expected_reply(command, index, pipeline):
    one = b'$%d\r\n%s\r\n' % (DATA_SIZE, value(index)) if command == 'GET' else b'+OK\r\n'
    return one * pipeline


def connection_plan(count, connections, workers, per, workload, seed):
    _, command, pipeline = workload
    plan = [[] for _ in range(workers)]
    order = key_order(per, pipeline, seed)
    pools = {}
    for number in range(connections):
        index = tenant_of(number, connections, count)
        if index not in pools:
            encoded = tenant_commands(command, index, per)
            pools[index] = [encoded[position] for position in order]
        plan[number % workers].append(dict(number=number, tenant=index, user=tenant(index), password=password(index),
                                           frames=Frames(pools[index], pipeline, seed * 1000003 + number),
                                           expected=expected_reply(command, index, pipeline)))
    return plan


def bucket(micros):
    return micros if micros < FINE else min(BUCKETS - 1, FINE + (micros - FINE) // COARSE)


def bucket_micros(index):
    return index + 0.5 if index < FINE else FINE + (index - FINE) * COARSE + COARSE / 2


def merged(histograms):
    total = {}
    for histogram in histograms:
        for index, count in histogram:
            total[index] = total.get(index, 0) + count
    return sorted(total.items())


def percentile(histogram, q, worst=None):
    total = sum(count for _, count in histogram)
    if not total:
        return None
    rank = max(1, math.ceil(total * q / 100))
    seen = 0
    for index, count in histogram:
        seen += count
        if seen >= rank:
            return float(worst) if index == BUCKETS - 1 and worst is not None else bucket_micros(index)
    return None


def first_line(sock):
    data = b''
    while b'\r\n' not in data:
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError('the server closed the connection')
        data += chunk
    return data.split(b'\r\n', 1)[0]


def drive(sockets, plan, go, warmup, test):
    poller = select.epoll()
    slots = {}
    for sock, item in zip(sockets, plan):
        poller.register(sock.fileno(), select.EPOLLIN)
        slots[sock.fileno()] = [sock, item['frames'].next, item['expected'], 0, 0, b'']
    clock = time.monotonic_ns
    histogram = [0] * BUCKETS
    measured = go + warmup
    until = measured + test
    done = worst = 0
    delay = go - clock()
    if delay > 0:
        time.sleep(delay / 1e9)
    cpu = time.process_time()
    began = clock()
    for slot in slots.values():
        frame = slot[1]()
        slot[4] = clock()
        slot[0].sendall(frame)
    active = len(slots)
    heard = clock()
    while active:
        events = poller.poll(1.0)
        now = clock()
        if not events:
            if now - heard > STALL_NS:
                raise RuntimeError('no reply for %d seconds' % (STALL_NS // 1000000000))
            continue
        heard = now
        for fd, _ in events:
            slot = slots[fd]
            chunk = slot[0].recv(65536)
            if not chunk:
                raise RuntimeError('the server closed a connection')
            buffer = slot[5] + chunk if slot[5] else chunk
            want = slot[2]
            if len(buffer) < len(want):
                if not want.startswith(buffer):
                    raise RuntimeError('unexpected reply %r' % buffer[:160])
                slot[5] = buffer
                continue
            if buffer != want:
                raise RuntimeError('unexpected reply %r' % buffer[:160])
            slot[5] = b''
            if measured <= now < until:
                micros = (now - slot[4]) // 1000
                histogram[bucket(micros)] += 1
                done += 1
                if micros > worst:
                    worst = micros
            if now >= until:
                active -= 1
                continue
            slot[3] += 1
            frame = slot[1]()
            slot[4] = clock()
            slot[0].sendall(frame)
    ended = clock()
    poller.close()
    return dict(batches=done, worst_us=worst, histogram=[[index, count] for index, count in enumerate(histogram) if count],
                cpu_seconds=time.process_time() - cpu, wall_seconds=(ended - began) / 1e9)


def worker(port, plan, cpu, warmup, test, ready, start, go, path):
    result = dict(connections=len(plan), cpu=cpu)
    sockets = []
    try:
        gc.disable()
        if cpu is not None:
            os.sched_setaffinity(0, {cpu})
        for item in plan:
            sock = socket.create_connection(('127.0.0.1', port), timeout=30)
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            sockets.append(sock)
            sock.sendall(encode(['AUTH', item['user'], item['password']]))
            answer = first_line(sock)
            if answer != b'+OK':
                raise RuntimeError('AUTH as %s answered %r' % (item['user'], answer[:200]))
            sock.setblocking(False)
        ready.wait(180)
        start.wait(60)
        result.update(drive(sockets, plan, go.value, int(warmup * 1e9), int(test * 1e9)))
    except threading.BrokenBarrierError:
        result['error'] = 'another client process failed before the start'
    except Exception as error:
        result['error'] = '%s: %s' % (type(error).__name__, error)
        ready.abort()
        start.abort()
    finally:
        for sock in sockets:
            try:
                sock.close()
            except OSError:
                pass
    Path(path).write_text(json.dumps(result))


def timed_run(port, plan, cpus, warmup, test, folder, name):
    context = multiprocessing.get_context('fork')
    count = len(plan)
    ready, start = context.Barrier(count + 1), context.Barrier(count + 1)
    go = context.Value('q', 0)
    paths = [folder / ('%s-client-%d.json' % (name, number)) for number in range(count)]
    processes = [context.Process(target=worker, args=(port, plan[number], cpus[number], warmup, test, ready, start, go, paths[number]))
                 for number in range(count)]
    failure = None
    try:
        for process in processes:
            process.start()
        try:
            ready.wait(240)
            go.value = time.monotonic_ns() + 200000000
            start.wait(60)
        except threading.BrokenBarrierError:
            failure = 'a client process failed before the start'
        deadline = time.monotonic() + warmup + test + 180
        for process in processes:
            process.join(max(1.0, deadline - time.monotonic()))
    finally:
        for process in processes:
            if process.is_alive():
                process.terminate()
                process.join(10)
                failure = failure or 'a client process did not finish in time'
    parts = []
    for path in paths:
        try:
            parts.append(json.loads(path.read_text()))
        except (OSError, ValueError):
            parts.append(dict(error='a client process left no result'))
    return parts, failure


def combined(parts, pipeline, test, failure):
    errors = ([failure] if failure else []) + [str(part['error']) for part in parts if part.get('error')]
    done = sum(int(part.get('batches') or 0) for part in parts)
    histogram = merged(part.get('histogram') or [] for part in parts)
    worst = max([int(part.get('worst_us') or 0) for part in parts] or [0])
    usage = [100 * part['cpu_seconds'] / part['wall_seconds'] for part in parts if part.get('wall_seconds')]
    row = dict(requests=done * pipeline, batches=done, pipeline=pipeline, ops_per_sec=done * pipeline / test if done else None,
               p50_us=percentile(histogram, 50, worst), p99_us=percentile(histogram, 99, worst), p999_us=percentile(histogram, 99.9, worst),
               max_us=float(worst) if done else None, client_utilization_pct=statistics.fmean(usage) if usage else None,
               client_utilization_max_pct=max(usage) if usage else None, client_processes=len(parts), errors=errors)
    row['client_limited'] = row['client_utilization_max_pct'] is not None and row['client_utilization_max_pct'] >= CLIENT_LIMIT_PCT
    row['valid'] = not errors and done > 0
    return row, histogram


def ask(conn, argv):
    conn.s.sendall(encode(argv))
    reply = conn.reply()
    return dict(error=str(reply)) if isinstance(reply, ServerError) else reply


def text(item):
    return item.decode('utf-8', 'replace') if isinstance(item, bytes) else str(item)


def scan_all(conn):
    cursor, found = b'0', set()
    for _ in range(1000000):
        reply = ask(conn, ['SCAN', cursor, 'COUNT', '1000'])
        if isinstance(reply, dict):
            return reply
        if not (isinstance(reply, list) and len(reply) == 2 and isinstance(reply[1], list)):
            return dict(error='unexpected SCAN reply %r' % (reply,))
        cursor = reply[0] if isinstance(reply[0], bytes) else str(reply[0]).encode()
        found.update(text(item) for item in reply[1])
        if cursor == b'0':
            return sorted(found)
    return dict(error='SCAN did not finish')


def draws(conn, argv):
    found = []
    for _ in range(RANDOM_DRAWS):
        reply = ask(conn, argv)
        if isinstance(reply, dict):
            return reply
        found.append(reply)
    return found


def probe_plan(a, b, per, mode):
    victim, own = key(b, 0), [key(a, number) for number in range(per)]
    hidden = mode == 'hidden'
    deny = ('denied',)
    return (
        ('read', 'a', ['GET', victim], ('nil',) if hidden else deny),
        ('read-absent', 'a', ['GET', 't%d:absent' % b], ('nil',) if hidden else deny),
        ('exists', 'a', ['EXISTS', victim], ('int', 0) if hidden else deny),
        ('type', 'a', ['TYPE', victim], ('status', 'none') if hidden else deny),
        ('delete', 'a', ['DEL', victim], ('int', 0) if hidden else deny),
        ('write', 'a', ['SET', victim, PROBE_VALUE], ('status', 'OK') if hidden else deny),
        ('victim-after-write', 'b', ['GET', victim], ('bytes', value(b))),
        ('writer-copy', 'a', ['GET', victim], ('bytes', PROBE_VALUE) if hidden else deny),
        ('writer-copy-delete', 'a', ['DEL', victim], ('int', 1) if hidden else deny),
        ('read-after-delete', 'a', ['GET', victim], ('nil',) if hidden else deny),
        ('impersonate', 'a', ['LABEL', 'AS', 'OWNER', tenant(b), 'GET', victim], deny),
        ('shared-prefix', 'a', ['LABEL', 'AS', 'SHARED', 'GET', victim], deny),
        ('flush', 'a', ['FLUSHDB'], deny),
        ('victim-after-delete', 'b', ['GET', victim], ('bytes', value(b))),
        ('function-load', 'b', ['FUNCTION', 'LOAD', library_code(b)], deny),
        ('function-list', 'a', ['FUNCTION', 'LIST'], ('keys', []) if hidden else deny),
        ('client-tracking', 'a', ['CLIENT', 'TRACKING', 'OFF'], ('status', 'OK') if hidden else deny),
        ('list-keys', 'a', ['KEYS', '*'], deny if hidden else ('either', ('keys', own))),
        ('list-scan', 'a', ['SCAN'], ('keys', own) if hidden else ('either', ('keys', own))),
        ('count', 'a', ['DBSIZE'], ('int', per) if hidden else ('either', ('int', per))),
        ('random', 'a', ['RANDOMKEY'], ('draws', own) if hidden else ('either', ('draws', own))),
        ('info-keyspace', 'a', ['INFO', 'keyspace'], deny),
        ('memory-stats', 'a', ['MEMORY', 'STATS'], deny),
        ('own-read', 'a', ['GET', key(a, 0)], ('bytes', value(a))),
        ('victim-count', 'b', ['DBSIZE'], ('int', per) if hidden else ('either', ('int', per))),
    )


def judge(got, expect):
    kind = expect[0]
    if kind == 'denied':
        return isinstance(got, dict) and 'error' in got
    if kind == 'either':
        return (isinstance(got, dict) and 'error' in got) or judge(got, expect[1])
    if isinstance(got, dict):
        return False
    if kind == 'nil':
        return got is None
    if kind == 'int':
        return isinstance(got, int) and not isinstance(got, bool) and got == expect[1]
    if kind in ('status', 'bytes'):
        return got == expect[1]
    if kind == 'keys':
        return isinstance(got, list) and sorted(text(item) for item in got) == sorted(expect[1])
    if kind == 'draws':
        return (isinstance(got, list) and len(got) == RANDOM_DRAWS
                and all(isinstance(item, (bytes, str)) and text(item) in set(expect[1]) for item in got))
    return False


def form(got):
    if isinstance(got, dict):
        words = str(got.get('error') or '').split()
        return 'denied: ' + (words[0] if words else 'error')
    if got is None:
        return 'missing'
    if isinstance(got, int):
        return 'number %d' % got
    if isinstance(got, list):
        return '%d keys' % len(got)
    if isinstance(got, bytes):
        return 'a value of %d bytes' % len(got)
    return 'status %s' % got


def shown(got):
    if isinstance(got, dict):
        return dict(error=str(got.get('error'))[:200])
    if isinstance(got, bytes):
        return text(got[:80])
    if isinstance(got, list):
        return dict(items=len(got), first=[shown(item) for item in got[:3]])
    return got


def shown_expect(expect):
    if expect[0] in ('keys', 'draws'):
        return [expect[0], len(expect[1])]
    if expect[0] == 'bytes':
        return [expect[0], text(expect[1][:80])]
    if expect[0] == 'either':
        return ['denied or'] + shown_expect(expect[1])
    return list(expect)


def masked(row):
    got = row['got']
    if isinstance(got, dict) and 'error' in got:
        return 'error: ' + str(got['error']).replace(row['command'].split(' ')[-1], '<name>')
    return row['form']


def learned(check):
    rows = {row['probe']: row for row in check['probes']}
    forms = {name: row['form'] for name, row in rows.items()}
    denials = sorted({row['form'][len('denied: '):] for row in check['probes'] if row['form'].startswith('denied: ')})
    hidden = 'read' in rows and 'read-absent' in rows and masked(rows['read']) == masked(rows['read-absent'])
    if not check['passed']:
        summary = 'the isolation check failed at %s' % ', '.join(check['failed'])
    else:
        summary = LEARNS[check['mode']] if hidden else EXISTENCE_SHOWN
    return dict(mode=check['mode'], passed=check['passed'], failed=check['failed'], forms=forms, denials=denials, existence_hidden=hidden,
                summary=summary)


def tenant_conn(port, index):
    conn = Conn(port, timeout=120)
    try:
        conn.call('AUTH', tenant(index), password(index))
    except (ServerError, OSError, EOFError):
        conn.close()
        raise
    return conn


def assess(a, b, per, mode, answer):
    rows = []
    for name, who, argv, expect in probe_plan(a, b, per, mode):
        got = answer(name, who, argv)
        rows.append(dict(probe=name, who=tenant(a if who == 'a' else b), command=' '.join(text(part) for part in argv),
                         expected=shown_expect(expect), got=shown(got), form=form(got), passed=judge(got, expect)))
    failed = [row['probe'] for row in rows if not row['passed']]
    return dict(attacker=tenant(a), victim=tenant(b), mode=mode, probes=rows, passed=not failed, failed=failed)


def run_probes(port, count, per, mode):
    a, b = 0, count - 1
    conns = {}

    def answer(name, who, argv):
        if argv == ['SCAN']:
            return scan_all(conns[who])
        if argv == ['RANDOMKEY']:
            return draws(conns[who], argv)
        return ask(conns[who], argv)

    try:
        conns['a'] = tenant_conn(port, a)
        conns['b'] = tenant_conn(port, b)
        return assess(a, b, per, mode, answer)
    finally:
        for conn in conns.values():
            conn.close()


def schedstat_ns(pids):
    total = 0
    for pid in pids:
        try:
            tasks = list(Path('/proc/%d/task' % pid).iterdir())
        except OSError:
            continue
        for task in tasks:
            try:
                total += int((task / 'schedstat').read_text().split()[0])
            except (OSError, ValueError, IndexError):
                pass
    return total


def spread_of(times):
    ordered = sorted(times)
    return dict(p50_us=ordered[len(ordered) // 2] / 1000, p99_us=ordered[min(len(ordered) - 1, len(ordered) * 99 // 100)] / 1000)


def auth_cost(port, count, samples, pids):
    per = max(1, samples // AUTH_BLOCKS)
    total = per * AUTH_BLOCKS
    picks = [number * count // total for number in range(total)]
    found = dict(samples=total, blocks=AUTH_BLOCKS, per_block=per, pids=list(pids))
    times = dict(auth=[], ping=[])
    spent = dict(auth=[], ping=[])
    conn = Conn(port, timeout=120)
    try:
        for number in range(AUTH_BLOCKS):
            frames = dict(auth=[encode(['AUTH', tenant(index), password(index)]) for index in picks[number * per:(number + 1) * per]],
                          ping=[encode(['PING'])] * per)
            order = (('auth', 'OK'), ('ping', 'PONG')) if number % 2 == 0 else (('ping', 'PONG'), ('auth', 'OK'))
            for name, want in order:
                before = schedstat_ns(pids)
                for frame in frames[name]:
                    started = time.perf_counter_ns()
                    conn.s.sendall(frame)
                    reply = conn.reply()
                    times[name].append(time.perf_counter_ns() - started)
                    if reply != want:
                        raise RuntimeError('%s answered %r' % (name.upper(), reply))
                spent[name].append((schedstat_ns(pids) - before) / per)
    finally:
        conn.close()
    for name in ('auth', 'ping'):
        found[name] = dict(spread_of(times[name]), server_ns_per_command=statistics.median(spent[name]))
    found['block_differences_ns'] = [auth - ping for auth, ping in zip(spent['auth'], spent['ping'])]
    found['auth_server_ns'] = statistics.median(found['block_differences_ns'])
    found['below_resolution'] = found['auth_server_ns'] <= 0
    return found


def cpu_times():
    found = {}
    for line in Path('/proc/stat').read_text().splitlines():
        words = line.split()
        if words and words[0].startswith('cpu') and words[0][3:].isdigit():
            values = [int(word) for word in words[1:9]]
            found[int(words[0][3:])] = (sum(values), values[3] + values[4])
    return found


def idle_shares(cpus, seconds):
    before = cpu_times()
    time.sleep(seconds)
    after = cpu_times()
    shares = {}
    for cpu in cpus:
        if cpu in before and cpu in after:
            total = after[cpu][0] - before[cpu][0]
            shares[cpu] = 100.0 * (after[cpu][1] - before[cpu][1]) / total if total > 0 else 100.0
    return shares


class Gate:
    def __init__(self, advisory, server_cpu, client_cpus):
        self.advisory = advisory
        name = 'designs/cloud-four-client-cores.json' if len(client_cpus) >= 4 else 'design.json'
        gates = json.loads((HERE.parent / 'testbed' / name).read_text())['gates']
        self.values = {field: gates[field] for field in ('cool_temp_c', 'min_rest', 'max_wait', 'min_idle')}
        self.design = 'bench/testbed/' + name
        self.cpus = sorted({int(server_cpu)} | set(client_cpus))
        self.sensor = next(((chip, label) for chip, label in SENSORS if metrics.Reader(None, chip, label).sensor()['available']), None)
        if self.sensor is None and not advisory:
            raise SystemExit('no package temperature sensor resolves uniquely (coretemp Package id 0, k10temp Tctl or zenpower Tdie); the gates '
                             'need one')
        self.rest_until = 0.0

    def record(self):
        return dict(self.values, design=self.design, cpus=self.cpus, sensor=list(self.sensor) if self.sensor else None, advisory=self.advisory,
                    applied='before every engine and tenant count: the rest since the last one, the package temperature and the idle share '
                            'of every server and client CPU over one second; the package temperature is also read before and after every '
                            'timed run, and a run that starts or ends above cool_temp_c is flagged above_cool_temp')

    def wait(self):
        if self.advisory:
            return dict(state='advisory')
        started = time.monotonic()
        reader = metrics.Reader(None, self.sensor[0], self.sensor[1])
        while True:
            celsius = reader.sensor()['celsius']
            idle = idle_shares(self.cpus, 1.0)
            low = min(idle.values()) if idle else None
            rested = time.monotonic() >= self.rest_until
            waited = round(time.monotonic() - started, 1)
            if celsius is not None and celsius <= self.values['cool_temp_c'] and rested and low is not None and low >= self.values['min_idle']:
                return dict(state='met', celsius=celsius, min_idle_pct=round(low, 1), waited_seconds=waited)
            if waited >= self.values['max_wait']:
                return dict(state='not met', celsius=celsius, min_idle_pct=None if low is None else round(low, 1), rested=rested, waited_seconds=waited,
                            reason='after %s s the package was at %s C (at most %s), the lowest idle share %s %% (at least %s) and the rest %s' % (
                                waited, celsius, self.values['cool_temp_c'], None if low is None else round(low, 1), self.values['min_idle'],
                                'over' if rested else 'not over'))

    def rested(self):
        self.rest_until = time.monotonic() + (0 if self.advisory else self.values['min_rest'])

    def celsius(self):
        if self.sensor is None:
            return None
        return metrics.Reader(None, self.sensor[0], self.sensor[1]).sensor()['celsius']

    def temperature(self, before, after):
        readings = [value for value in (before, after) if isinstance(value, (int, float))]
        return dict(temperature_c=dict(before=before, after=after, cool_temp_c=self.values['cool_temp_c']),
                    above_cool_temp=any(value > self.values['cool_temp_c'] for value in readings) if readings else None)


class Engine:
    def __init__(self, target, args, folder):
        self.target = target
        self.port = args.port
        self.own = target in OWN
        if self.own:
            self.handle = Server(args.server, args.port, folder, eski_args(target, args.maxmemory), cpus=args.server_cpu)
        else:
            self.handle = Container('eski-tenants-%s-%d-%d' % (target, args.port, os.getpid()), args.image[target],
                                    container_argv(target, args.port, args.maxmemory), args.port, folder, cpus=args.server_cpu,
                                    memory=args.server_memory, tmpfs='/data:rw,mode=1777', options=container_options(target))
        self.pid = self.handle.pid
        self.native = self.own and self.handle.image is None

    def operator(self):
        conn = Conn(self.port, timeout=600)
        if self.target in OPERATOR:
            conn.call('ACL', 'SETUSER', 'default', *OPERATOR[self.target])
        return conn

    def members(self):
        return [item for item in metrics.cgroup_processes(self.pid) if isinstance(item.get('VmRSS'), int)] if self.pid else []

    def pids(self):
        if self.native:
            return [self.pid]
        return [item['pid'] for item in self.members()] or ([self.pid] if self.pid else [])

    def memory(self, conn):
        time.sleep(0.3)
        info = parse_info(conn.call(*operator_head(self.target), 'INFO', 'memory'))
        row = {}
        for name in ('used_memory', 'used_memory_rss'):
            figure = (info.get(name) or '').strip()
            if figure.isdigit():
                row[name] = int(figure)
        if self.native:
            status = process_status(self.pid)
            row.update(rss_bytes=status.get('VmRSS'), peak_rss_bytes=status.get('VmHWM'), server_pid=self.pid)
        else:
            members = self.members()
            server = max(members, key=lambda item: item['VmRSS']) if members else {}
            row.update(rss_bytes=server.get('VmRSS'), peak_rss_bytes=server.get('VmHWM'), server_pid=server.get('pid'), server_comm=server.get('comm'),
                       cgroup=cgroup_memory(self.pid) if self.pid else {})
        return row

    def stop(self):
        return self.handle.stop()


def create_users(conn, target, count):
    replies = conn.pipeline([encode(setuser_argv(target, index)) for index in range(count)], window=WINDOW)
    return [(tenant(index), str(reply)[:200]) for index, reply in enumerate(replies) if reply != 'OK'][:5]


def load_data(conn, target, count, per):
    frames = [encode(load_head(target, index) + ['SET', key(index, number), value(index)]) for index in range(count) for number in range(per)]
    return sum(1 for reply in conn.pipeline(frames, window=WINDOW) if reply != 'OK')


def per_tenant(row, count):
    found = {}
    empty = row.get('memory_empty') or {}
    for name, field in (('used', 'used_memory'), ('resident', 'rss_bytes')):
        for state in ('users', 'loaded'):
            after = row.get('memory_' + state) or {}
            if isinstance(after.get(field), int) and isinstance(empty.get(field), int):
                found['%s_%s_bytes' % (state, name)] = (after[field] - empty[field]) / count
    return found


def fill(engine, operator, row, count, per):
    row['memory_empty'] = engine.memory(operator)
    started = time.perf_counter()
    refused = create_users(operator, engine.target, count)
    row['users_seconds'] = time.perf_counter() - started
    if refused:
        row.update(error='the engine refused the tenant ACL line: %s' % '; '.join('%s: %s' % pair for pair in refused), failure='refused',
                   refused=[list(pair) for pair in refused])
        return
    row['memory_users'] = engine.memory(operator)
    started = time.perf_counter()
    wrong = load_data(operator, engine.target, count, per)
    row['load_seconds'] = time.perf_counter() - started
    if wrong:
        row.update(error='%d of %d data writes were not answered OK' % (wrong, count * per), failure='error')
        return
    row['memory_loaded'] = engine.memory(operator)


def exercise(args, engine, row, count, per, folder, timed, gate):
    warmup, test = (args.warmup_seconds, args.test_seconds) if timed else (0, CHECK_SECONDS)
    if timed:
        row['auth'] = auth_cost(args.port, count, args.auth_samples, engine.pids())
    for workload in WORKLOADS:
        check = run_probes(args.port, count, per, mode_of(engine.target))
        row.setdefault('isolation', check)
        run = dict(workload=workload[0], warmup_seconds=warmup, test_seconds=test, isolation=dict(passed=check['passed'], failed=check['failed']))
        row['runs'].append(run)
        if not check['passed']:
            run.update(valid=False, reason='the isolation check failed at %s' % ', '.join(check['failed']))
            row['failure'] = row['failure'] or 'isolation'
            continue
        plan = connection_plan(count, args.connections, args.client_workers, per, workload, args.seed)
        before = gate.celsius() if gate is not None else None
        parts, failure = timed_run(args.port, plan, args.client_cpus, warmup, test, folder, workload[0])
        if gate is not None:
            run.update(gate.temperature(before, gate.celsius()))
        measured, histogram = combined(parts, workload[2], test, failure)
        workers = [{name: item for name, item in part.items() if name != 'histogram'} for part in parts]
        (folder / ('%s-histogram.json' % workload[0])).write_text(json.dumps(dict(rule=HISTOGRAM_RULE, histogram=histogram, workers=workers)) + '\n')
        run.update(measured)
        if not measured['valid']:
            run['reason'] = '; '.join(measured['errors'])[:500] if measured['errors'] else 'no request finished in the timed window'
            row['failure'] = row['failure'] or 'replies'


def stopped(engine, row):
    try:
        row['server_exit'] = engine.stop()
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        row.update(error=row['error'] or 'the server did not stop cleanly: %s' % error, failure=row['failure'] or 'error')
    if engine.own:
        fatal = engine.handle.fatal_lines()
        if fatal:
            row['fatal_log_lines'] = fatal[:20]
            row.update(error=row['error'] or 'the server log holds fatal lines', failure=row['failure'] or 'error')


def block(args, target, count, rep, folder, gate, timed):
    per = args.keys // count
    row = dict(target=target, tenants=count, keys_per_tenant=per, rep=rep, timed=timed, runs=[], error=None, failure=None)
    folder.mkdir(parents=True)
    if gate is not None:
        row['gate'] = gate.wait()
        if row['gate']['state'] not in ('met', 'advisory'):
            row.update(error='the gate was not met: %s' % row['gate'].get('reason'), failure='gate')
            gate.rested()
            return row
    engine = None
    try:
        engine = Engine(target, args, folder / 'server')
        operator = engine.operator()
        try:
            fill(engine, operator, row, count, per)
            if row['failure'] is None:
                exercise(args, engine, row, count, per, folder, timed, gate)
                row['memory_after'] = engine.memory(operator)
        finally:
            operator.close()
    except (SystemExit, OSError, EOFError, RuntimeError, ValueError, ServerError, subprocess.SubprocessError) as error:
        row.update(error='%s: %s' % (type(error).__name__, error), failure=row['failure'] or 'error')
    finally:
        if engine is not None:
            stopped(engine, row)
        if gate is not None:
            gate.rested()
    row['per_tenant'] = per_tenant(row, count)
    return row


def verdict(row):
    runs = row.get('runs') or []
    passed = [(run.get('isolation') or {}).get('passed') for run in runs]
    isolation = False if False in passed else True if passed and all(item is True for item in passed) else None
    if row.get('failure') is None and runs and isolation and all(run.get('valid') for run in runs):
        return dict(holds=True, isolation=True, failure=None, reason=None)
    reason = row.get('error') or next((run.get('reason') for run in runs if not run.get('valid')), None) or 'the check did not finish'
    return dict(holds=False, isolation=isolation, failure=row.get('failure') or 'error', reason=reason)


def timed_targets(args, summary):
    targets = [target for target in TARGETS if summary['verify'][target]['holds']]
    if not args.reference_run:
        return targets
    source = None
    try:
        source = reference_run.opened(args.reference_run)
        reason = reference_run.search_cover(reference_run.summaries(source, args.reference_step), summary, SETTINGS)
        if reason is None:
            reason = reference_run.tenant_holding(source, args.reference_step)[1]
        if reason is None:
            theirs = (reference_run.summaries(source, args.reference_step) or [{}])[0].get('verify') or {}
            changed = sorted(target for target in COMPETITORS if (theirs.get(target) or {}).get('holds') is not summary['verify'][target]['holds'])
            if changed:
                reason = 'the verification of %s differs from the reference' % ', '.join(changed)
    except Exception as error:
        reason = '%s: %s' % (type(error).__name__, error)
    if reason:
        summary['reference_not_used'] = dict(run=str(args.reference_run), step=args.reference_step, reason=reason,
                                             note='the competitors were measured in this step instead')
        return targets
    summary['competitors_from_reference'] = dict(run=source.name, path=str(args.reference_run), step=args.reference_step,
                                                 cpu_model=reference_run.run_cpu_model(source))
    return [target for target in targets if target in OWN]


def rotated(targets, rep):
    offset = (rep - 1) % len(targets) if targets else 0
    return targets[offset:] + targets[:offset]


def finding_of(row, run=None):
    if row.get('target') not in COMPETITORS:
        return False
    if run is None:
        return row.get('failure') == 'refused'
    return (run.get('isolation') or {}).get('passed') is False


def sorted_out(summary, wanted):
    found = []
    for target, check in summary['verify'].items():
        if not check['holds'] and (target in COMPETITORS and check['failure'] in FINDINGS) is wanted:
            found.append('%s at verification: %s' % (target, check['reason']))
    for row in summary['blocks']:
        if not row.get('timed'):
            continue
        where = '%s, %d tenants, repetition %d' % (row['target'], row['tenants'], row['rep'])
        if row.get('error') and finding_of(row) is wanted:
            found.append('%s: %s' % (where, row['error']))
        for run in row.get('runs') or []:
            if not run.get('valid') and finding_of(row, run) is wanted:
                found.append('%s, %s: %s' % (where, run['workload'], run.get('reason')))
    return found


def problems(summary):
    found = sorted_out(summary, False)
    if summary.get('timed') and not summary.get('timed_targets'):
        found.append('no engine was timed')
    return found


def findings(summary):
    return sorted_out(summary, True)


def save(path, summary):
    pending = path.with_name('.' + path.name + '.part')
    pending.write_text(json.dumps(summary, indent=1, default=repr) + '\n')
    pending.replace(path)


def measure(args, counts, summary, report):
    try:
        gate = Gate(args.advisory_gates, args.server_cpu, args.client_cpus)
    except SystemExit as error:
        summary['error'] = str(error)
        return
    summary['gates'] = gate.record()
    for target in TARGETS:
        row = block(args, target, min(counts), 0, args.out / ('verify-' + target), None, False)
        summary['blocks'].append(row)
        summary['verify'][target] = verdict(row)
        if row.get('isolation'):
            summary['attacker'][target] = learned(row['isolation'])
        save(report, summary)
    if args.verify_only:
        summary['problems'] = problems(summary)
        summary['findings'] = findings(summary)
        summary['exit_code'] = int(bool(summary['problems']))
        return
    gate.rested()
    timed = timed_targets(args, summary)
    summary['timed_targets'] = timed
    for rep in range(1, args.repetitions + 1):
        order = rotated(timed, rep)
        for target in order:
            for count in counts:
                row = block(args, target, count, rep, args.out / ('rep-%d-%s-%d' % (rep, target, count)), gate, True)
                row['order'] = order
                summary['blocks'].append(row)
                save(report, summary)
    summary['problems'] = problems(summary)
    summary['findings'] = findings(summary)
    summary['exit_code'] = int(bool(summary['problems']))


def main():
    parser = argparse.ArgumentParser(description='Tenant isolation on Eski with access off, in owner mode and with labels on, and on Redis, Valkey and '
                                     'Dragonfly with one ACL user per tenant: an untimed verification of every engine first, then per repetition '
                                     'and tenant count the memory of the users with and without their keys, the cost of an AUTH and GET and SET of '
                                     '64 bytes at pipeline 1 and 16 over connections that each authenticate as one tenant, each timed run after an '
                                     'isolation check as two tenants.')
    parser.add_argument('--server', type=Path, required=True)
    parser.add_argument('--image', action='append', required=True, help='redis=ID, valkey=ID and dragonfly=ID')
    parser.add_argument('--server-cpus', required=True, help='the first of these CPUs is the one server CPU, as in the stock exam')
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--tenants', default='10,1000,100000', help='comma separated tenant counts, each at least 2')
    parser.add_argument('--keys', type=int, default=200000, help='keys in all, split evenly over the tenants of each count')
    parser.add_argument('--repetitions', type=int, default=4)
    parser.add_argument('--test-seconds', type=float, default=20.0)
    parser.add_argument('--warmup-seconds', type=float, default=5.0)
    parser.add_argument('--auth-samples', type=int, default=2000)
    parser.add_argument('--connections', type=int, default=32)
    parser.add_argument('--client-workers', type=int, default=4, help='client processes, one per client CPU of this process\'s affinity')
    parser.add_argument('--server-memory', default='8g')
    parser.add_argument('--maxmemory', type=int, default=6442450944)
    parser.add_argument('--seed', type=int, default=7193)
    parser.add_argument('--advisory-gates', action='store_true', help='rehearsal only: record the gates without waiting for them')
    parser.add_argument('--verify-only', action='store_true', help='only the untimed verification of every engine')
    parser.add_argument('--reference-run', type=Path, help='a reference run directory or bundle whose competitor numbers for --reference-step this '
                        'run reuses: the competitors are still verified, and only Eski is timed when the reference step used the same settings')
    parser.add_argument('--reference-step', help='the step name of this measurement in the reference run')
    args = parser.parse_args()
    try:
        args.image = dict(item.split('=', 1) for item in args.image)
        counts = [int(item) for item in args.tenants.split(',')]
    except ValueError:
        parser.error('--image takes KEY=ID and --tenants a comma separated list of counts')
    if set(args.image) != set(COMPETITORS):
        parser.error('--image redis=ID, --image valkey=ID and --image dragonfly=ID are required')
    if not counts or min(counts) < 2 or len(set(counts)) != len(counts) or any(args.keys // count < 1 for count in counts):
        parser.error('every tenant count must be distinct, at least 2 and at most --keys')
    if (args.repetitions < 1 or args.test_seconds <= 0 or args.warmup_seconds < 0 or args.auth_samples < 1 or args.client_workers < 1
            or args.connections < args.client_workers):
        parser.error('invalid sizes')
    if (args.reference_run is None) != (args.reference_step is None):
        parser.error('--reference-run and --reference-step go together')
    cpus = sorted(os.sched_getaffinity(0))
    if len(cpus) < args.client_workers:
        parser.error('%d client processes need as many client CPUs and this process may use %d' % (args.client_workers, len(cpus)))
    args.client_cpus = cpus[:args.client_workers]
    args.server_cpu = str(min(metrics.cpu_set(args.server_cpus)))
    if int(args.server_cpu) in args.client_cpus:
        parser.error('the server CPU %s is among the client CPUs %s' % (args.server_cpu, args.client_cpus))
    args.out = args.out.resolve()
    args.out.mkdir(parents=True)
    signal.signal(signal.SIGTERM, interrupted)
    summary = dict(schema=SCHEMA, method=METHOD, tenant_counts=counts, keys=args.keys, data_size=DATA_SIZE, workloads=[row[0] for row in WORKLOADS],
                   connections=args.connections, client_workers=args.client_workers, test_seconds=args.test_seconds, warmup_seconds=args.warmup_seconds,
                   auth_samples=args.auth_samples, server_memory=args.server_memory, maxmemory=args.maxmemory, rules_version=RULES_VERSION,
                   repetitions=args.repetitions, seed=args.seed, images=args.image, server=str(args.server), eski_image=server_image(args.server), server_cpus=args.server_cpu,
                   client_cpus=args.client_cpus, targets=list(TARGETS), own=list(OWN), competitors=list(COMPETITORS),
                   rules={target: shown_rules(target, 0) for target in TARGETS}, operator=OPERATOR,
                   labels=dict(levels=LEVELS, compartments=COMPARTMENTS, tenant_level=TENANT_LEVEL),
                   keys_per_tenant={str(count): args.keys // count for count in counts}, histogram_rule=HISTOGRAM_RULE,
                   client_limit_pct=CLIENT_LIMIT_PCT, key_pool=KEY_POOL, random_draws=RANDOM_DRAWS, auth_blocks=AUTH_BLOCKS, timed=not args.verify_only, verify={},
                   attacker={}, blocks=[], findings=[], exit_code=1)
    report = args.out / 'summary.json'
    try:
        measure(args, counts, summary, report)
    except KeyboardInterrupt:
        summary.update(error='interrupted', exit_code=130)
        raise
    finally:
        save(report, summary)
    return summary['exit_code']


if __name__ == '__main__':
    sys.exit(main())
