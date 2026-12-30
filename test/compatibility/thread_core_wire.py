import argparse
from contextlib import ExitStack
from pathlib import Path
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from wire_compare import Comparison, ServerError, encode
from socket_read_wire import align, ready_turn, replies, stopped
from support import Server, wait_for

OPTIONS = ('--debug-hash-seed', '919', '--maxmemory', '256mb', '--maxmemory-policy', 'allkeys-lfu',
           '--lfu-log-factor', '0', '--lfu-decay-time', '0')
BIG = bytes(range(256)) * 47
HUGE = bytes(range(256)) * 128
OBJECTS = (b'wire:set', b'wire:zset', b'wire:hash')
COUNTERS = (b'total_writes_processed', b'total_net_output_bytes', b'total_reads_processed',
            b'total_net_input_bytes', b'total_commands_processed')


def field(pair, side, section, name):
    client = pair.sockets[0][side]
    client.send('INFO', section)
    _, value = client.frame()
    for line in value.split(b'\r\n'):
        if line.partition(b':')[0] == name:
            return int(line.partition(b':')[2])
    raise AssertionError(f'INFO {section} has no {name!r}')


def stats(pair, side):
    client = pair.sockets[0][side]
    client.send('INFO', 'stats')
    wire, value = client.frame()
    rows = dict(line.split(b':', 1) for line in value.split(b'\r\n') if b':' in line)
    return len(wire), {name: int(rows[name]) for name in COUNTERS}


def outcome(client, expected):
    try:
        wire, value = client.frame()
    except (EOFError, ConnectionResetError, BrokenPipeError):
        return None
    if value != expected:
        raise AssertionError(f'reply differs from the stored value: {wire[:64]!r}')
    return wire


def outcomes(pair, index, expected):
    left, right = (outcome(client, expected) for client in pair.sockets[index])
    if left != right:
        raise AssertionError(f'connection {index}: the two servers ended differently')
    pair.rows += 1
    return left


def closed(pair, index):
    for client in pair.sockets[index]:
        try:
            client.frame()
        except (EOFError, ConnectionResetError, BrokenPipeError):
            continue
        raise AssertionError(f'connection {index} is still open')
    pair.rows += 1


def lone(turn, place, index, peer):
    return (('SET', f'wire:{turn}:{index}', turn), ('GET', f'wire:{turn}:{peer}'), ('SISMEMBER', 'wire:set', 'm'),
            ('HGET', 'wire:hash', 'f'), ('ZSCORE', 'wire:zset', 'm'), ('GET', 'wire:big'),
            ('SISMEMBER', 'wire:set', 'x'), ('ZSCORE', 'wire:zset', 'x'))[(turn + place) % 8]


def lone_turns(pair, sockets, first, turns):
    for turn in range(first, first + turns):
        batches = [(index, [lone(turn, place, index, sockets[place - 1])]) for place, index in enumerate(sockets)]
        ready_turn(pair, batches if turn % 2 else list(reversed(batches)))


def pipelined_turns(pair, sockets, turns):
    for turn in range(turns):
        batches = []
        for place, index in enumerate(sockets):
            peer = sockets[place - 1]
            commands = []
            for step in range(6):
                own = f'wire:pipe:{turn}:{index}:{step}'
                commands += [('SET', own, f'{turn}:{step}'), ('GET', own),
                             ('SET', f'wire:shared:{index}', f'{turn}:{step}'), ('GET', f'wire:shared:{peer}')]
            batches.append((index, commands))
        ready_turn(pair, batches if turn % 2 else list(reversed(batches)))


def observe(pair):
    keys = pair.call('KEYS', 'wire:*')
    cursor = b'0'
    seen = set()
    for _ in range(4096):
        cursor, page = pair.call('SCAN', cursor, 'MATCH', 'wire:*', 'COUNT', 3)
        seen.update(page)
        if cursor == b'0':
            break
    else:
        raise AssertionError('SCAN did not terminate')
    if seen != set(keys):
        raise AssertionError('incomplete SCAN')
    pair.batch([('OBJECT', 'FREQ', key) for key in keys if key not in OBJECTS])


def prepare(pair):
    for command in (('SADD', 'wire:set', 'm'), ('ZADD', 'wire:zset', '2.5', 'm'), ('HSET', 'wire:hash', 'f', 'v')):
        pair.call(*command)
        pair.call('PING')
    pair.call('SET', 'wire:big', BIG)
    pair.call('PING')
    pair.call('SET', 'wire:huge', HUGE)
    pair.call('PING')


def started_without_a_job(pair, workers):
    sockets = [pair.connect() for _ in range(6)]
    for index in sockets:
        pair.call('PING', connection=index)
    for turn in range(4):
        ready_turn(pair, [(index, [('SET', f'wire:start:{index}', turn)]) for index in sockets])
        ready_turn(pair, [(index, [('GET', f'wire:start:{index}')]) for index in sockets])
    if field(pair, 0, 'server', b'keyspace_threads_active') != 0:
        raise AssertionError('the server without workers reports an active worker')
    if field(pair, 1, 'server', b'keyspace_threads_active') != workers:
        raise AssertionError('lone commands on several ready sockets did not start the workers')
    for side in (0, 1):
        if field(pair, side, 'server', b'keyspace_jobs_submitted') != 0:
            raise AssertionError('a lone SET or GET became a worker job')
    return sockets


