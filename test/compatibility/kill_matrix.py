import argparse
import ctypes
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import types

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/compatibility'))
sys.path.insert(0, str(ROOT / 'test/threading'))
import labelled_files as lf
import scoped_log as sl

LIBRARY = "#!lua name=kmlib\nredis.register_function('kmf', function() return 7 end)"
OPEN = 'open,openat'
RENAME = 'rename,renameat,renameat2'
POINTS = ('a-open-temp-base', 'b-write-temp-base', 'c-open-new-incr', 'd-rename-base', 'e-open-manifest',
          'f-rename-manifest', 'g-write-new-incr', 'h-history-manifest')
AFTER = {'g-write-new-incr', 'h-history-manifest'}
SCENARIOS = ('turnon-labels', 'turnon-owners', 'owners-onto-labels', 'rename', 'extension', 'forget-owners',
             'forget-both', 'adopt-plain', 'adopt-both')
FORGOTTEN = 'forgotten-user-77'
SECRET = 'FORGOTTENDATA77'
KEPT = 'stays-user-5'
PR_SET_PTRACER = 0x59616d61
PR_SET_PTRACER_ANY = ctypes.c_ulong(-1)
LIBC = ctypes.CDLL(None, use_errno=True)
TRACERS = []
WORK = None


def allow_tracer():
    LIBC.prctl(PR_SET_PTRACER, PR_SET_PTRACER_ANY, 0, 0, 0)


class TracedPopen(subprocess.Popen):
    def __init__(self, *arguments, **options):
        options.setdefault('preexec_fn', allow_tracer)
        super().__init__(*arguments, **options)


lf.subprocess = types.SimpleNamespace(**{name: getattr(subprocess, name) for name in dir(subprocess) if not name.startswith('__')})
lf.subprocess.Popen = TracedPopen


def fresh(name):
    d = WORK / name
    if d.exists():
        shutil.rmtree(d)
    d.mkdir(parents=True)
    return d


def key_file():
    k = WORK / 'key'
    if not k.exists():
        text = subprocess.run(['openssl', 'rand', '-hex', '32'], capture_output=True, check=True).stdout.decode().strip()
        k.write_text(text + '\n')
        k.chmod(0o600)
    return k


def configuration(kind, extra=(), key=False):
    args = list(sl.SEEDS + sl.LOG) if kind == 'plain' else list(sl.mode_args(kind))
    args += list(extra)
    if key:
        args += ['--encryption-key-file', str(key_file())]
    return {'kind': kind, 'args': args}


def top_label(arguments):
    levels, compartments = 'U,C,S', 'A,B'
    for i, a in enumerate(arguments):
        if a == '--label-levels':
            levels = arguments[i + 1]
        if a == '--label-compartments':
            compartments = arguments[i + 1]
    return levels.split(',')[-1] + '//' + '/'.join(compartments.split(','))


def prefix(conf):
    kind = conf['kind']
    if kind == 'plain':
        return ()
    if kind == 'owners':
        return ('LABEL', 'AS', 'UNCLASSIFIED', 'SHARED')
    label = top_label(conf['args'])
    return ('LABEL', 'AS', label, 'SHARED') if kind == 'both' else ('LABEL', 'AS', label)


def start(d, conf, binary):
    run = lf.Run(binary, d, conf['args'], 0)
    code, text = run.start()
    if code is not None:
        return run, None, code, text
    c = run.client()
    if conf['kind'] != 'plain':
        owners = conf['kind'] in ('owners', 'both')
        c.call('ACL', 'SETUSER', 'default', *(sl.OWNER_OPERATOR if owners else sl.OPERATOR))
    return run, c, None, text


def state(c, conf):
    p = prefix(conf)
    functions = sorted(x[1] for x in c.call(*p, 'FUNCTION', 'LIST'))
    return {'digest': c.call(*p, 'DEBUG', 'DIGEST'), 'dbsize': c.call(*p, 'DBSIZE'), 'functions': functions}


def current_incr(d):
    numbers = [int(m.group(1)) for p in sl.log_dir(d).iterdir()
               for m in [re.match(r'appendonly\.aof\.(\d+)\.incr\.aof$', p.name)] if m]
    return max(numbers)


def point_arguments(point, d, pid, following, sealed):
    def both(relative):
        return ['-P', relative, '-P', str(Path(d) / relative)]
    temp = both('temp-rewriteaof-bg-%s.aof' % pid)
    incr = both('appendonlydir/appendonly.aof.%d.incr.aof' % following)
    manifest = both('appendonlydir/temp-appendonly.aof.manifest')
    return {
        'a-open-temp-base': (temp, OPEN, 1),
        'b-write-temp-base': (temp, 'write', 1),
        'c-open-new-incr': (incr, OPEN, 1),
        'd-rename-base': (temp, RENAME, 1),
        'e-open-manifest': (manifest, OPEN, None),
        'f-rename-manifest': (manifest, RENAME, None),
        'g-write-new-incr': (incr, 'write', 2 if sealed else 1),
        'h-history-manifest': (manifest, OPEN, None),
    }[point]


