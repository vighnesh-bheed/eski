import json
import os
import socket
import subprocess
import sys
from pathlib import Path

import pytest

SETTINGS = json.loads(Path(os.environ['ESKI_CONTRACT']).read_text()) if 'ESKI_CONTRACT' in os.environ else None


def pytest_configure(config):
    if SETTINGS is None:
        raise pytest.UsageError('run the tests through sdk/contract/harness.py')


def control(request):
    with socket.create_connection(('127.0.0.1', SETTINGS['control_port']), timeout=30) as channel:
        channel.sendall(request.encode() + b'\n')
        assert channel.makefile().readline() == 'ok\n', request


def store(login, prefix='ESKI_MCP_', **changes):
    values = {'HOST': SETTINGS['host'], 'PORT': SETTINGS['port'], 'USERNAME': login, 'PASSWORD': SETTINGS['logins'][login], **changes}
    return {prefix + name: str(value) for name, value in values.items() if value is not None}


def identity(owner, **changes):
    return store(f'agent-{owner}', **{'OWNER': owner, 'LABEL': 'INTERNAL', 'VETTED': 'VETTED', 'DIMENSIONS': 2, **changes})


def operate(*words, login='curator', status=0, environment=None):
    given = {**os.environ, **(store(login, 'ESKI_OPERATOR_') if environment is None else environment)}
    command = [sys.executable, '-m', 'eski_mcp.operator', *map(str, words)]
    done = subprocess.run(command, env=given, capture_output=True, text=True, timeout=30)
    assert done.returncode == status, done.stderr
    assert SETTINGS['logins'][login] not in done.stdout + done.stderr
    return json.loads(done.stdout) if status == 0 else done.stderr


@pytest.fixture(autouse=True)
def prepared(tmp_path):
    control('reset')
    operate('setup', '--label', 'PUBLIC', '--trust', 'VETTED', '--dimensions', 2)
    knowledge = tmp_path / 'knowledge.json'
    knowledge.write_text(json.dumps([
        {'id': 'refunds', 'text': 'Refund policy: thirty days with a receipt', 'embedding': [0.9, 0.1]},
        {'id': 'shipping', 'text': 'Shipping policy: two working days', 'embedding': [0.0, 1.0]}]))
    assert operate('publish', '--label', 'INTERNAL', '--trust', 'VETTED', knowledge) == {'published': 2}
