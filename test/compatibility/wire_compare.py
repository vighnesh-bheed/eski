import argparse
from contextlib import ExitStack
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/threading'))
from support import Client, Server, ServerError, encode

COLLECTOR_TIMING = ('total_cycles', 'bytes_collected', 'total_ms_run', 'average_cycle_time_ms', 'last_run_time_ms')


def collector(pair, *command):
    rows = []
    for client in pair.sockets[0]:
        client.send(*command)
        _, info = client.frame()
        data = {(k.decode() if isinstance(k, bytes) else k): v for k, v in zip(info[::2], info[1::2])}
        stats = data.get('gc_stats') or []
        rows.append({(k.decode() if isinstance(k, bytes) else k): v for k, v in zip(stats[::2], stats[1::2])})
    kept = [{k: v for k, v in row.items() if k not in COLLECTOR_TIMING} for row in rows]
    if not rows[0] or kept[0] != kept[1]:
        raise AssertionError(f'collector fields differ outside {COLLECTOR_TIMING}: {kept[0]} != {kept[1]}')
    for row in rows:
        if float(row['total_cycles']) < 1 or float(row['bytes_collected']) <= 0:
            raise AssertionError(f'a collector pass did not finish and reclaim: {rows}')
    return rows


class WireClient(Client):
    def frame(self):
        self.wire = bytearray()
        value = self.read()
        return bytes(self.wire), value

    def take(self, length):
        data = super().take(length)
        self.wire.extend(data)
        return data


class Comparison:
    def __init__(self, before, after):
        self.servers = before, after
        self.sockets = []
        self.rows = 0

    def connect(self):
        pair = []
        for server in self.servers:
            client = WireClient(server.port)
            server.clients.append(client)
            pair.append(client)
        self.sockets.append(pair)
        return len(self.sockets) - 1

    def batch(self, commands, connection=0, allow_errors=False, fragments=()):
        clients = self.sockets[connection]
        request = b''.join(encode(cmd) for cmd in commands)
        for client in clients:
            offset = 0
            for length in fragments:
                client.socket.sendall(request[offset:offset + length])
                offset += length
            client.socket.sendall(request[offset:])
        values = []
        for cmd in commands:
            left, value = clients[0].frame()
            right, _ = clients[1].frame()
            if left != right:
                raise AssertionError(f'row {self.rows}, {cmd[:2]!r}: {left[:256]!r} != {right[:256]!r}')
            if isinstance(value, ServerError) and not allow_errors:
                raise AssertionError(f'unexpected reference error for {cmd[:2]!r}: {value}')
            self.rows += 1
            values.append(value)
        return values

    def call(self, *cmd, **kwargs):
        return self.batch([cmd], **kwargs)[0]


def run(scenarios):
    parser = argparse.ArgumentParser()
    parser.add_argument('baseline', type=Path)
    parser.add_argument('candidate', type=Path)
    args = parser.parse_args()
    for name, options, check in scenarios:
        with ExitStack() as stack:
            servers = [stack.enter_context(Server(binary, workers=0, arguments=options))
                       for binary in (args.baseline, args.candidate)]
            pair = Comparison(*servers)
            pair.connect()
            check(pair)
            if not pair.rows:
                raise AssertionError('empty comparison')
            print(f'{name}: {pair.rows} byte-identical replies', flush=True)
