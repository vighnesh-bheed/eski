import json
from pathlib import Path

import pytest
from conftest import control, identity, operate
from mcp import Client

from eski_mcp import Settings, build

STORY = Path(__file__).parents[3] / 'examples/memory/story.json'


async def use(client, tool, /, **arguments):
    result = await client.call_tool(tool, arguments)
    assert not result.is_error, result.content
    return result.structured_content


@pytest.mark.skipif(not STORY.is_file(), reason='the example is not next to the tests')
async def test_the_memory_example_through_an_agent(tmp_path):
    scenes = json.loads(STORY.read_text())['scenes']
    steps = [step for scene in scenes for outer in scene['steps'] for step in (outer, *outer.get('steps', ()))]
    ticket, policy = (step['with']['value'] for step in steps if step.get('api') == 'documents.put')
    many = next(step for step in steps if step['do'] == 'fill')
    knowledge = tmp_path / 'policy.json'
    knowledge.write_text(json.dumps([{'id': 'policy', **policy}]))
    operate('retract', '--label', 'INTERNAL', '--trust', 'VETTED', 'refunds')
    operate('publish', '--label', 'INTERNAL', '--trust', 'VETTED', knowledge)
    question = {'query': 'refund lamp', 'embedding': [1.0, 0.0]}
    settings = {'DIMENSIONS': 2}
    async with Client(build(Settings.from_environment(identity('alice', **settings)))) as alice, \
            Client(build(Settings.from_environment(identity('bob', **settings)))) as bob:
        stored = await use(alice, 'remember', **ticket)

        async def seen():
            return [await use(alice, name, **question, mode=mode) for name in ('search_memories', 'search_knowledge')
                    for mode in ('hybrid', 'text', 'semantic')]
        before = await seen()
        assert [hit['id'] for hit in before[0]['hits']] == [stored['id']]
        assert before[3]['hits'][0]['id'] == 'policy' and before[3]['hits'][0]['vetted']
        assert (await use(alice, 'search_memories', **question, vetted_only=True))['hits'] == []
        for number in range(1, many['count'] + 1):
            await use(bob, 'remember', **{**many['value'], 'text': many['value']['text'].replace('{n}', str(number))})
        assert (await use(bob, 'search_memories', **question, mode='text', count=1))['total'] == many['count']
        assert await seen() == before
        assert operate('forget', 'alice', '--confirm', 'alice', login='operator')['keys'] == 1
        control('restart')
        assert (await use(alice, 'search_memories', **question))['hits'] == []
        assert (await use(alice, 'search_knowledge', **question)) == before[3]
        assert (await use(bob, 'search_memories', **question, mode='text', count=1))['total'] == many['count']
