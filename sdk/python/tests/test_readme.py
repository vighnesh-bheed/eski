import ast
import asyncio
import inspect
import re
from pathlib import Path

import contract
import pytest

import eski
import eski.asyncio

README = Path(__file__).parents[1] / 'README.md'


@pytest.mark.skipif(not README.is_file(), reason='the README is not next to the tests')
def test_the_examples_of_the_readme_run(connect, capsys):
    settings = contract.SETTINGS
    blocks = re.findall(r'```python\n(.*?)```', README.read_text(), re.S)
    assert len(blocks) == 6
    names = {'curator': connect('curator')}

    async def run():
        for block in blocks:
            login = re.search(r'username="(\w+)"', block)
            if login:
                names['password'] = settings['logins'][{'app': 'pooled'}.get(login[1], login[1])]
            source = block.replace('"127.0.0.1", 6399', f'"{settings["host"]}", {settings["port"]}').replace('"app"', '"pooled"')
            if 'eski.asyncio' in block:
                opened = eski.asyncio.Eski(settings['host'], settings['port'], username='pooled', password=settings['logins']['pooled'])
                source = source.replace('from eski.asyncio import Eski\n', '')
                names['db'] = opened
            outcome = eval(compile(source, 'README.md', 'exec', ast.PyCF_ALLOW_TOP_LEVEL_AWAIT), names)
            if inspect.isawaitable(outcome):
                await outcome
        await opened.aclose()
    asyncio.run(run())
    shown = capsys.readouterr().out
    assert 'mem:1' in shown and 'refund ticket for a lamp' in shown and 'Forgotten(' in shown
