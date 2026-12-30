from contextlib import contextmanager
import os
from pathlib import Path
import signal
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from wire_compare import ServerError, encode, run

HOLD = 16


@contextmanager
def stopped(servers):
    paused = []
    try:
        for server in servers:
            pid = server.process.pid
            os.kill(pid, signal.SIGSTOP)
            paused.append(pid)
            child, state = os.waitpid(pid, os.WUNTRACED)
            if child != pid or not os.WIFSTOPPED(state):
                raise AssertionError(f'server did not stop at barrier: {child}, {state}')
        yield
    finally:
        for pid in paused:
            os.kill(pid, signal.SIGCONT)


def replies(pair, index, commands):
    for cmd in commands:
        a, b = (client.frame() for client in pair.sockets[index])
        if a[0] != b[0] or isinstance(a[1], ServerError):
            raise AssertionError(f'{index} {cmd[:2]}: {a[0][:200]!r}, {b[0][:200]!r}')
        pair.rows += 1


def align(pair, indexes):
    for index in indexes:
        pair.call('PING', connection=index)
    pair.call('PING')


def ready_turn(pair, batches, aligned=True):
    if aligned:
        align(pair, [index for index, _ in batches])
    with stopped(pair.servers):
        for index, commands in batches:
            for client in pair.sockets[index]:
                client.send_many(commands)
    for index, commands in batches:
        replies(pair, index, commands)


def release(pair, indexes):
    for index in indexes:
        for _ in range(HOLD):
            pair.call('PING', connection=index)


def single(tag, number, index, peer):
    return (('SET', f'wire:{tag}:{index}', number), ('GET', f'wire:{tag}:{peer}'), ('SISMEMBER', 'wire:set', 'm'),
            ('HGET', 'wire:hash', 'f'), ('ZSCORE', 'wire:zset', 'm'))[(number + index) % 5]


def mixed_turn(pair, sockets, tag, number, pipelined=(), own=False):
    batches = []
    for place, index in enumerate(sockets):
        if index in pipelined:
            key = f'wire:{tag}:burst:{index}'
            commands = [('SET', key, number), ('GET', key), ('HGET', 'wire:hash', 'f')]
        else:
            commands = [single(tag, number, index, index if own else sockets[place - 1])]
        batches.append((index, commands))
    if own:
        pair.call('PING')
    ready_turn(pair, batches if number % 2 else list(reversed(batches)), aligned=not own)


def pipelined_turns(pair, sockets, turns):
    for turn in range(turns):
        batches = []
        for place, index in enumerate(sockets):
            peer = sockets[place - 1]
            commands = []
            for step in range(4 if place < 3 else 2):
                own = f'wire:pipe:{turn}:{index}:{step}'
                commands += [('SET', own, f'{turn}:{step}'), ('GET', own),
                             ('SET', f'wire:pipe:shared:{index}', turn), ('GET', f'wire:pipe:shared:{peer}')]
            batches.append((index, commands))
        ready_turn(pair, batches if turn % 2 else list(reversed(batches)))


def observe(pair, ordered=True):
    if not ordered:
        for client in pair.sockets[0]:
            client.send('KEYS', 'wire:*')
        names = [client.frame()[1] for client in pair.sockets[0]]
        if len(names[0]) != len(set(names[0])) or sorted(names[0]) != sorted(names[1]):
            raise AssertionError('key sets differ')
        for client, keys in zip(pair.sockets[0], names):
            cursor = b'0'
            seen = set()
            for _ in range(4096):
                client.send('SCAN', cursor, 'MATCH', 'wire:*', 'COUNT', 3)
                cursor, page = client.frame()[1]
                seen.update(page)
                if cursor == b'0':
                    break
            else:
                raise AssertionError('SCAN did not terminate')
            if seen != set(keys):
                raise AssertionError('incomplete SCAN')
        pair.rows += 2
        return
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
    pair.batch([('OBJECT', 'FREQ', key) for key in keys])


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


