import argparse
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
from wire import ReplyError, Wire

APPLICATION = ('~*', '&*', '+@all', '-@admin', '-@dangerous', '+context|create', '+info', '+ft.dropindex')
AGENT = ('%R~kb:*', '~mem:*', '~doc:*', '~vec:*', '~idx:*', '&*', '+@all', '-@admin', '-@dangerous')
OWNERS = ('alice', 'bob', 'carol', 'dave')
TOP = ('clearance:*', 'trust:*')


def logins(token_key):
    return {
        'operator': ('~*', '&*', '+@all', *TOP, 'owner-operator'),
        'curator': (*APPLICATION, *TOP),
        'pooled': (*APPLICATION, *TOP, 'owners:*'),
        'public': (*APPLICATION, 'clearance:PUBLIC', 'owners:*'),
        'alice': (*APPLICATION, *TOP, 'owner:alice'),
        'bob': (*APPLICATION, *TOP, 'owner:bob'),
        'signed': (*APPLICATION, *TOP, 'owners:*', 'require-token', 'token-key:' + token_key),
        'agent-alice': (*AGENT, *TOP, 'owner:alice'),
        'agent-bob': (*AGENT, *TOP, 'owner:bob'),
        'health': ('-@all', '+ping'),
    }


def free_port():
    with socket.socket() as probe:
        probe.bind(('127.0.0.1', 0))
        return probe.getsockname()[1]


class Server:
    def __init__(self, binary, directory, arguments):
        self.binary = str(binary)
        self.directory = Path(directory)
        self.arguments = list(arguments)
        self.port = free_port()
        self.process = None

    def start(self):
        self.directory.mkdir(parents=True, exist_ok=True)
        with open(self.directory / 'server.log', 'ab') as log:
            self.process = subprocess.Popen(
                [self.binary, '--bind', '127.0.0.1', '--port', str(self.port), '--dir', str(self.directory),
                 '--memcached-port', '0', *self.arguments],
                cwd=self.directory, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        end = time.monotonic() + 20
        while time.monotonic() < end:
            if self.process.poll() is not None:
                raise RuntimeError('the server exited\n' + self.log())
            try:
                wire = Wire(self.port, timeout=1)
            except OSError:
                time.sleep(0.02)
                continue
            try:
                wire.call('PING')
                return
            except ReplyError as error:
                if str(error).startswith('NOAUTH'):
                    return
            except (OSError, ConnectionError):
                pass
            finally:
                wire.close()
            time.sleep(0.02)
        raise RuntimeError('the server did not become ready\n' + self.log())

    def stop(self):
        if self.process is None:
            return
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGTERM)
            try:
                self.process.wait(15)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
                raise RuntimeError('the server ignored SIGTERM')
        code, self.process = self.process.returncode, None
        if code != 0:
            raise RuntimeError(f'the server exited with {code}\n' + self.log())

    def log(self):
        return (self.directory / 'server.log').read_text(errors='replace')[-4000:]


class Control(socketserver.StreamRequestHandler):
    def handle(self):
        for line in self.rfile:
            try:
                answer = self.server.harness.control(line.decode().split())
            except Exception as error:
                answer = 'error ' + ' '.join(str(error).split())
            self.wfile.write(answer.encode() + b'\n')
            self.wfile.flush()