def counted(pair, sockets):
    align(pair, sockets)
    before = [stats(pair, side) for side in (0, 1)]
    received, sent, count = 0, 0, 0
    for turn in range(100, 112):
        batches = [(index, [lone(turn, place, index, sockets[place - 1])]) for place, index in enumerate(sockets)]
        with stopped(pair.servers):
            for index, commands in batches:
                for client in pair.sockets[index]:
                    client.send_many(commands)
        for index, commands in batches:
            for command in commands:
                left, right = (client.frame() for client in pair.sockets[index])
                if left[0] != right[0] or isinstance(left[1], ServerError):
                    raise AssertionError(f'{index} {command[:2]}: {left[0][:200]!r}, {right[0][:200]!r}')
                received += len(left[0])
                sent += len(encode(command))
                count += 1
                pair.rows += 1
    deltas = []
    for side in (0, 1):
        length, earlier = before[side]
        _, later = stats(pair, side)
        delta = {name: later[name] - earlier[name] for name in COUNTERS}
        delta[b'total_net_output_bytes'] -= length
        delta[b'total_writes_processed'] -= 1
        if delta[b'total_net_output_bytes'] != received:
            raise AssertionError(f'server {side} counted {delta} for {received} reply bytes')
        if delta[b'total_writes_processed'] != count:
            raise AssertionError(f'server {side} counted {delta} for {count} replies')
        if delta[b'total_net_input_bytes'] < sent:
            raise AssertionError(f'server {side} counted {delta} for {sent} request bytes')
        deltas.append(delta)
    if deltas[0] != deltas[1]:
        raise AssertionError(f'counters differ between the servers: {deltas}')
    pair.rows += len(COUNTERS)


def slow_reader(pair, fast):
    slow = pair.connect()
    pair.call('PING', connection=slow)
    rounds = 700
    for number in range(rounds):
        with stopped(pair.servers):
            for client in pair.sockets[slow]:
                client.send('GET', 'wire:big')
            for index in fast:
                for client in pair.sockets[index]:
                    client.send('GET', f'wire:start:{index}')
        for index in fast:
            replies(pair, index, [('GET', 'wire:start')])
    for number in range(rounds):
        left, right = (client.frame() for client in pair.sockets[slow])
        if left[0] != right[0] or left[1] != BIG:
            raise AssertionError(f'slow reader reply {number} lost, repeated or reordered bytes')
        pair.rows += 1
    pair.call('PING', connection=slow)


def closing_client(pair, fast):
    doomed = pair.connect()
    pair.call('PING', connection=doomed)
    for number in range(8):
        with stopped(pair.servers):
            for client in pair.sockets[doomed]:
                client.send('GET', 'wire:big')
            for index in fast:
                for client in pair.sockets[index]:
                    client.send('GET', f'wire:start:{index}')
        for index in fast:
            replies(pair, index, [('GET', 'wire:start')])
    with stopped(pair.servers):
        for client in pair.sockets[doomed]:
            client.send('GET', 'wire:big')
            client.close()
        for index in fast:
            for client in pair.sockets[index]:
                client.send('GET', f'wire:start:{index}')
    for index in fast:
        replies(pair, index, [('GET', 'wire:start')])
    lone_turns(pair, fast, 200, 4)
    wait_for(lambda: field(pair, 0, 'clients', b'connected_clients') == field(pair, 1, 'clients', b'connected_clients'),
             label='equal client counts after a client closed inside a reply')


def killed_client(pair, fast):
    victim, killer = pair.connect(), pair.connect()
    pair.call('PING', connection=killer)
    client_id = pair.call('CLIENT', 'ID', connection=victim)
    align(pair, [fast[0], victim, killer])
    with stopped(pair.servers):
        for client in pair.sockets[fast[0]]:
            client.send('GET', 'wire:big')
        for client in pair.sockets[victim]:
            client.send('GET', 'wire:big')
        for client in pair.sockets[killer]:
            client.send('CLIENT', 'KILL', 'ID', client_id)
    replies(pair, fast[0], [('GET', 'wire:big')])
    replies(pair, killer, [('CLIENT', 'KILL')])
    outcomes(pair, victim, BIG)
    closed(pair, victim)
    lone_turns(pair, fast, 300, 2)