def exercise(pair, ordered=True):
    sockets = [pair.connect() for _ in range(6)]
    for index in sockets:
        pair.call('PING', connection=index)
    ready_turn(pair, [(index, [('PING',)]) for index in sockets])
    for client in pair.sockets[0]:
        client.send('INFO', 'server')
        _, info = client.frame()
        if b'keyspace_threads_active:0' not in info.split(b'\r\n'):
            raise AssertionError('control-only traffic started a worker')
    pair.batch([('SET', f'warm:{i}', i) for i in range(32)])
    pair.call('DBSIZE')
    pair.call('SADD', 'wire:set', 'm')
    pair.call('HSET', 'wire:hash', 'f', 'v')
    pair.call('ZADD', 'wire:zset', '2.5', 'm')
    for turn in range(20):
        batches = []
        for index in sockets:
            key = f'wire:{turn}:{index}'
            commands = [('SET', key, key), ('GET', key), ('SISMEMBER', 'wire:set', 'm'),
                        ('HGET', 'wire:hash', 'f'), ('ZSCORE', 'wire:zset', 'm')]
            batches.append((index, commands))
        ready_turn(pair, batches if turn % 2 else list(reversed(batches)), aligned=turn > 0)
    observe(pair, ordered)
    release(pair, sockets)
    for number in range(6):
        mixed_turn(pair, sockets, 'one', number)
    for number in range(6):
        mixed_turn(pair, sockets, 'beside', number, pipelined=(sockets[2],))
    for number in range(HOLD + 2):
        mixed_turn(pair, sockets, 'back', number)
    mixed_turn(pair, sockets, 'held', 0, pipelined=(sockets[2],))
    for number in range(HOLD + 2):
        mixed_turn(pair, sockets, 'own', number, own=True)
    observe(pair, ordered)
    ready_turn(pair, [(sockets[0], [('GET', 'wire:0:1')] * 16), (sockets[1], [('GET', 'wire:0:2')] * 17),
                      (sockets[3], [('SET', 'wire:burst', 'v'), ('GET', 'wire:burst')]),
                      (sockets[4], [('GET', 'wire:burst')])])
    for number in range(3):
        mixed_turn(pair, sockets, 'after', number)
    observe(pair, ordered)
    release(pair, sockets)
    index = sockets[0]
    command = ('SET', b'wire:fragment\x00', b'v' * 23)
    request = encode(command)
    for client in pair.sockets[index]:
        client.socket.sendall(request[:-3])
    pair.call('PING', connection=sockets[1])
    for client in pair.sockets[index]:
        client.socket.sendall(request[-3:])
    replies(pair, index, [command])
    ready_turn(pair, [(sockets[0], [('GET', 'wire:0:1'), ('CONFIG', 'SET', 'lfu-log-factor', 1)]),
                      (sockets[1], [('GET', 'wire:0:2')] * 8)])
    pair.call('HELLO', 3, connection=sockets[2])
    ready_turn(pair, [(sockets[2], [('GET', 'wire:absent'), ('HGET', 'wire:hash', 'f')]),
                      (sockets[3], [('SET', 'wire:large', b'v' * 17000), ('GET', 'wire:large')])])
    release(pair, sockets[2:4])
    ready_turn(pair, [(sockets[2], [('MULTI',), ('GET', 'wire:0:1'), ('EXEC',)]),
                      (sockets[3], [('GET', 'wire:0:2')])])
    ready_turn(pair, [(sockets[4], [('MULTI',), ('GET', 'wire:0:1'), ('EXEC',)]),
                      (sockets[5], [('GET', 'wire:0:2')])])
    release(pair, sockets[:1])
    victim = sockets[-1]
    client_id = pair.call('CLIENT', 'ID', connection=victim)
    align(pair, [index, victim])
    with stopped(pair.servers):
        for client in pair.sockets[index]:
            client.send('CLIENT', 'KILL', 'ID', client_id)
        for client in pair.sockets[victim]:
            client.send('SET', 'wire:killed', 'late')
    replies(pair, index, [('CLIENT', 'KILL')])
    pair.call('GET', 'wire:killed')
    replacement = pair.connect()
    pair.call('SET', 'wire:replacement', 'new', connection=replacement)
    observe(pair, ordered)
    pipelined_turns(pair, sockets[:4], 8)
    observe(pair, ordered)
    ready_turn(pair, [(sockets[0], [('GETRANGE', 'wire:pipe:shared:%d' % sockets[1], 0, -1), ('SET', 'wire:pipe:late', 'a'),
                                    ('GET', 'wire:pipe:late')]),
                      (sockets[1], [('SET', 'wire:pipe:late', 'b'), ('GET', 'wire:pipe:late')] * 4)])
    pipelined_turns(pair, sockets[1:4], 2)
    observe(pair, ordered)
    compare_counters(pair, ())


if __name__ == '__main__':
    run([(f'ordered socket I/O with {workers} worker', ('--keyspace-threads', str(workers), '--debug-hash-seed', '919',
          '--maxmemory', '256mb', '--maxmemory-policy', 'allkeys-lfu', '--lfu-log-factor', '3',
          '--lfu-decay-time', '0'), (lambda pair, ordered=workers == 0: exercise(pair, ordered))) for workers in (0, 1, 2, 3)])