class ControlServer(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True


class Harness:
    def __init__(self, binary, work, port=None, cases=HERE):
        self.cases = str(cases)
        self.tokens = json.loads((HERE / 'tokens.json').read_text())
        self.passwords = {name: secrets.token_hex(16) for name in logins('')}
        arguments = ['--save', '', '--appendonly', 'yes', '--appendfsync', 'always',
                     '--label-levels', 'PUBLIC,INTERNAL', '--label-trust-levels', 'UNVETTED,VETTED,SIGNED',
                     '--owners', 'yes', '--label-token-audience', self.tokens['audience'],
                     '--user', 'default', 'off']
        for name, rules in logins(self.tokens['public_key']).items():
            arguments += ['--user', name, 'on', '>' + self.passwords[name], *rules]
        self.scoped = Server(binary, Path(work) / 'scoped', arguments)
        self.plain = Server(binary, Path(work) / 'plain', ['--save', '', '--appendonly', 'no'])
        self.labelled = Server(binary, Path(work) / 'labelled', [
            '--save', '', '--appendonly', 'no', '--label-levels', 'PUBLIC,INTERNAL', '--user', 'default', 'off',
            '--user', 'pooled', 'on', '>' + self.passwords['pooled'], *APPLICATION, 'clearance:*'])
        if port:
            self.scoped.port = port
        self.config = Path(work) / 'contract.json'
        self.lock = threading.Lock()
        self.listener = None

    def operator(self):
        return Wire(self.scoped.port, 'operator', self.passwords['operator'])

    def control(self, words):
        with self.lock:
            if words == ['reset']:
                for wire in (self.operator(), Wire(self.plain.port)):
                    wire.call('FLUSHALL')
                    wire.close()
                wire = self.operator()
                for owner in OWNERS:
                    wire.call('OWNERS', 'QUOTA', owner, 'LIMIT', '0')
                cursor, owners = wire.call('OWNERS', 'LIST', '0')
                while cursor != '0':
                    cursor, more = wire.call('OWNERS', 'LIST', cursor)
                    owners += more
                for owner in set(owners):
                    wire.call('OWNERS', 'FORGET', owner)
                for index in wire.call('FT._LIST'):
                    wire.call('FT.DROPINDEX', index)
                wire.close()
            elif words == ['restart']:
                self.scoped.stop()
                self.scoped.start()
            elif len(words) == 2 and words[0] == 'context-timeout':
                wire = self.operator()
                wire.call('CONFIG', 'SET', 'label-context-idle-timeout', words[1])
                wire.close()
            elif len(words) == 2 and words[0] == 'drop':
                wire = self.operator()
                wire.call('CLIENT', 'KILL', 'USER', words[1])
                wire.close()
            else:
                raise ValueError('unknown control request')
        return 'ok'

    def __enter__(self):
        try:
            self.scoped.start()
            self.plain.start()
            self.labelled.start()
            self.listener = ControlServer(('127.0.0.1', 0), Control)
            self.listener.harness = self
            threading.Thread(target=self.listener.serve_forever, daemon=True).start()
            settings = {'host': '127.0.0.1', 'port': self.scoped.port, 'plain_port': self.plain.port, 'labelled_port': self.labelled.port,
                        'control_port': self.listener.server_address[1], 'contract': self.cases,
                        'logins': self.passwords, 'tokens': self.tokens}
            descriptor = os.open(self.config, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(descriptor, 'w') as out:
                json.dump(settings, out, indent=1)
        except BaseException:
            self.close()
            raise
        return self

    def close(self):
        if self.listener is not None:
            self.listener.shutdown()
            self.listener.server_close()
            self.listener = None
        problems = []
        for server in (self.scoped, self.plain, self.labelled):
            try:
                server.stop()
            except RuntimeError as error:
                problems.append(str(error))
        if problems:
            raise RuntimeError('\n'.join(problems))

    def __exit__(self, *ignored):
        self.close()


def leave(number, frame):
    raise SystemExit(128 + number)


def run(command, environment, directory):
    process = subprocess.Popen(command, env=environment, cwd=directory)
    try:
        return process.wait()
    finally:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--server', type=Path, default=ROOT / 'bin/eski')
    parser.add_argument('--directory', type=Path)
    parser.add_argument('--cases', type=Path, default=HERE)
    parser.add_argument('command', nargs=argparse.REMAINDER)
    arguments = parser.parse_args()
    command = arguments.command[1:] if arguments.command[:1] == ['--'] else arguments.command
    if not command:
        parser.error('a command to run is needed after --')
    binary = arguments.server.resolve()
    if not os.access(binary, os.X_OK):
        parser.error(f'{binary} is not an executable server')
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, leave)
    with tempfile.TemporaryDirectory(prefix='eski-contract-') as work:
        with Harness(binary, work, cases=arguments.cases.resolve()) as harness:
            environment = dict(os.environ, ESKI_CONTRACT=str(harness.config))
            code = run(command, environment, arguments.directory)
    return code


if __name__ == '__main__':
    sys.exit(main())
