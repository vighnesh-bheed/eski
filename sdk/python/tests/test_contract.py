import time
from concurrent.futures import ThreadPoolExecutor

import pytest
from contract import CASES, compare, connection, control, matches, operation, plain, resolve
from redis.exceptions import RedisError

import eski


class Runner:
    def __init__(self):
        self.clients = {}
        self.saved = {}

    def close(self):
        for client in self.clients.values():
            client.close()

    def steps(self, steps):
        for step in steps:
            self.step(step)

    def step(self, step):
        if 'error' in step:
            with pytest.raises(RedisError) as caught:
                self.perform(step)
            assert eski.error_code(caught.value) == step['error'], (step, repr(caught.value))
            return
        result = self.perform(step)
        if 'expect' in step or 'save' in step:
            compare(step, result, self.saved)

    def perform(self, step):
        kind = step['do']
        if kind == 'control':
            return control(step['request'])
        if kind == 'sleep':
            return time.sleep(step['seconds'])
        if kind == 'open':
            client = eski.Eski(**connection(step))
            self.clients[step['as']] = client
            return client.ping()
        if kind == 'admin':
            client = eski.EskiAdmin(**connection(step))
            self.clients[step['as']] = client
            return client.ping()
        if kind == 'enter':
            with eski.scope(**resolve(step['scope'], self.saved)):
                return self.steps(step.get('steps', []))
        client = self.clients[step['on']]
        if kind == 'bind':
            self.clients[step['as']] = client.bind(**resolve(step['scope'], self.saved))
            return None
        if kind == 'command':
            return client.execute_command(*step['args'])
        if kind in ('pipeline', 'transaction'):
            pipe = client.pipeline(transaction=kind == 'transaction')
            for command in step['commands']:
                pipe.execute_command(*command)
            return pipe.execute(raise_on_error=False)
        if kind == 'watch':
            with client.pipeline() as pipe:
                pipe.watch(*step['keys'])
                for command in step['during']:
                    client.execute_command(*command)
                pipe.multi()
                for command in step['commands']:
                    pipe.execute_command(*command)
                return pipe.execute()
        if kind == 'interleave':
            return self.interleave(client, step)
        found = operation(client, step, self.saved)()
        return list(found) if step['api'] == 'list_owners' else found

    def interleave(self, client, step):
        def work(position, scope):
            with eski.scope(**scope):
                for turn in range(step['rounds']):
                    mark = f"{scope['owner']}-{turn}"
                    assert client.set(f'k:{turn}', mark)
                    assert client.get(f'k:{turn}') == mark
                    with client.pipeline() as pipe:
                        assert pipe.get(f'k:{turn}').dbsize().execute() == [mark, turn + 1 + step.get('shared_keys', 0)]
        with ThreadPoolExecutor(8) as pool:
            for job in [pool.submit(work, *item) for item in enumerate(step['scopes'])]:
                job.result()


@pytest.mark.parametrize('protocol', (2, 3))
@pytest.mark.parametrize('case', CASES, ids=lambda case: case['name'].replace(' ', '-'))
def test_case(case, protocol, monkeypatch):
    original = connection
    monkeypatch.setitem(globals(), 'connection', lambda step: {**original(step), 'protocol': protocol})
    runner = Runner()
    try:
        runner.steps(case['steps'])
    finally:
        runner.close()


def test_matching_is_strict():
    assert not matches(1, True) and not matches('1', 1) and not matches([1], [1, 2]) and matches({'a': 1}, plain({'a': 1, 'b': 2}))
