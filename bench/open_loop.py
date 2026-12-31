import hashlib
import json
import math
import multiprocessing
import os
import select
import shutil
import socket
import subprocess
import time
from collections import deque
from pathlib import Path

import harness

PACED_SOURCE = Path(__file__).resolve().parent / 'paced_client.c'
PACED_FLAGS = ('-O2', '-pthread', '-Wall', '-Werror')
PERCENTS = (50, 90, 99, 99.9)
REACHED = 0.98
CLIENT_LIMIT_PCT = 85
LATE_LIMIT_NS = 1000000


def reply_end(buffer, at):
    line = buffer.find(b'\r\n', at)
    if line < 0:
        return -1
    kind = buffer[at:at + 1]
    if kind in b'+-:_,#(':
        return line + 2
    count = int(buffer[at + 1:line])
    end = line + 2
    if kind in b'$=!':
        if count < 0:
            return end
        end += count + 2
        return end if end <= len(buffer) else -1
    if kind not in b'*~>%':
        raise ValueError('unexpected reply type %r' % bytes(kind))
    for _ in range(max(0, count) * (2 if kind == b'%' else 1)):
        end = reply_end(buffer, end)
        if end < 0:
            return -1
    return end


class Replayed(harness.Conn):
    def __init__(self, data):
        self.buf, self.pos = bytearray(data), 0

    def fill(self):
        raise EOFError('the reply is incomplete')


def parsed(data):
    return Replayed(data).reply()


def percentiles(values, percents=PERCENTS):
    ordered = sorted(values)
    found = {'p%g' % percent: ordered[min(len(ordered), math.ceil(len(ordered) * percent / 100)) - 1] for percent in percents} if ordered else {}
    return dict(found, max=ordered[-1]) if ordered else found


def even_schedule(rate, seconds, count, seed):
    gap = 1000000000 / rate
    order = []
    state = seed or 1
    for number in range(int(rate * seconds)):
        state = (state * 6364136223846793005 + 1442695040888963407) % (1 << 64)
        order.append((int(number * gap), (state >> 33) % count))
    return order


class Lane:
    def __init__(self, port):
        self.socket = socket.create_connection(('127.0.0.1', port), timeout=60)
        self.socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.buffer = bytearray()
        self.waiting = deque()


def drive(port, frames, connections, seconds, schedule=None, seed=1, cpus=None, drain=60):
    if cpus:
        os.sched_setaffinity(0, cpus)
    lanes = [Lane(port) for _ in range(connections)]
    sockets = {lane.socket: lane for lane in lanes}
    done, replies = [], {}
    state = seed or 1
    upcoming = deque(schedule or ())
    used = time.process_time()
    began = time.monotonic_ns() + 20000000
    finish = began + int(seconds * 1000000000)

    def send(lane, index, due):
        sent = time.monotonic_ns()
        lane.socket.sendall(frames[index])
        lane.waiting.append((index, due if due is not None else sent, sent))

    def another(lane):
        nonlocal state
        state = (state * 6364136223846793005 + 1442695040888963407) % (1 << 64)
        send(lane, (state >> 33) % len(frames), None)

    if schedule is None:
        for lane in lanes:
            another(lane)
    while True:
        now = time.monotonic_ns()
        while upcoming and began + upcoming[0][0] <= now:
            offset, index = upcoming.popleft()
            send(min(lanes, key=lambda lane: len(lane.waiting)), index, began + offset)
        outstanding = any(lane.waiting for lane in lanes)
        if not upcoming and not outstanding and (schedule is not None or now >= finish):
            break
        if now > finish + drain * 1000000000:
            raise TimeoutError('%d requests had no reply %d s after the window' % (sum(len(lane.waiting) for lane in lanes), drain))
        pause = max(0, began + upcoming[0][0] - now) / 1e9 if upcoming else 1
        for ready in select.select(list(sockets), [], [], pause)[0]:
            lane = sockets[ready]
            data = ready.recv(1 << 20)
            if not data:
                raise EOFError('the server closed the connection')
            lane.buffer += data
            while lane.waiting:
                end = reply_end(lane.buffer, 0)
                if end < 0:
                    break
                index, due, sent = lane.waiting.popleft()
                at = time.monotonic_ns()
                raw = bytes(lane.buffer[:end])
                del lane.buffer[:end]
                done.append((index, due, sent, at))
                seen = replies.setdefault(index, {})
                seen[raw] = seen.get(raw, 0) + 1
                if schedule is None and at < finish:
                    another(lane)
    for lane in lanes:
        lane.socket.close()
    wall = (time.monotonic_ns() - began) / 1e9
    return dict(began=began, finish=finish, done=done, replies=replies, utilization_pct=100 * (time.process_time() - used) / wall)


