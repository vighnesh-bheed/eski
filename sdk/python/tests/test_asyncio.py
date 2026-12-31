import asyncio

import pytest
from contract import CASES, Cut, compare, connection, control, operation, resolve
from redis.exceptions import RedisError

import eski
import eski.asyncio


class Runner:
    def __init__(self, protocol):
        self.clients = {}
        self.saved = {}
        self.protocol = protocol

    async def close(self):
        for client in self.clients.values():
            await client.aclose()

    async def steps(self, steps):
        for step in steps:
            await self.step(step)

    async def step(self, step):
        if 'error' in step:
            with pytest.raises(RedisError) as caught:
                await self.perform(step)
            assert eski.error_code(caught.value) == step['error'], (step, repr(caught.value))
            return
        result = await self.perform(step)
        if 'expect' in step or 'save' in step:
            compare(step, result, self.saved)

    async def perform(self, step):
        kind = step['do']
        if kind == 'control':
            return await asyncio.to_thread(control, step['request'])
        if kind == 'sleep':
            return await asyncio.sleep(step['seconds'])
        if kind in ('open', 'admin'):
            client = (eski.asyncio.Eski if kind == 'open' else eski.asyncio.EskiAdmin)(**connection(step), protocol=self.protocol)
            self.clients[step['as']] = client
            return await client.ping()
        if kind == 'enter':
            async with eski.scope(**resolve(step['scope'], self.saved)):
                return await self.steps(step.get('steps', []))
        client = self.clients[step['on']]
        if kind == 'bind':
            self.clients[step['as']] = client.bind(**resolve(step['scope'], self.saved))
            return None
        if kind == 'command':
            return await client.execute_command(*step['args'])
        if kind in ('pipeline', 'transaction'):
            async with client.pipeline(transaction=kind == 'transaction') as pipe:
                for command in step['commands']:
                    pipe.execute_command(*command)
                return await pipe.execute(raise_on_error=False)
        if kind == 'watch':
            async with client.pipeline() as pipe:
                await pipe.watch(*step['keys'])
                for command in step['during']:
                    await client.execute_command(*command)
                pipe.multi()
                for command in step['commands']:
                    pipe.execute_command(*command)
                return await pipe.execute()
        if kind == 'interleave':
            return await asyncio.gather(*(self.interleave(client, scope, step) for scope in step['scopes']))
        found = operation(client, step, self.saved)()
        return [item async for item in found] if step['api'] == 'list_owners' else await found

    async def interleave(self, client, scope, step):
        with eski.scope(**scope):
            for turn in range(step['rounds']):
                mark = f"{scope['owner']}-{turn}"
                assert await client.set(f'k:{turn}', mark)
                assert await client.get(f'k:{turn}') == mark
                async with client.pipeline() as pipe:
                    assert await pipe.get(f'k:{turn}').dbsize().execute() == [mark, turn + 1 + step.get('shared_keys', 0)]


@pytest.mark.parametrize('protocol', (2, 3))
@pytest.mark.parametrize('case', CASES, ids=lambda case: case['name'].replace(' ', '-'))
async def test_case(case, protocol):
    runner = Runner(protocol)
    try:
        await runner.steps(case['steps'])
    finally:
        await runner.close()


@pytest.fixture
async def pooled():
    client = eski.asyncio.Eski(**connection({'login': 'pooled'}))
    yield client
    await client.aclose()


async def test_a_cancelled_call_leaves_no_reply_behind(pooled):
    alice, bob = pooled.bind(label='INTERNAL', owner='alice'), pooled.bind(label='INTERNAL', owner='bob')
    await alice.set('k', 'alice')
    await bob.set('k', 'bob')
    waiting = [asyncio.create_task(alice.blpop('never', timeout=5)) for _ in range(8)]
    await asyncio.sleep(0.1)
    for task in waiting:
        task.cancel()
    results = await asyncio.gather(*waiting, return_exceptions=True)
    assert all(isinstance(result, asyncio.CancelledError) for result in results)
    for _ in range(4):
        assert await asyncio.gather(*(client.get('k') for client in (alice, bob) * 8)) == ['alice', 'bob'] * 8


async def test_a_timeout_reports_an_unknown_outcome(pooled):
    client = eski.asyncio.Eski(**{**connection({'login': 'pooled'}), 'socket_timeout': 0.2})
    alice = client.bind(label='INTERNAL', owner='alice')
    with pytest.raises(eski.OperationTimeout) as caught:
        await alice.brpoplpush('never', 'other', timeout=2)
    assert caught.value.outcome_unknown
    assert await alice.get('k') is None
    await client.aclose()


async def test_a_task_keeps_the_scope_it_started_in(pooled):
    gate = asyncio.Event()

    async def later():
        await gate.wait()
        return await pooled.get('k')

    with eski.scope(label='INTERNAL', owner='alice'):
        await pooled.set('k', 'alice')
        task = asyncio.create_task(later())
    with eski.scope(label='INTERNAL', owner='bob'):
        gate.set()
        assert await task == 'alice'
        assert await pooled.get('k') is None


async def test_subscriptions_follow_the_owner(pooled):
    alice = eski.asyncio.Eski(**connection({'login': 'alice', 'mode': 'fixed', 'owner': 'alice'}))
    with eski.scope(owner='bob'):
        other = pooled.pubsub(ignore_subscribe_messages=True)
        await other.subscribe('news')
        await other.get_message(timeout=0.2)
    async with alice.pubsub(ignore_subscribe_messages=True) as own:
        await own.subscribe('news')
        await own.get_message(timeout=0.2)
        assert await alice.publish('news', 'for alice') == 1
        message = await own.get_message(timeout=2)
        assert message['data'] == 'for alice'
        assert await other.get_message(timeout=0.2) is None
    await other.aclose()
    with eski.scope(label='INTERNAL', owner='bob'), pytest.raises(eski.Unsupported):
        pooled.pubsub()
    await alice.aclose()


async def test_a_batch_whose_reply_is_lost_has_an_unknown_outcome():
    scope = {'label': 'INTERNAL', 'owner': 'alice'}
    settings = connection({'login': 'pooled'})
    with Cut(b'batch') as cut:
        async with eski.asyncio.Eski(**settings) as direct, eski.asyncio.Eski(**{**settings, 'port': cut.port}) as cutting:
            async with eski.scope(**scope):
                for transaction in (False, True):
                    await direct.set('batch', '0')
                    with pytest.raises(eski.ConnectionLost) as caught:
                        await cutting.pipeline(transaction=transaction).incr('batch').execute()
                    assert caught.value.outcome_unknown and await direct.get('batch') == '1'
                for name in ('pipeline_execute_command', 'immediate_execute_command'):
                    with pytest.raises(eski.CommandRefused):
                        result = getattr(direct.pipeline(), name)('AUTH', 'bob', 'x')
                        await result
