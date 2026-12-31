import argparse
import bisect
import json
import os
import shutil
import signal
import statistics
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import aof_append
import open_loop
from aof_append import MODES, RULES, VALUE, head, top, wait_anchored
from harness import Conn, Server, ServerError, cpu_seconds, encode, parse_info, sha256

SCHEMA = 'eski-change-log-shipping-v1'
CONFIGS = {
    'plain-always': dict(mode='off', fsync='always', sealed=False),
    'plain-everysec': dict(mode='off', fsync='everysec', sealed=False),
    'sealed-everysec': dict(mode='off', fsync='everysec', sealed=True),
    'labels-everysec': dict(mode='labels', fsync='everysec', sealed=False),
    'owners-everysec': dict(mode='owners', fsync='everysec', sealed=False),
}
PARTITIONS = 100
REPLAY_PASSWORD = 'replay-of-one-benchmark'
SAMPLE_SECONDS = 0.01
FAILURES = (RuntimeError, OSError, ServerError, EOFError, ValueError, KeyError, SystemExit, subprocess.SubprocessError)
TIMED = ('_s', '_ms', '_per_s', '_cpus')
METHOD = ('The primary, the standby and the restored server run in containers, the first two on CPUs of their own; the shipping and the replay tool share '
          'another CPU, the writers have one and the sampler has one. A server is filled before the tool starts, so the first copy shows how fast a '
          'backlog leaves; the same copy is then restored and started, and replayed into a standby from its first base. At the fixed rates the tools '
          'already follow. The sampler reads the position of the primary, the copy and the standby every 10 ms, and the lag at a moment is the age of '
          'the oldest record that the follower did not hold then. For the loss the primary and the shipping tool are killed at the same moment, as when '
          'their host is lost with its disk, and the restored copy is compared with the numbered writes that were acknowledged.')


def lags(primary, follower):
    times, positions = [at for at, _ in primary], [position for _, position in primary]
    found = []
    for at, position in follower:
        index = bisect.bisect_right(positions, position)
        found.append(max(0.0, at - times[index]) if index < len(times) else 0.0)
    return found


def summarised(values):
    return {name + '_ms': value * 1000 for name, value in open_loop.percentiles(values).items()}


def loss(acknowledged, present, killed):
    keys = [key for key, _ in acknowledged]
    if present != set(range(len(present))):
        raise RuntimeError('the restored keys are not the first ones that were written')
    last = max((at for key, at in acknowledged if key in present), default=None)
    return dict(acknowledged=len(keys), restored=len(present), lost=sum(key not in present for key in keys),
                newest_restored_age_ms=(killed - last) * 1000 if last is not None else None)


def untimed(value):
    if isinstance(value, dict):
        return {key: untimed(item) for key, item in value.items() if not str(key).endswith(TIMED) and key not in ('load', 'valid')}
    return [untimed(item) for item in value] if isinstance(value, list) else value


def interrupted(number, frame):
    raise KeyboardInterrupt


def wait(predicate, timeout, what, alive=lambda: None):
    end = time.monotonic() + timeout
    while not predicate():
        alive()
        if time.monotonic() > end:
            raise RuntimeError('%s did not happen within %d s' % (what, timeout))
        time.sleep(0.005)
    return time.monotonic()


