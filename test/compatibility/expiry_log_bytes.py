import argparse
import difflib
import os
from pathlib import Path
import signal
import sys
import tempfile
import time

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/compatibility'))
sys.path.insert(0, str(ROOT / 'test/threading'))
import labelled_files as lf
import scoped_log as sl
import sealed_files
from support import ServerError, encode, info

EXPECTED = ROOT / 'test/compatibility/fixtures/expiry-log-records.txt'
ARGS = ('--save', '', '--debug-hash-seed', '3', '--appendonly', 'yes', '--appendfsync', 'always',
        '--auto-aof-rewrite-percentage', '0')
DATABASES = 6
THREAD_COUNTS = (0, 2)


def clock(c):
    seconds, micros = c.call('TIME')
    return int(seconds) * 1000 + int(micros) // 1000


def pass_ms(c, ms):
    end = clock(c) + ms + 1
    while clock(c) <= end:
        pass


def workload(c):
    out = []

    def call(*a):
        try:
            out.append(c.call(*a))
        except ServerError as e:
            out.append(('error', str(e)))

    def expired(*keys):
        for k in keys:
            call('SET', k, 'old', 'PX', 1)
        pass_ms(c, 2)

    call('DEBUG', 'SET-ACTIVE-EXPIRE', 0)
    call('SET', 'live', 'v', 'EX', 1000)
    call('RPUSH', 'lst', 'a', 'b')
    call('SET', 'wa', '1')
    call('SET', 'wb', '2')
    expired('g1')
    call('GET', 'g1')
    call('SET', 'g1', 'n', 'NX')
    expired('d1')
    call('DEL', 'd1')
    call('SET', 'd1', 'n', 'NX')
    expired('m1')
    call('MGET', 'live', 'm1')
    expired('e1')
    call('EXISTS', 'e1')
    call('TYPE', 'e1')
    call('TTL', 'e1')
    expired('mv')
    call('MOVE', 'mv', 1)
    expired('cd')
    call('COPY', 'live', 'cd')
    expired('rd')
    call('RENAME', 'cd', 'rd')
    expired('ka')
    call('KEYS', '*')
    call('SET', 'ka', 'n', 'NX')
    expired('sa')
    call('SCAN', 0, 'COUNT', 1000)
    call('SET', 'sa', 'n', 'NX')
    expired('sb')
    call('SCAN', 0, 'TYPE', 'string', 'COUNT', 1000)
    expired('sc')
    call('SCAN', 0, 'MATCH', 's*', 'COUNT', 1000)
    expired('a')
    call('SORT', 'lst', 'BY', 'w*', 'ALPHA')
    call('SET', 'a', 'n', 'NX')
    expired('b')
    call('SORT_RO', 'lst', 'BY', 'nosort', 'GET', '*')
    expired('wa')
    call('SORT', 'lst', 'BY', 'w*', 'GET', '#', 'GET', 'w*', 'STORE', 'sorted')
    call('SELECT', 4)
    expired('only')
    call('RANDOMKEY')
    call('SET', 'only', 'n', 'NX')
    call('SELECT', 0)
    call('SELECT', 5)
    expired('act')
    call('DEBUG', 'SET-ACTIVE-EXPIRE', 1)
    sl.wait_for(lambda: c.call('DBSIZE') == 0, 30, 'active expiry to remove the key')
    call('DEBUG', 'SET-ACTIVE-EXPIRE', 0)
    call('SET', 'act', 'n', 'NX')
    call('SELECT', 0)
    call('HSET', 'h', 'f1', 1, 'f2', 2, 'f3', 3)
    call('HPEXPIRE', 'h', 1, 'FIELDS', 1, 'f1')
    call('HPEXPIRE', 'h', 900000, 'FIELDS', 1, 'f2')
    pass_ms(c, 2)
    call('HPERSIST', 'h', 'FIELDS', 3, 'f1', 'f2', 'f3')
    call('HPEXPIRE', 'h', 900000, 'FIELDS', 1, 'f2')
    call('HPERSIST', 'h', 'FIELDS', 1, 'f2')
    call('HPERSIST', 'h', 'FIELDS', 2, 'f3', 'nope')
    call('HSET', 'h2', 'a', 1, 'b', 2)
    call('HPEXPIRE', 'h2', 1, 'FIELDS', 1, 'a')
    pass_ms(c, 2)
    call('HSETNX', 'h2', 'a', 5)
    call('HINCRBY', 'h2', 'b', 1)
    call('HSET', 'h3', 'a', 1)
    call('HPEXPIRE', 'h3', 1, 'FIELDS', 1, 'a')
    pass_ms(c, 2)
    call('RPUSH', 'hl', '3')
    call('SORT', 'hl', 'BY', 'h*->a', 'GET', 'h*->a', 'STORE', 'hs')
    expired('t1')
    call('MULTI')
    call('GET', 't1')
    call('SET', 't1', 'n', 'NX')
    call('EXEC')
    expired('t2')
    call('MULTI')
    call('KEYS', '*')
    call('SCAN', 0, 'COUNT', 1000)
    call('SET', 't2', 'n', 'NX')
    call('EXEC')
    expired('ev')
    call('EVAL', "redis.call('GET', KEYS[1]) return redis.call('SET', KEYS[1], 'n', 'NX')", 1, 'ev')
    expired('ev2')
    call('EVAL', "redis.call('SCAN', 0, 'COUNT', 1000) return redis.call('SET', KEYS[1], 'n', 'NX')", 1, 'ev2')
    expired('ev3')
    call('EVAL', "redis.call('EXISTS', KEYS[1]) return redis.call('GET', KEYS[1])", 1, 'ev3')
    expired('ev4')
    call('MULTI')
    call('EVAL', "redis.call('GET', KEYS[1]) return redis.call('SET', KEYS[1], 'n', 'NX')", 1, 'ev4')
    call('EXEC')
    call('DBSIZE')
    return out


