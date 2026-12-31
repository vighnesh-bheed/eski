import json
import math
import os
import socket
import threading
from pathlib import Path

from redis.exceptions import RedisError

import eski

SETTINGS = json.loads(Path(os.environ['ESKI_CONTRACT']).read_text()) if 'ESKI_CONTRACT' in os.environ else None
CASES = json.loads((Path(SETTINGS['contract']) / 'cases.json').read_text())['cases'] if SETTINGS else []


def control(request):
    with socket.create_connection(('127.0.0.1', SETTINGS['control_port']), timeout=60) as wire:
        wire.sendall(request.encode() + b'\n')
        answer = wire.makefile().readline().strip()
    assert answer == 'ok', answer


class Cut:
    def __init__(self, marker):
        self.marker = marker
        self.listener = socket.create_server(('127.0.0.1', 0))
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self.accept, daemon=True).start()

    def __enter__(self):
        return self

    def __exit__(self, *ignored):
        self.listener.close()

    def accept(self):
        while True:
            try:
                client, _ = self.listener.accept()
            except OSError:
                return
            threading.Thread(target=self.relay, args=(client,), daemon=True).start()

    def relay(self, client):
        with client, socket.create_connection(('127.0.0.1', SETTINGS['port'])) as server:
            while request := client.recv(65536):
                server.sendall(request)
                reply = server.recv(65536)
                if self.marker in request:
                    return
                client.sendall(reply)


def connection(step):
    port = f"{step['server']}_port" if 'server' in step else 'port'
    options = {'host': SETTINGS['host'], 'port': SETTINGS[port],
               'decode_responses': True, 'socket_timeout': 10}
    if step.get('login'):
        options.update(username=step['login'], password=step.get('password', SETTINGS['logins'][step['login']]))
    if step.get('mode') == 'fixed':
        options['fixed_owner'] = step['owner']
    if step.get('mode') == 'ordinary':
        options['ordinary'] = True
    return options


def resolve(value, saved):
    if isinstance(value, dict):
        if set(value) == {'$'}:
            return saved[value['$']]
        if set(value) == {'$token'}:
            return SETTINGS['tokens'][value['$token']]['token']
        return {key: resolve(item, saved) for key, item in value.items()}
    return [resolve(item, saved) for item in value] if isinstance(value, list) else value


def plain(value):
    if isinstance(value, bytes):
        return value.decode()
    if isinstance(value, RedisError):
        return {'$error': eski.error_code(value)}
    if hasattr(value, '__dataclass_fields__'):
        return {name: plain(getattr(value, name)) for name in value.__dataclass_fields__}
    if isinstance(value, dict):
        return {plain(key): plain(item) for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [plain(item) for item in value]
    return value


def matches(expected, actual):
    if isinstance(expected, dict) and isinstance(actual, dict):
        return all(key in actual and matches(item, actual[key]) for key, item in expected.items())
    if isinstance(expected, list) and isinstance(actual, list):
        return len(expected) == len(actual) and all(map(matches, expected, actual))
    if expected in ('OK', 'PONG') and actual is True:
        return True
    if isinstance(expected, bool) or isinstance(actual, bool):
        return expected is actual
    if isinstance(expected, float) and isinstance(actual, (int, float)):
        return math.isclose(expected, actual, rel_tol=1e-5, abs_tol=1e-6)
    return type(expected) is type(actual) and expected == actual


def compare(step, actual, saved):
    actual = plain(actual)
    if 'save' in step:
        saved[step['save']] = actual
    if 'expect' not in step:
        return
    expected = resolve(step['expect'], saved)
    if step.get('with', {}).get('order') == 'any' and isinstance(expected, list):
        actual = sorted(actual)
    elif step.get('with', {}).get('order') == 'any':
        expected = {**expected, 'hits': sorted(expected['hits'], key=lambda hit: hit['key'])}
        actual = {**actual, 'hits': sorted(actual['hits'], key=lambda hit: hit['key'])}
    assert matches(expected, actual), f'{step}\nexpected {expected!r}\nactual   {actual!r}'


def operation(client, step, saved):
    given = resolve(step.get('with', {}), saved)
    given.pop('order', None)
    api = step['api']
    if api == 'documents.put':
        return lambda: client.documents.put(given['key'], given['value'])
    if api in ('documents.get', 'documents.delete'):
        return lambda: getattr(client.documents, api[10:])(given['key'])
    if api == 'vectors.add':
        return lambda: client.vectors.add(given['set'], given['id'], given['vector'], attributes=given.get('attributes'))
    if api == 'vectors.similar':
        return lambda: client.vectors.similar(given['set'], given['vector'], count=given['count'], filter=given.get('filter'))
    if api == 'vectors.remove':
        return lambda: client.vectors.remove(given['set'], given['id'])
    if api == 'vectors.count':
        return lambda: client.vectors.count(given['set'])
    if api.startswith('contexts.'):
        return lambda: getattr(client.contexts, api[9:])(*given.values())
    if api.startswith('index.'):
        index = client.index(given.pop('index'))
        if api == 'index.create':
            return lambda: index.create(given['prefix'], [eski.Field(**item) for item in given['fields']])
        order = {'index.text': ('text',), 'index.nearest': ('field', 'vector'), 'index.hybrid': ('text', 'field', 'vector')}[api]
        first = [given.pop(name) for name in order]
        return lambda: getattr(index, api[6:])(*first, **given)
    if api == 'set_owner_quota':
        return lambda: client.set_owner_quota(given['owner'], given['bytes'])
    return lambda: getattr(client, api)(*given.values())