class Case:
    def __init__(self, args, name, folder):
        self.args, self.name, self.folder = args, name, folder
        self.spec = CONFIGS[name]
        self.mode = self.spec['mode']
        self.top = top(self.mode)
        self.servers, self.tools = [], []
        folder.mkdir(parents=True)
        self.log, self.copy = folder / 'log', folder / 'copy'
        for path in (self.log, self.copy):
            path.mkdir(mode=0o700)
        self.seal = []
        if self.spec['sealed']:
            key = folder / 'seal.key'
            key.write_text(os.urandom(32).hex() + '\n')
            key.chmod(0o600)
            self.seal = ['--seal-key-file', str(key)]

    def server(self, port, folder, options, cpus):
        login = ['--user', 'default', *RULES, *MODES[self.mode]['login']] if MODES[self.mode]['login'] else []
        started = Server(self.args.server, port, folder, [*MODES[self.mode]['args'], '--enable-debug-command', 'local', *options, *login], cpus=cpus)
        self.servers.append(started)
        return started

    def primary(self):
        self.source = self.server(self.args.port, self.folder / 'primary', ['--appendonly', 'yes', '--appendfsync', self.spec['fsync'],
                                                                             '--auto-aof-rewrite-percentage', '0', '--change-log-dir', self.log],
                                  self.args.server_cpus)
        self.c = self.source.conn()
        wait_anchored(self.c, head_args=self.top)

    def standby(self):
        folder = self.folder / 'standby'
        folder.mkdir()
        self.reader('restore', folder / 'dump.rdb', '--snapshot-only')
        rights = {'off': [], 'labels': ['clearance:*'], 'owners': ['clearance:*', 'owner-operator']}[self.mode]
        login = ['--user', 'replay', 'on', '>' + REPLAY_PASSWORD, 'resetkeys', '+changelog|position', '+changelog|apply', *rights]
        password = self.folder / 'replay.password'
        password.write_text(REPLAY_PASSWORD + '\n')
        password.chmod(0o600)
        self.follower = self.server(self.args.port + 1, folder, ['--change-log-standby', 'yes', *login], self.args.standby_cpu)
        self.f = self.follower.conn()

    def command(self, *argv):
        return ['taskset', '-c', str(self.args.tool_cpu), str(self.args.reader), *(str(part) for part in argv)]

    def reader(self, *argv):
        done = subprocess.run(self.command(self.copy, *argv, *self.seal), capture_output=True, text=True, timeout=1800)
        if done.returncode:
            raise RuntimeError('%s of the copy exited with %d: %s' % (argv[0], done.returncode, done.stderr[-500:]))
        return done.stdout

    def tool(self, name, *argv):
        log = (self.folder / (name + '.log')).open('ab')
        process = subprocess.Popen(self.command(*argv), stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        log.close()
        self.tools.append(process)
        return process

    def ship(self):
        self.shipper = self.tool('ship', self.log, 'ship', self.copy, '--aof-dir', self.folder / 'primary/appendonlydir', '--poll-ms', self.args.poll_ms, *self.seal)

    def replay(self):
        words = [self.copy, 'replay', '127.0.0.1', self.args.port + 1, '--user', 'replay', '--password-file', self.folder / 'replay.password', '--poll-ms', self.args.poll_ms, *self.seal]
        self.replayer = self.tool('replay', *words)

    def failed(self, code):
        return RuntimeError('a tool exited with %d: %s' % (code, ' '.join(path.read_text()[-500:] for path in sorted(self.folder.glob('*.log')))))

    def alive(self):
        for tool in self.tools:
            if tool.poll() is not None:
                raise self.failed(tool.returncode)

    def end(self, tool, codes=(0,)):
        self.alive()
        self.tools.remove(tool)
        tool.terminate()
        code = tool.wait(60)
        if code not in codes:
            raise self.failed(code)

    def position(self):
        _, epoch, _, position = self.c.call(*self.top, 'CHANGELOG', 'POSITION')
        return epoch.decode(), position

    def copied(self):
        done = subprocess.run(self.command(self.copy, 'status', *self.seal), capture_output=True, text=True, timeout=60)
        ends = [dict(part.split('=', 1) for part in line.split()) for line in done.stdout.splitlines() if line.startswith('epoch=')]
        return (ends[-1]['epoch'], int(ends[-1]['to'])) if done.returncode == 0 and ends else (None, 0)

    def applied(self, connection=None):
        info = parse_info((connection or self.f).call(*self.top, 'INFO', 'persistence'))
        return info['change_log_standby_epoch'], int(info['change_log_standby_next_position'])

    def digest(self, connection):
        return connection.call(*self.top, 'DEBUG', 'DIGEST' if self.mode == 'off' else 'DIGEST-SCOPES')

    def fill(self, writes):
        frames = [encode(head(self.mode, number % PARTITIONS) + ['SET', 'fill:%d' % number, VALUE]) for number in range(writes)]
        if any(reply != 'OK' for reply in self.c.pipeline(frames, 100)):
            raise RuntimeError('filling the primary failed')

    def close(self):
        for tool in self.tools:
            if tool.poll() is None:
                tool.kill()
            tool.wait()
        for server in self.servers:
            server.stop()


def folder_bytes(folder, pattern='*'):
    return sum(path.stat().st_size for path in Path(folder).glob(pattern) if path.is_file())


def backlog(case, writes):
    case.fill(writes)
    target = case.position()
    size = folder_bytes(case.log, 'eski-change-segment-*')
    began = time.monotonic()
    case.ship()
    done = wait(lambda: case.copied() == target, 1800, 'the copy of the backlog', case.alive)
    row = dict(writes=writes, log_bytes=size, copy_bytes=folder_bytes(case.copy), ship_s=done - began, ship_mib_per_s=size / 1048576 / (done - began),
               ship_writes_per_s=writes / (done - began))
    if 'damaged=0' not in case.reader('verify'):
        raise RuntimeError('the copy is damaged')
    return row, target


def restored(case, target, name, digest=None):
    folder = case.folder / name
    began = time.monotonic()
    text = case.reader('restore', folder)
    built = time.monotonic()
    if target and 'epoch=%s position=%d' % target not in text:
        raise RuntimeError('restore reached %s and not position %d' % (text.strip(), target[1]))
    server = case.server(case.args.port + 2, folder, ['--appendonly', 'yes'], case.args.standby_cpu)
    connection = Conn(case.args.port + 2, timeout=1800)
    while parse_info(connection.call(*case.top, 'INFO', 'persistence')).get('loading') != '0':
        time.sleep(0.01)
    ready = time.monotonic()
    if digest is not None and case.digest(connection) != digest:
        raise RuntimeError('the restored server does not hold the data of the primary')
    return dict(restore_s=built - began, start_s=ready - built, recovery_s=ready - began), server, connection


def follow(case, target, writes, digest):
    case.standby()
    base = case.applied()[1]
    began = time.monotonic()
    case.replay()
    done = wait(lambda: case.applied() == target, 1800, 'the standby following the copy', case.alive)
    if case.digest(case.f) != digest:
        raise RuntimeError('the standby does not hold the data of the primary')
    return dict(records=target[1] - base, writes=writes, replay_s=done - began, replay_writes_per_s=writes / (done - began))


class Sampler(threading.Thread):
    def __init__(self, case):
        super().__init__(daemon=True)
        self.case, self.halt, self.error = case, threading.Event(), None
        self.primary, self.copy, self.applied = [], [], []

    def run(self):
        try:
            source, follower = Conn(self.case.args.port), Conn(self.case.args.port + 1)
            while not self.halt.is_set():
                began = time.monotonic()
                info = parse_info(source.call(*self.case.top, 'INFO', 'persistence'))
                self.primary.append((time.monotonic(), int(info['change_log_next_position'])))
                self.applied.append((time.monotonic(), self.case.applied(follower)[1]))
                self.copy.append((time.monotonic(), self.case.copied()[1]))
                self.halt.wait(max(0, SAMPLE_SECONDS - (time.monotonic() - began)))
            source.close()
            follower.close()
        except (OSError, EOFError, ValueError, KeyError, ServerError, subprocess.SubprocessError) as error:
            self.error = '%s: %s' % (type(error).__name__, error)

    def finish(self):
        self.halt.set()
        self.join(60)
        if self.error or not self.copy:
            raise RuntimeError('the position sampler failed: %s' % (self.error or 'no sample'))


def at_rate(case, rate, seconds, repetition, tools):
    args, out = case.args, case.folder / ('rate-%d-%s.json' % (rate, 'shipped' if tools else 'alone'))
    keys = dict(prefix='rate:', count=100000, bytes=len(VALUE))
    words = ' '.join(head(case.mode, 1) + ['SET __key__ __data__'])
    sampler = Sampler(case) if tools else None
    used = {name: cpu_seconds(pid) for name, pid in (('primary', case.source.pid), *((('ship', case.shipper.pid), ('replay', case.replayer.pid)) if tools else ()))}
    began = time.monotonic()
    if sampler:
        sampler.start()
    process = open_loop.paced_start(args.paced['binary'], args.port, args.load_cpu, words, rate, args.connections, seconds, keys, out, args.seed, repetition)
    found = open_loop.paced_result(process, out, seconds + 90)
    elapsed = time.monotonic() - began
    if sampler:
        sampler.finish()
    row = dict(rate=rate, shipped=tools, seconds=seconds, valid=bool(found.get('valid')) and found.get('ops_per_sec', 0) >= open_loop.REACHED * rate, load=found)
    for name, before in used.items():
        row[name + '_cpus'] = (cpu_seconds(dict(primary=case.source, ship=getattr(case, 'shipper', None), replay=getattr(case, 'replayer', None))[name].pid) - before) / elapsed
    if sampler:
        row['samples'] = len(sampler.copy)
        row['copy_lag_ms'] = summarised(lags(sampler.primary, sampler.copy))
        row['standby_lag_ms'] = summarised(lags(sampler.primary, sampler.applied))
        (case.folder / ('positions-%d.json' % rate)).write_text(json.dumps(dict(primary=sampler.primary, copy=sampler.copy, standby=sampler.applied)) + '\n')
    return row


def settle(case):
    target = case.position()
    wait(lambda: case.copied() == target and case.applied() == target, 300, 'the followers reaching the primary', case.alive)
    if case.digest(case.c) != case.digest(case.f):
        raise RuntimeError('the standby differs from the primary after the load')


def numbered_writes(case, rate, seconds, acknowledged, halt):
    connection = Conn(case.args.port, timeout=30)
    began, number, batch = time.monotonic(), 0, max(1, int(rate * 0.005))
    try:
        while not halt.is_set():
            due = began + number / rate
            time.sleep(max(0, due - time.monotonic()))
            connection.s.sendall(b''.join(encode(head(case.mode, 1) + ['SET', 'n:%d' % (number + offset), VALUE]) for offset in range(batch)))
            for offset in range(batch):
                if connection.reply() != 'OK':
                    raise RuntimeError('a numbered write was refused')
                acknowledged.append((number + offset, time.monotonic()))
            number += batch
    except (OSError, EOFError):
        return


def killed(args, name, folder, round_number):
    case = Case(args, name, folder)
    try:
        case.primary()
        case.ship()
        wait(lambda: case.copied()[1] > 0, 60, 'the first base in the copy', case.alive)
        acknowledged, halt = [], threading.Event()
        writer = threading.Thread(target=numbered_writes, args=(case, args.loss_rate, args.loss_seconds, acknowledged, halt), daemon=True)
        writer.start()
        time.sleep(args.loss_seconds + 0.037 * round_number)
        case.alive()
        case.tools.remove(case.shipper)
        case.shipper.kill()
        os.kill(case.source.pid, signal.SIGKILL)
        at = time.monotonic()
        halt.set()
        writer.join(60)
        case.shipper.wait(60)
        before = [row for row in acknowledged if row[1] <= at]
        shipped = case.copied()
        times, _, connection = restored(case, shipped, 'recovered')
        present = {int(key[2:]) for key in scan(connection, head(case.mode, 1), 'n:*')}
        row = dict(loss(acknowledged, present, at), config=name, round=round_number, rate=args.loss_rate, acknowledged_before_kill=len(before), **times)
        connection.close()
        return row
    finally:
        case.close()


def scan(connection, prefix, pattern):
    cursor, keys = b'0', []
    while True:
        cursor, found = connection.call(*prefix, 'SCAN', cursor, 'MATCH', pattern, 'COUNT', 1000)
        keys += found
        if cursor == b'0':
            return keys


def followed(args, name, folder, repetition):
    case = Case(args, name, folder)
    row = dict(config=name, repetition=repetition, **CONFIGS[name])
    try:
        case.primary()
        row['backlog'], target = backlog(case, args.writes)
        digest = case.digest(case.c)
        row['restore'], server, connection = restored(case, target, 'restored', digest)
        connection.close()
        server.stop()
        case.servers.remove(server)
        row['standby'] = follow(case, target, args.writes, digest)
        row['rates'] = [at_rate(case, rate, args.seconds, repetition, True) for rate in args.rates]
        settle(case)
        case.end(case.replayer, (0, -signal.SIGTERM))
        case.end(case.shipper)
        row['rates'] += [at_rate(case, rate, args.seconds, repetition, False) for rate in args.rates]
        case.c.close()
        case.f.close()
        return row
    finally:
        case.close()


def middle(rows, pick):
    values = [value for value in map(pick, rows) if value is not None]
    return dict(median=statistics.median(values), low=min(values), high=max(values), count=len(values)) if values else None


def table(rows, losses):
    found = []
    for name in dict.fromkeys(row['config'] for row in rows):
        mine = [row for row in rows if row['config'] == name]
        entry = dict(config=name, ship_mib_per_s=middle(mine, lambda row: row['backlog']['ship_mib_per_s']),
                     replay_writes_per_s=middle(mine, lambda row: row['standby']['replay_writes_per_s']),
                     recovery_s=middle(mine, lambda row: row['restore']['recovery_s']), rates=[])
        for rate in dict.fromkeys(part['rate'] for row in mine for part in row['rates']):
            parts = [part for row in mine for part in row['rates'] if part['rate'] == rate and part['valid']]
            shipped, alone = ([part for part in parts if part['shipped'] == wanted] for wanted in (True, False))
            p99 = lambda part: next(value for key, value in part['load']['from_schedule_ms'].items() if float(key[1:]) == 99)
            entry['rates'].append(dict(rate=rate, copy_lag_p99_ms=middle(shipped, lambda part: part['copy_lag_ms']['p99_ms']),
                                       standby_lag_p99_ms=middle(shipped, lambda part: part['standby_lag_ms']['p99_ms']),
                                       write_p99_shipped_ms=middle(shipped, p99), write_p99_alone_ms=middle(alone, p99)))
        entry['lost_writes'] = middle([row for row in losses if row['config'] == name], lambda row: row['lost'])
        entry['newest_restored_age_ms'] = middle([row for row in losses if row['config'] == name], lambda row: row['newest_restored_age_ms'])
        found.append(entry)
    return found


def main():
    parser = argparse.ArgumentParser(description='The local change log on its way to a second copy: how fast a backlog is shipped, restored and replayed '
                                     'into a standby, how far the copy and the standby are behind at fixed write rates and what following costs the '
                                     'primary, and how many acknowledged writes are missing after the primary is lost.')
    parser.add_argument('--server', type=Path, required=True)
    parser.add_argument('--reader', type=lambda path: Path(path).resolve(), required=True, help='the eski-change-log tool')
    parser.add_argument('--server-cpus', required=True)
    parser.add_argument('--client-cpus', required=True, help='four CPUs or more: writers, tools, standby and sampler')
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--configs', default=','.join(CONFIGS))
    parser.add_argument('--writes', type=int, default=1000000)
    parser.add_argument('--rates', default='2000,20000', help='writes per second while the tools follow')
    parser.add_argument('--connections', type=int, default=16)
    parser.add_argument('--seconds', type=int, default=30)
    parser.add_argument('--poll-ms', type=int, default=100)
    parser.add_argument('--loss-rate', type=int, default=5000)
    parser.add_argument('--loss-seconds', type=float, default=5)
    parser.add_argument('--loss-rounds', type=int, default=5)
    parser.add_argument('--repetitions', type=int, default=3)
    parser.add_argument('--seed', type=int, default=422)
    parser.add_argument('--verify-only', action='store_true', help='run everything once at a small size, check the data at every end and keep no time')
    args = parser.parse_args()
    client = sorted(cpus(args.client_cpus))
    if len(client) < 4 or set(client) & cpus(args.server_cpus):
        parser.error('--client-cpus needs at least four CPUs outside --server-cpus')
    names = args.configs.split(',')
    if set(names) - set(CONFIGS):
        parser.error('--configs takes ' + ', '.join(CONFIGS))
    args.load_cpu, args.tool_cpu, args.standby_cpu, args.sampler_cpu = client[:4]
    args.rates = [int(rate) for rate in args.rates.split(',')]
    if args.verify_only:
        args.writes, args.rates, args.seconds, args.repetitions, args.loss_rounds, args.loss_seconds = 3000, [500], 1, 1, 1, 0.5
    os.sched_setaffinity(0, {args.sampler_cpu})
    signal.signal(signal.SIGTERM, interrupted)
    args.out = args.out.resolve()
    args.out.mkdir(parents=True)
    summary = dict(schema=SCHEMA, method=METHOD, timed=not args.verify_only, exit_code=1, binary_sha256=sha256(args.server), reader_sha256=sha256(args.reader),
                   server_cpus=args.server_cpus, client_cpus=args.client_cpus, writes=args.writes, value_bytes=len(VALUE), poll_ms=args.poll_ms, rows=[], losses=[], failures=[])

    def save():
        (args.out / 'summary.json').write_text(json.dumps(untimed(summary) if args.verify_only else summary, indent=1) + '\n')
    try:
        args.paced = summary['paced_client'] = open_loop.build_paced(args.out)
        for kind, count, run in (('rows', args.repetitions, followed), ('losses', args.loss_rounds, killed)):
            for number in range(1, count + 1):
                for name in names if number % 2 else names[::-1]:
                    folder = args.out / ('%s-%d-%s' % ({'rows': 'rep', 'losses': 'loss'}[kind], number, name))
                    try:
                        summary[kind].append(run(args, name, folder, number))
                    except FAILURES as error:
                        summary['failures'].append(dict(kind=kind, config=name, round=number, reason='%s: %s' % (type(error).__name__, str(error)[:3000])))
                        print('failed: %s %s: %s' % (kind, name, error), file=sys.stderr)
                    discard(folder, args.verify_only)
                    save()
        if not args.verify_only:
            summary['medians'] = table(summary['rows'], summary['losses'])
        summary['exclusions'] = [dict(config=row['config'], repetition=row['repetition'], rate=part['rate'], shipped=part['shipped'],
                                      reasons=part['load'].get('error') or part['load'].get('invalid_reasons') or ['below the offered rate'])
                                 for row in summary['rows'] for part in row['rates'] if not part['valid']]
        summary['exit_code'] = int(bool(summary['failures']) or not summary['rows'] or not summary['losses'])
    except FAILURES as error:
        summary['error'] = '%s: %s' % (type(error).__name__, error)
        print(summary['error'], file=sys.stderr)
    finally:
        save()
    return summary['exit_code']


def discard(folder, everything):
    for path in folder.iterdir():
        if path.is_dir():
            shutil.rmtree(path)
        elif everything and path.name.startswith(('rate-', 'positions-')):
            path.unlink()


def cpus(text):
    found = set()
    for part in text.split(','):
        low, _, high = part.partition('-')
        found.update(range(int(low), int(high or low) + 1))
    return found


if __name__ == '__main__':
    sys.exit(main())