def masked(rows):
    out = []
    for r in rows:
        r = list(r)
        for i in range(len(r) - 1):
            if r[i].upper() in (b'PXAT', b'PEXPIREAT') and r[i + 1].isdigit():
                r[i + 1] = b'<t>'
        if r and r[0].upper() == b'HPEXPIREAT':
            r[2] = b'<t>'
        out.append(b' '.join(r).decode(errors='replace'))
    return out


def repeated_deletions(rows):
    found = []
    db = 0
    deleted = set()
    for at, r in enumerate(rows):
        name = r[0].upper() if r else b''
        if name == b'SELECT':
            db = int(r[1])
            continue
        if name in (b'MULTI', b'EXEC'):
            continue
        if name == b'DEL':
            for key in r[1:]:
                if (db, key) in deleted:
                    found.append((at, db, key.decode(errors='replace')))
                deleted.add((db, key))
            continue
        for key in r[1:]:
            deleted.discard((db, key))
    return found


def value(c, k, kind):
    if kind == 'string':
        return c.call('GET', k)
    if kind == 'list':
        return c.call('LRANGE', k, 0, -1)
    if kind == 'hash':
        fields = c.call('HGETALL', k)
        names = sorted(fields[0::2])
        deadlines = c.call('HPEXPIRETIME', k, 'FIELDS', len(names), *names) if names else []
        return sorted(zip(fields[0::2], fields[1::2])), list(zip(names, deadlines))
    return c.call('DUMP', k)


def keyspace(c):
    state = []
    for db in range(DATABASES):
        c.call('SELECT', db)
        for k in sorted(c.call('KEYS', '*')):
            kind = c.call('TYPE', k)
            state.append((db, k, kind, (c.call('PEXPIRETIME', k), value(c, k, kind))))
    c.call('SELECT', 0)
    return state


def log_bytes(d, opener):
    return b''.join(opener(f) for f in sealed_files.incr_files(d, opener))