def traced(pid):
    try:
        return re.search(r'TracerPid:\s*[1-9]', Path('/proc/%d/status' % pid).read_text())
    except FileNotFoundError:
        return None


def attach(pid, paths, calls, when):
    command = ['strace', '-f', '-qq', '-o', '/dev/null', '-p', str(pid), *paths, '-e', 'trace=' + calls,
               '-e', 'inject=%s:signal=KILL:when=%d' % (calls, when)]
    tracer = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    TRACERS.append(tracer)
    end = time.monotonic() + 20
    while not traced(pid):
        if tracer.poll() is not None:
            raise SystemExit('strace cannot attach to the server: %s' % tracer.stderr.read().decode(errors='replace').strip())
        if time.monotonic() > end:
            raise SystemExit('strace did not attach to the server within 20 seconds')
        time.sleep(0.01)
    return tracer


def died(run, timeout=60):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        code = run.process.poll()
        if code is not None:
            run.process = None
            return code
        time.sleep(0.01)
    return None


def reap_tracers():
    for tracer in TRACERS:
        if tracer.poll() is None:
            try:
                tracer.wait(timeout=10)
            except subprocess.TimeoutExpired:
                tracer.kill()
                tracer.wait()
    TRACERS.clear()


def mode_problems(d, private):
    directory = sl.log_dir(d)
    wanted = 0o700 if private else 0o755
    bad = []
    if directory.stat().st_mode & 0o777 != wanted:
        bad.append(('directory', oct(directory.stat().st_mode & 0o777)))
    for p in directory.iterdir():
        try:
            bits = p.stat().st_mode & 0o777
        except FileNotFoundError:
            continue
        if private and bits != 0o600:
            bad.append((p.name, oct(bits)))
    return bad


def scenario(name, key):
    if name == 'turnon-labels':
        return (configuration('plain', key=key), configuration('labels', key=key),
                ('CONFIG', 'SET', 'label-levels', 'U,C,S', 'label-compartments', 'A,B', 'label-trust-levels', 'WEB,VETTED'), 'empty', True)
    if name == 'turnon-owners':
        return configuration('plain', key=key), configuration('owners', key=key), ('CONFIG', 'SET', 'owners', 'yes'), 'empty', True
    if name == 'owners-onto-labels':
        return configuration('labels', key=key), configuration('both', key=key), ('CONFIG', 'SET', 'owners', 'yes'), 'empty', True
    if name == 'rename':
        return (configuration('labels', key=key), configuration('labels', ('--label-compartments', 'A,Z'), key=key),
                ('CONFIG', 'SET', 'label-compartments', 'A,Z'), 'data', True)
    if name == 'extension':
        return (configuration('labels', key=key), configuration('labels', ('--label-levels', 'U,C,S,T'), key=key),
                ('CONFIG', 'SET', 'label-levels', 'U,C,S,T'), 'data', False)
    mode = name.split('-')[1]
    conf = configuration(mode, ('--owners-forget-aof-delay', '0'), key=key)
    return conf, conf, ('SHUTDOWN',), 'forget', False


def fill(c, conf, kind):
    p = prefix(conf)
    c.call(*p, 'FUNCTION', 'LOAD', LIBRARY)
    if kind == 'empty':
        c.call(*p, 'SET', 'warm', '1')
        c.call(*p, 'DEL', 'warm')
        return
    if kind == 'data':
        for label in ('U', 'C', 'S//A', 'S//A/B'):
            c.call('LABEL', 'AS', label, 'SET', 'k-' + label, 'v-' + label)
        for i in range(1500):
            c.call('LABEL', 'AS', 'S//A/B', 'SET', 'big%d' % i, 'x' * 1000)
        return
    label = 'UNCLASSIFIED' if conf['kind'] == 'owners' else 'C'
    for user, tag in ((FORGOTTEN, SECRET), (KEPT, 'STAYSDATA5')):
        c.call('LABEL', 'AS', label, 'OWNER', user, 'SET', 'k-' + tag, tag)
        c.call('LABEL', 'AS', label, 'OWNER', user, 'RPUSH', 'l-' + tag, tag, 'two')
    for i in range(800):
        c.call('LABEL', 'AS', label, 'OWNER', KEPT, 'SET', 'big%d' % i, 'y' * 1000)
    c.call(*p, 'OWNERS', 'FORGET', FORGOTTEN)