def limited_output(pair, fast):
    first, second = pair.connect(), pair.connect()
    for index in (first, second):
        pair.call('PING', connection=index)
    pair.call('CONFIG', 'SET', 'client-output-buffer-limit', 'normal 1024 0 0')
    align(pair, [first, second, *fast])
    with stopped(pair.servers):
        for index in (first, second):
            for client in pair.sockets[index]:
                client.send('GET', 'wire:huge')
        for index in fast:
            for client in pair.sockets[index]:
                client.send('GET', f'wire:start:{index}')
    for index in fast:
        replies(pair, index, [('GET', 'wire:start')])
    for index in (first, second):
        if outcomes(pair, index, HUGE) is not None:
            raise AssertionError('a reply above the output limit was delivered')
    pair.call('CONFIG', 'SET', 'client-output-buffer-limit', 'normal 0 0 0')
    lone_turns(pair, fast, 400, 2)


def saving(pair, fast, workers):
    saver = pair.connect()
    pair.call('PING', connection=saver)
    align(pair, [*fast[:2], saver])
    with stopped(pair.servers):
        for index in fast[:2]:
            for client in pair.sockets[index]:
                client.send('GET', 'wire:big')
        for client in pair.sockets[saver]:
            client.send('BGSAVE')
    for index in fast[:2]:
        replies(pair, index, [('GET', 'wire:big')])
    replies(pair, saver, [('BGSAVE',)])
    for side in (0, 1):
        wait_for(lambda: field(pair, side, 'persistence', b'rdb_bgsave_in_progress') == 0, label='background save')
    lone_turns(pair, fast, 500, 4)
    if field(pair, 1, 'server', b'keyspace_threads_active') != workers:
        raise AssertionError('the workers did not come back after the background save')


def sat_out(pair):
    first, second, third = pair.connect(), pair.connect(), pair.connect()
    for index in (first, second, third):
        pair.call('PING', connection=index)
    pair.call('PING')
    with stopped(pair.servers):
        for index in (second, third):
            for client in pair.sockets[index]:
                client.send('PING')
    replies(pair, second, [('PING',)])
    replies(pair, third, [('PING',)])
    pair.call('PING')
    turn = ((third, b'c'), (second, b'b'), (first, b'a'))
    with stopped(pair.servers):
        for index, name in turn:
            for client in pair.sockets[index]:
                client.send_many([('GET', 'wire:sat'), ('SET', 'wire:sat', name)])
    seen = ({}, {})
    for index, _ in turn:
        for side, client in enumerate(pair.sockets[index]):
            _, value = client.frame()
            _, stored = client.frame()
            if stored != 'OK':
                raise AssertionError(f'connection {index}: SET answered {stored!r}')
            seen[side][index] = value
    if seen[0] != {third: None, second: b'c', first: b'b'}:
        raise AssertionError(f'workers off did not serve in arrival order: {seen[0]}')
    if seen[1] != {first: None, second: b'a', third: b'b'}:
        raise AssertionError(f'workers on did not serve the connection that sat out a pass first: {seen[1]}')
    pair.rows += 1


def shutting_down(pair, fast):
    closer = pair.connect()
    pair.call('PING', connection=closer)
    align(pair, [*fast[:2], closer])
    with stopped(pair.servers):
        for index in fast[:2]:
            for client in pair.sockets[index]:
                client.send('GET', 'wire:big')
        for client in pair.sockets[closer]:
            client.send('SHUTDOWN', 'NOSAVE')
    for index in fast[:2]:
        outcomes(pair, index, BIG)
        closed(pair, index)
    closed(pair, closer)
    for server in pair.servers:
        if server.process.wait(timeout=10) != 0:
            raise AssertionError('SHUTDOWN did not end in a clean exit')


def exercise(pair, workers):
    sockets = started_without_a_job(pair, workers)
    prepare(pair)
    lone_turns(pair, sockets, 0, 24)
    wide = sockets + [pair.connect() for _ in range(12)]
    for index in wide[len(sockets):]:
        pair.call('PING', connection=index)
    lone_turns(pair, wide, 40, 8)
    observe(pair)
    pipelined_turns(pair, sockets[:4], 6)
    observe(pair)
    for index in sockets[:4]:
        for _ in range(17):
            pair.call('PING', connection=index)
    lone_turns(pair, sockets, 60, 8)
    counted(pair, sockets)
    fast = sockets[:3]
    slow_reader(pair, fast)
    closing_client(pair, fast)
    killed_client(pair, fast)
    limited_output(pair, fast)
    saving(pair, fast, workers)
    observe(pair)
    sat_out(pair)
    shutting_down(pair, fast)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--server', type=Path, required=True)
    parser.add_argument('--workers', type=int, nargs='*', default=[1, 2, 3])
    args = parser.parse_args()
    for workers in args.workers:
        with ExitStack() as stack:
            servers = [stack.enter_context(Server(args.server, workers=0, arguments=('--keyspace-threads', str(count), *OPTIONS)))
                       for count in (0, workers)]
            pair = Comparison(*servers)
            pair.connect()
            exercise(pair, workers)
            print(f'workers off against {workers} worker(s): {pair.rows} byte-identical replies', flush=True)


if __name__ == '__main__':
    main()