def client_process(pipe, arguments):
    try:
        pipe.send(drive(**arguments))
    except (OSError, EOFError, ValueError, TimeoutError) as error:
        pipe.send(dict(error='%s: %s' % (type(error).__name__, error)))
    finally:
        pipe.close()


class Background:
    def __init__(self, **arguments):
        context = multiprocessing.get_context('fork')
        self.pipe, other = context.Pipe(False)
        self.process = context.Process(target=client_process, args=(other, arguments))
        self.process.start()
        other.close()

    def result(self, timeout):
        try:
            found = self.pipe.recv() if self.pipe.poll(timeout) else dict(error='the client did not finish within %d s' % timeout)
        except EOFError:
            found = dict(error='the client ended without a result')
        if 'error' in found:
            self.process.terminate()
        self.process.join(30)
        return found


def build_paced(folder):
    clang = shutil.which('clang')
    if clang is None:
        raise SystemExit('clang is needed to build %s' % PACED_SOURCE.name)
    target = Path(folder) / 'paced'
    done = subprocess.run([clang, *PACED_FLAGS, '-o', str(target), str(PACED_SOURCE)], capture_output=True, text=True, timeout=300)
    if done.returncode:
        raise SystemExit('building %s failed: %s' % (PACED_SOURCE.name, done.stderr[-500:]))
    return dict(binary=str(target), source_sha256=hashlib.sha256(PACED_SOURCE.read_bytes()).hexdigest(), flags=list(PACED_FLAGS))


def paced_start(binary, port, cpu, command, rate, connections, seconds, keys, out, seed, repetition):
    argv = [binary, '--port', port, '--threads', 1, '--connections', connections, '--cpus', cpu, '--rates', rate / connections, '--seconds', seconds,
            '--pipeline', 1, '--key-prefix', keys['prefix'], '--key-minimum', 0, '--key-maximum', keys['count'] - 1, '--data-size', keys['bytes'],
            '--command', command, '--seed', seed, '--repetition', repetition, '--limit', seconds + 60, '--late-share', 0.001, '--out', out]
    return subprocess.Popen([str(part) for part in argv], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)


def paced_result(process, out, timeout):
    try:
        stderr = process.communicate(timeout=timeout)[1]
    except subprocess.TimeoutExpired:
        process.kill()
        process.communicate()
        return dict(error='the open-loop client did not finish within %d s' % timeout)
    if not Path(out).is_file():
        return dict(error='the open-loop client exited with %d: %s' % (process.returncode, stderr[-300:]))
    return dict(json.loads(Path(out).read_text())['PACED']['phases'][0], client_exit=process.returncode)


def window_rows(found, start, end, kinds):
    rows = {}
    for index, due, sent, at in found['done']:
        if start <= due < end:
            rows.setdefault(kinds[index], []).append((due, sent, at))
    return rows


def window_summary(found, start, end, kinds):
    rows = window_rows(found, start, end, kinds)
    seconds = (end - start) / 1e9
    every = [row for part in rows.values() for row in part]
    answered = sum(1 for _, _, _, at in found['done'] if start <= at < end)
    late = sum(1 for due, sent, _ in every if sent - due > LATE_LIMIT_NS)
    shaped = {kind: dict(requests=len(part), latency_ms={name: value / 1e6 for name, value in percentiles([at - due for due, _, at in part]).items()})
              for kind, part in sorted(rows.items())}
    return dict(seconds=seconds, scheduled=len(every), scheduled_per_s=len(every) / seconds, answered_per_s=answered / seconds,
                latency_ms={name: value / 1e6 for name, value in percentiles([at - due for due, _, at in every]).items()},
                late_requests=late, client_utilization_pct=found['utilization_pct'],
                client_limited=found['utilization_pct'] >= CLIENT_LIMIT_PCT, by_kind=shaped)


def wrong_replies(found, judge, limit=5):
    wrong, examples = 0, []
    for index, seen in sorted(found['replies'].items()):
        for raw, count in seen.items():
            if not judge(index, raw):
                wrong += count
                if len(examples) < limit:
                    examples.append(dict(request=index, reply=repr(raw[:600])))
    return wrong, examples
