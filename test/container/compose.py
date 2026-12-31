import argparse
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'sdk/contract'))
from wire import ReplyError, Wire


def run(*words, environment=None, status=0):
    done = subprocess.run(list(map(str, words)), env=environment, capture_output=True, text=True, timeout=150)
    if status is not None and done.returncode != status:
        raise SystemExit(f'{" ".join(map(str, words))} ended with {done.returncode}\n{done.stdout}{done.stderr}')
    return done.stdout.strip()


def free_port():
    with socket.socket() as probe:
        probe.bind(('127.0.0.1', 0))
        return probe.getsockname()[1]


def refused(action, text):
    try:
        reply = action()
    except ReplyError as error:
        assert text in str(error), error
        return
    raise AssertionError(f'expected {text}, got {reply!r}')


class Setup:
    def __init__(self, image, work, scoped):
        self.private = Path(work) / 'private'
        self.scoped = scoped
        self.port = free_port()
        self.environment = {**os.environ, 'ESKI_IMAGE': image, 'ESKI_PORT': str(self.port), 'ESKI_PRIVATE': str(self.private)}
        files = ['compose.yaml', *(['compose.scoped.yaml'] if scoped else [])]
        self.base = ['docker', 'compose', '-p', 'eski-check-' + secrets.token_hex(4)]
        for name in files:
            self.base += ['-f', str(ROOT / 'docker' / name)]

    def compose(self, *words):
        return run(*self.base, *words, environment=self.environment)

    def password(self, login):
        return (self.private / f'{login}.password').read_text().strip()

    def login(self, name):
        return Wire(self.port, name, self.password(name))

    def container(self):
        return self.compose('ps', '-q', 'eski')

    def inspect(self):
        return json.loads(run('docker', 'inspect', self.container()))[0]


def common(setup):
    run('bash', ROOT / 'docker/prepare.sh', *(['--scoped'] if setup.scoped else []), setup.private)
    assert 'exists' in subprocess.run(['bash', ROOT / 'docker/prepare.sh', setup.private], capture_output=True, text=True).stderr
    setup.compose('up', '-d', '--wait', '--wait-timeout', '90')
    facts = setup.inspect()
    assert facts['State']['Health']['Status'] == 'healthy'
    assert {entry['HostIp'] for entries in facts['NetworkSettings']['Ports'].values() for entry in entries or ()} == {'127.0.0.1'}
    assert facts['HostConfig']['ReadonlyRootfs'] and facts['HostConfig']['CapDrop'] == ['ALL']
    assert facts['Config']['User'] == '10001:10001'
    shown = json.dumps(facts)
    for path in setup.private.glob('*.password'):
        assert path.read_text().strip() not in shown, f'{path.name} is visible in docker inspect'
    refused(lambda: Wire(setup.port).call('PING'), 'NOAUTH')
    refused(lambda: Wire(setup.port, 'app', 'wrong'), 'WRONGPASS')
    refused(lambda: setup.login('health').call('GET', 'k'), 'NOPERM')
    refused(lambda: setup.login('app').call('CONFIG', 'GET', '*'), 'NOPERM')
    container = setup.container()
    ready = ['docker', 'exec', container, '/usr/local/bin/eski-ready']
    run(*ready)
    run(*ready[:2], '-e', 'ESKI_READY_USER=', *ready[2:], status=1)
    run(*ready[:2], '-e', 'ESKI_READY_PORT=1', *ready[2:], status=1)
    run(*ready[:2], '-e', 'ESKI_READY_PASSWORD_FILE=/etc/hostname', *ready[2:], status=1)


def restarts(setup, read):
    before = read()
    setup.compose('restart')
    setup.compose('up', '-d', '--wait', '--wait-timeout', '90')
    assert read() == before, 'a restart changed the data'
    container = setup.container()
    setup.compose('stop')
    state = json.loads(run('docker', 'inspect', container))[0]['State']
    assert (state['ExitCode'], state['OOMKilled']) == (0, False), state
    setup.compose('down')
    setup.compose('up', '-d', '--wait', '--wait-timeout', '90')
    assert read() == before, 'a new container on the same volume changed the data'


def simple(setup):
    app = setup.login('app')
    assert app.call('SET', 'greeting', 'hello') == 'OK'
    assert app.call('RPUSH', 'list', *map(str, range(500))) == 500
    restarts(setup, lambda: (lambda wire: [wire.call('GET', 'greeting'), wire.call('LRANGE', 'list', '0', '-1')])(setup.login('app')))


def scoped(setup):
    app = setup.login('app')
    refused(lambda: app.call('GET', 'note'), 'must name an owner')
    for owner in ('alice', 'bob'):
        assert app.call('LABEL', 'AS', 'INTERNAL', 'OWNER', owner, 'SET', 'mem:note', owner) == 'OK'
    agent = setup.login('agent-alice')
    assert agent.call('LABEL', 'AS', 'INTERNAL', 'OWNER', 'alice', 'GET', 'mem:note') == 'alice'
    refused(lambda: agent.call('LABEL', 'AS', 'INTERNAL', 'OWNER', 'bob', 'GET', 'mem:note'), 'invalid owner')
    refused(lambda: agent.call('OWNERS', 'FORGET', 'bob'), 'NOPERM')

    def read():
        wire = setup.login('app')
        return [wire.call('LABEL', 'AS', 'INTERNAL', 'OWNER', owner, 'GET', 'mem:note') for owner in ('alice', 'bob')]
    restarts(setup, read)
    setup.login('operator').call('OWNERS', 'FORGET', 'alice')
    setup.compose('restart')
    setup.compose('up', '-d', '--wait', '--wait-timeout', '90')
    assert read() == [None, 'bob']


def main():
    parser = argparse.ArgumentParser(description='Start the Compose files with a built image and check them from the host.')
    parser.add_argument('--image', default='eski:local')
    parser.add_argument('setup', choices=('simple', 'scoped'))
    arguments = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='eski-compose-') as work:
        setup = Setup(arguments.image, work, arguments.setup == 'scoped')
        try:
            common(setup)
            {'simple': simple, 'scoped': scoped}[arguments.setup](setup)
        except BaseException:
            print(subprocess.run([*setup.base, 'logs', '--tail', '40'], env=setup.environment, capture_output=True, text=True).stdout, file=sys.stderr)
            raise
        finally:
            subprocess.run([*setup.base, 'down', '--volumes', '--timeout', '30'], env=setup.environment, capture_output=True, timeout=120)
    print(f'{arguments.setup} setup passed')
    return 0


if __name__ == '__main__':
    sys.exit(main())
