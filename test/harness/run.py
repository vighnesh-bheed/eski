import argparse
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest


sys.dont_write_bytecode = True
os.environ.pop('DEBUGINFOD_URLS', None)

ROOT = Path(__file__).resolve().parents[2]
CONTROL = ROOT / 'verification/scheduling/race_control.odin'
CONTROL_RUNS = 60
REPORT = 'WARNING: ThreadSanitizer: data race'
SHARED = 'main::shared'
RUNNERS = ('verification/verify.py', 'verification/scheduling/verify.py', 'verification/lifecycle/verify.py',
           'test/functional/check.py', 'test/threading/support.py', 'test/fuzz/fuzz.py', 'test/fuzz/wire.py')
SCRIPTS = ('test', 'verification', '.github/tests')
LOAD = '''
import runpy, sys
runpy.run_path(sys.argv[1], run_name='loaded')
'''
START = LOAD + '''
import subprocess
result = subprocess.run(sys.argv[2:], capture_output=True, text=True)
sys.stdout.write(result.stdout + result.stderr)
sys.exit(result.returncode)
'''
COMPILER = '''#!/bin/sh
"$ESKI_HARNESS_CONTROL" >"$0.log" 2>&1
'''
ODIN = None


class SilentServer:
    def __init__(self):
        self.listener = socket.create_server(('127.0.0.1', 0), backlog=64)
        self.listener.setblocking(False)
        self.url = 'http://127.0.0.1:%d/' % self.listener.getsockname()[1]

    def contacted(self):
        try:
            peer, address = self.listener.accept()
        except BlockingIOError:
            return False
        peer.close()
        return True

    def close(self):
        self.listener.close()


class Sanitized(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory(prefix='eski-harness-')
        cls.addClassCleanup(cls.temporary.cleanup)
        cls.folder = Path(cls.temporary.name)
        cls.control = cls.folder / 'race-control'
        built = subprocess.run([ODIN, 'build', str(CONTROL), '-file', '-out:' + str(cls.control), '-thread-count:2',
                                '-vet', '-strict-style', '-sanitize:thread'], capture_output=True, text=True, cwd=cls.folder)
        if built.returncode:
            raise AssertionError(built.stdout + built.stderr)

    def environment(self, **changes):
        return dict(os.environ, TSAN_OPTIONS='halt_on_error=1:exitcode=66', **changes)

    def assertReported(self, text):
        self.assertIn(REPORT, text)
        self.assertIn(SHARED, text)


class Control(Sanitized):
    def test_every_run_on_one_processor_reports_the_planted_race(self):
        processor = str(min(os.sched_getaffinity(0)))
        silent = []
        for at in range(CONTROL_RUNS):
            result = subprocess.run(['nice', '-n', '10', 'taskset', '-c', processor, str(self.control)], capture_output=True,
                                    text=True, env=self.environment(), timeout=60)
            if result.returncode != 66:
                silent.append((at, result.returncode, result.stderr[-400:]))
            else:
                self.assertReported(result.stdout + result.stderr)
        self.assertEqual(silent, [])


class SymbolServer(Sanitized):
    def setUp(self):
        self.server = SilentServer()
        self.addCleanup(self.server.close)
        self.outside = self.environment(DEBUGINFOD_URLS=self.server.url, DEBUGINFOD_TIMEOUT='2',
                                        DEBUGINFOD_CACHE_PATH=str(self.folder / 'debuginfod'))

    def test_a_program_a_python_runner_starts_never_asks_the_symbol_server(self):
        for runner in RUNNERS:
            with self.subTest(runner=runner):
                result = subprocess.run([sys.executable, '-I', '-c', START, str(ROOT / runner), str(self.control)],
                                        capture_output=True, text=True, env=self.outside, cwd=self.folder, timeout=120)
                self.assertEqual(result.returncode, 66, result.stdout + result.stderr)
                self.assertReported(result.stdout + result.stderr)
                self.assertFalse(self.server.contacted())

    def test_a_program_the_package_runner_starts_never_asks_the_symbol_server(self):
        compiler = self.folder / 'compiler'
        compiler.write_text(COMPILER)
        compiler.chmod(0o755)
        environment = dict(self.outside, ODIN=str(compiler), ESKI_HARNESS_CONTROL=str(self.control), TMPDIR=str(self.folder))
        result = subprocess.run(['bash', str(ROOT / 'test/run_packages.sh'), '--group', 'debug', '--only', 'debug:src/glob'],
                                capture_output=True, text=True, env=environment, timeout=600)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('failed debug:src/glob', result.stdout)
        self.assertReported((self.folder / 'compiler.log').read_text())
        self.assertFalse(self.server.contacted())


class Bytecode(unittest.TestCase):
    def test_loading_a_script_leaves_no_bytecode_in_the_checkout(self):
        written, broken, loaded = {}, {}, 0
        with tempfile.TemporaryDirectory(prefix='eski-harness-') as scratch:
            inside = Path(scratch) / str(ROOT).lstrip('/')
            for folder in SCRIPTS:
                for script in sorted((ROOT / folder).rglob('*.py')):
                    name = str(script.relative_to(ROOT))
                    if any(part.startswith('.') for part in script.relative_to(ROOT / folder).parts) or '__main__' not in script.read_text():
                        continue
                    result = subprocess.run([sys.executable, '-I', '-X', 'pycache_prefix=' + scratch, '-c', LOAD, str(script)],
                                            capture_output=True, text=True, cwd=scratch, timeout=120)
                    if result.returncode and 'ModuleNotFoundError' not in result.stderr:
                        broken[name] = result.stderr[-400:]
                    left = sorted(str(path.relative_to(inside)) for path in inside.rglob('*.pyc')) if inside.is_dir() else []
                    if left:
                        written[name] = left
                        shutil.rmtree(inside)
                    loaded += result.returncode == 0
        self.assertGreater(loaded, 100)
        self.assertEqual(broken, {})
        self.assertEqual(written, {})


def main():
    global ODIN
    parser = argparse.ArgumentParser(description='Checks of the test runners themselves: the planted race is always reported, '
                                                 'no runner lets a sanitizer report ask a remote symbol server, no script leaves bytecode behind.')
    parser.add_argument('--odin', default=os.environ.get('ODIN') or shutil.which('odin') or str(Path.home() / 'odin/current/odin'))
    args, rest = parser.parse_known_args()
    ODIN = args.odin
    unittest.main(argv=[sys.argv[0], *rest])


if __name__ == '__main__':
    main()