def one(binary, name, point, key):
    old, new, trigger, kind, refuse_other = scenario(name, key)
    d = fresh('%s-%s-%s' % (name, point[0], 'key' if key else 'plain'))
    run, c, code, text = start(d, old, binary)
    if c is None:
        return 'the first start failed: %s' % text[-500:], {}
    try:
        fill(c, old, kind)
        want = state(c, old)
        following = current_incr(d) + 1
        pid = run.process.pid
        paths, calls, when = point_arguments(point, d, pid, following, bool(key))
        if when is None:
            when = 2 if point == 'h-history-manifest' else 1
        attach(pid, paths, calls, when)
        try:
            c.call(*prefix(old), *trigger)
        except (lf.ServerError, EOFError, OSError):
            pass
        code = died(run)
    finally:
        if run.process is not None and run.process.poll() is None:
            run.kill()
        reap_tracers()
    if code != -signal.SIGKILL:
        return 'the kill did not happen (exit %r)' % (code,), {}
    first, second = (new, old) if point in AFTER else (old, new)
    if kind == 'forget':
        first, second = old, None
    notes = {'loaded': 'new' if first is new and first is not old else 'old'}
    run2, c2, code2, text2 = start(d, first, binary)
    if c2 is None:
        return 'the restart was refused: %s' % [l for l in text2.splitlines() if 'efus' in l or 'Bad' in l or 'rror' in l][-3:], notes
    try:
        got = state(c2, first)
        problems = []
        if kind == 'empty':
            if got['functions'] != want['functions'] or got['dbsize'] != 0:
                problems.append(('state', want, got))
        elif got['digest'] != want['digest'] or got['functions'] != want['functions']:
            problems.append(('state', want, got))
        bad = mode_problems(d, first['kind'] != 'plain')
        if bad:
            problems.append(('modes', bad))
        if kind == 'forget':
            label = 'UNCLASSIFIED' if first['kind'] == 'owners' else 'C'
            if c2.call('LABEL', 'AS', label, 'OWNER', KEPT, 'GET', 'k-STAYSDATA5') != b'STAYSDATA5':
                problems.append('the kept user lost data')
            if c2.call('LABEL', 'AS', label, 'OWNER', FORGOTTEN, 'GET', 'k-' + SECRET) is not None:
                problems.append('the forgotten user came back')
            info = lf.info(c2, *prefix(first))
            covered = info['owners_forget_in_aof'] == info['owners_forget_sequence']
            held = [] if key else sl.holding(d, FORGOTTEN, skip=('server.log',)) + sl.holding(d, SECRET, skip=('server.log',))
            if covered and held:
                problems.append(('the forget reads as covered while files hold the id', held))
            notes['covered'] = covered
        run2.stop()
        if second is not None and refuse_other:
            run3, c3, code3, text3 = start(d, second, binary)
            if c3 is not None:
                run3.stop()
                problems.append('the other configuration also loaded')
        return problems, notes
    finally:
        if run2.process is not None and run2.process.poll() is None:
            run2.kill()


def wrapper():
    path = WORK / 'traced-start'
    if not path.exists():
        path.write_text('#!/bin/sh\n'
                        'arguments=$(printf \'%s\' "$TRACED_ARGUMENTS" | sed "s/@PID@/$$/g")\n'
                        'strace -f -qq -o /dev/null -p $$ $arguments &\n'
                        'printf \'%s\\n\' $! > "$TRACED_PID_FILE"\n'
                        'n=0\n'
                        'while ! grep -q \'^TracerPid:[[:space:]]*[1-9]\' /proc/$$/status; do\n'
                        '  n=$((n+1))\n'
                        '  if [ $n -gt 2000 ]; then exit 99; fi\n'
                        '  sleep 0.01\n'
                        'done\n'
                        'exec "$TRACED_BINARY" "$@"\n')
        path.chmod(0o700)
    return path


def gone(pid):
    return not Path('/proc/%d' % pid).exists()