def run(binary, folder, key_file, threads):
    d = Path(folder) / ('server-%d' % threads)
    d.mkdir()
    arguments = list(ARGS)
    opener = sealed_files.plain
    if key_file:
        arguments += ['--encryption-key-file', str(key_file)]
        opener = sealed_files.Opener(Path(key_file).read_text().strip())
    server = lf.Run(binary, d, arguments, threads)
    code, text = server.start()
    if code is not None:
        raise AssertionError('server exited with %r: %s' % (code, text[-2000:]))
    c = server.client()
    workload(c)
    jobs = int(info(c).get('keyspace_jobs_completed', 0))
    before = keyspace(c)
    data = log_bytes(d, opener)
    refused = None
    if key_file:
        broken = bytearray(sealed_files.plain(sealed_files.incr_files(d, opener)[0]))
        broken[sealed_files.HEADER + sealed_files.WORD] ^= 1
        try:
            opener.open(bytes(broken))
            refused = False
        except ValueError:
            refused = True
    server.stop(signal.SIGKILL)
    code, text = server.start()
    if code is not None:
        raise AssertionError('restart exited with %r: %s' % (code, text[-2000:]))
    c = server.client()
    c.call('DEBUG', 'SET-ACTIVE-EXPIRE', 0)
    after = keyspace(c)
    server.stop()
    return data, before, after, refused, jobs


def main():
    parser = argparse.ArgumentParser(description='Compare the append-only records of a workload over expired keys with the recorded list.')
    parser.add_argument('--server', type=Path, default=ROOT / 'bin/eski')
    parser.add_argument('--sealed', action='store_true', help='run the server with an encryption key and open the sealed files')
    parser.add_argument('--print', action='store_true', help='print the masked records instead of comparing them')
    args = parser.parse_args()
    binary = args.server.resolve()
    if not binary.is_file():
        parser.error('server binary does not exist: %s' % binary)
    failed = False
    with tempfile.TemporaryDirectory(prefix='eski-expiry-log-') as folder:
        key_file = None
        if args.sealed:
            key_file = Path(folder) / 'key'
            sealed_files.write_key(key_file)
        for threads in ((0,) if args.print else THREAD_COUNTS):
            data, before, after, refused, jobs = run(binary, folder, key_file, threads)
            rows = sl.records(data)
            lines = masked(rows)
            if args.print:
                print('\n'.join(lines))
                return 0
            problems = []
            if b''.join(encode(r) for r in rows) != data:
                problems.append('the log is not a run of canonical records')
            repeats = repeated_deletions(rows)
            if repeats:
                problems.append('a key deleted again with no record in between: %s' % repeats)
            expected = EXPECTED.read_text().splitlines()
            if threads == 0 and lines != expected:
                diff = '\n'.join(difflib.unified_diff(expected, lines, 'expected', 'logged', n=1, lineterm=''))
                problems.append('the records differ from %s:\n%s' % (EXPECTED.relative_to(ROOT), diff))
            if refused is False:
                problems.append('the opener accepted a sealed file with one changed byte')
            if threads and not jobs:
                problems.append('no command of the workload ran on a keyspace thread')
            if before != after:
                then = {(db, k): rest for db, k, *rest in before}
                now = {(db, k): rest for db, k, *rest in after}
                changed = sorted(name for name in set(then) | set(now) if then.get(name) != now.get(name))
                problems.append('the keyspace after a kill and a restart differs from the acknowledged one at %s' % changed)
            print('keyspace threads %d: %d records, %d keys before the kill, %d after the restart, %d keyspace jobs%s' % (
                threads, len(rows), len(before), len(after), jobs, ', sealed files' if args.sealed else ''))
            for problem in problems:
                print('FAILED: ' + problem)
            failed = failed or bool(problems)
    if not failed:
        print('ok')
    return 1 if failed else 0


if __name__ == '__main__':
    raise SystemExit(main())