def adopt(binary, point, mode):
    d = fresh('adopt-%s-%s' % (mode, point[0]))
    plain = configuration(mode)
    run, c, code, text = start(d, plain, binary)
    if c is None:
        return 'the first start failed: %s' % text[-500:], {}
    try:
        p = prefix(plain)
        c.call(*p, 'FUNCTION', 'LOAD', LIBRARY)
        for i in range(1500):
            c.call(*p, 'SET', 'big%d' % i, 'PLAINVALUE' + 'z' * 1000)
        want = state(c, plain)
        following = current_incr(d) + 2
    finally:
        run.stop()
    keyed = configuration(mode, ('--encryption-adopt-plain', 'yes'), key=True)
    paths, calls, when = point_arguments(point, d, '@PID@', following, True)
    if when is None:
        when = {'e-open-manifest': 2, 'f-rename-manifest': 2, 'h-history-manifest': 3}[point]
    pid_file = d.parent / (d.name + '.tracer')
    environment = {'TRACED_BINARY': str(binary), 'TRACED_PID_FILE': str(pid_file),
                   'TRACED_ARGUMENTS': ' '.join(paths + ['-e', 'trace=' + calls, '-e', 'inject=%s:signal=KILL:when=%d' % (calls, when)])}
    run = lf.Run(str(wrapper()), d, keyed['args'], 0)
    saved = dict(os.environ)
    os.environ.update(environment)
    try:
        code, text = run.start()
    finally:
        os.environ.clear()
        os.environ.update(saved)
    if code is None:
        run.kill()
        return 'the kill did not happen (the server came up)', {}
    if code != -signal.SIGKILL:
        return 'the kill did not happen (exit %r): %s' % (code, text[-400:]), {}
    tracer = int(pid_file.read_text())
    sl.wait_for(lambda: gone(tracer), 20, 'strace to exit')
    run2, c2, code2, text2 = start(d, keyed, binary)
    notes = {'loaded': 'with the switch'}
    if c2 is None and 'remove the setting' in text2:
        run2, c2, code2, text2 = start(d, configuration(mode, key=True), binary)
        notes['loaded'] = 'without the switch'
    if c2 is None:
        return 'the restart was refused: %s' % [l for l in text2.splitlines() if 'efus' in l or 'rror' in l][-3:], notes
    try:
        got = state(c2, plain)
        problems = []
        if got != want:
            problems.append(('state', want, got))
        try:
            sl.wait_for(lambda: not sl.holding(d, 'PLAINVALUE', skip=('server.log',)), 20, 'the plain files to go')
        except AssertionError:
            problems.append(('plain files left', sl.holding(d, 'PLAINVALUE', skip=('server.log',))))
        return problems, notes
    finally:
        if run2.process is not None and run2.process.poll() is None:
            run2.stop()


def matrix(scenarios, keys, points):
    for name in scenarios:
        for key in keys:
            for point in points:
                if name.startswith('adopt-') and (not key or (name == 'adopt-plain' and point == 'g-write-new-incr')):
                    continue
                yield name, key, point


def main():
    global WORK
    parser = argparse.ArgumentParser(description='Kill the server at every step of the synchronous rewrite and the install, then restart it.')
    parser.add_argument('--server', type=Path, default=ROOT / 'bin/eski')
    parser.add_argument('--ports', default='', help='loopback port range such as 7840-7879; kernel-chosen ports without it')
    parser.add_argument('--scenarios', default=','.join(SCENARIOS))
    parser.add_argument('--keys', default='0,1', help='0 for plain files, 1 for files sealed with a key')
    parser.add_argument('--points', default=','.join(POINTS))
    parser.add_argument('--list', action='store_true', help='print every kill point and exit')
    args = parser.parse_args()
    scenarios = [x for x in args.scenarios.split(',') if x]
    points = [x for x in args.points.split(',') if x]
    keys = [x == '1' for x in args.keys.split(',') if x]
    unknown = sorted(set(scenarios) - set(SCENARIOS)) + sorted(set(points) - set(POINTS))
    if unknown or not set(args.keys.split(',')) <= {'0', '1'}:
        parser.error('unknown scenarios, points or keys: %s' % ', '.join(unknown or [args.keys]))
    runs = list(matrix(scenarios, keys, points))
    if args.list:
        for name, key, point in runs:
            print(name, 'key' if key else 'plain', point)
        print('%d kill points' % len(runs))
        return 0
    for tool in ('strace', 'openssl'):
        if shutil.which(tool) is None:
            print('the kill matrix needs %s on PATH' % tool, file=sys.stderr)
            return 1
    if args.ports:
        sl.use_ports(args.ports)
    binary = args.server.resolve()
    if not binary.is_file():
        parser.error('server binary does not exist: %s' % binary)
    failed = 0
    with tempfile.TemporaryDirectory(prefix='eski-kill-matrix-') as folder:
        WORK = Path(folder)
        try:
            for name, key, point in runs:
                if name.startswith('adopt-'):
                    problems, notes = adopt(binary, point, name.split('-')[1])
                else:
                    problems, notes = one(binary, name, point, key)
                if problems:
                    failed += 1
                print(name, 'key' if key else 'plain', point, 'ok' if not problems else 'FAILED',
                      ' '.join('%s=%s' % item for item in sorted(notes.items())), problems or '', flush=True)
        finally:
            reap_tracers()
    print('%d of %d kill points failed' % (failed, len(runs)))
    return 1 if failed else 0


if __name__ == '__main__':
    raise SystemExit(main())
