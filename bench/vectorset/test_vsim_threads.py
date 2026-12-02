import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BINARY = Path(os.environ.get('ESKI_VSIM_BIN', ROOT / 'bin/eski'))
PORT = int(os.environ.get('ESKI_VSIM_PORT', '7680'))
spec = importlib.util.spec_from_file_location('vsim_threads', HERE / 'vsim_threads.py')
vsim = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vsim)


def row(mode, threads, variant, digest, jobs=0, failed=0):
    return dict(mode=mode, compute_threads=threads, variant=variant, reply_digest=digest, jobs_submitted=jobs, failed=failed)


class Verdict(unittest.TestCase):
    def test_a_passing_set_of_runs_has_no_problems(self):
        rows = [row('off', 0, 'threaded', 'a'), row('off', 0, 'inline', 'a'), row('off', 2, 'threaded', 'a', jobs=4), row('off', 2, 'inline', 'a')]
        self.assertEqual(vsim.verdict(rows, ['off']), [])

    def test_every_reason_for_failing_is_named(self):
        rows = [row('off', 0, 'threaded', 'a' * 64), row('off', 0, 'inline', 'a' * 64), row('off', 1, 'threaded', 'b' * 64, jobs=3),
                row('off', 1, 'inline', 'b' * 64, jobs=1), row('owners', 0, 'threaded', 'c', failed=2)]
        problems = vsim.verdict(rows, ['off', 'owners'])
        self.assertEqual(problems, ['the replies of mode off differ between runs: 0 threaded, 0 inline gave %s; 1 threaded, 1 inline gave %s' % (
            'a' * 16, 'b' * 16), 'mode off at 1 compute threads, variant inline, submitted compute jobs although it must run inline',
            'mode owners at 0 compute threads, variant threaded, received 2 error replies'])


class FreshServers(unittest.TestCase):
    def test_fresh_servers_at_different_thread_counts_give_the_same_replies(self):
        self.assertTrue(BINARY.is_file(), 'build bin/eski or set ESKI_VSIM_BIN to a server binary')
        print('dataset seed %d, server %s, ports from %d' % (1, BINARY, PORT), file=sys.stderr)
        with tempfile.TemporaryDirectory(prefix='eski-vsim-test.') as folder:
            out = Path(folder) / 'result.json'
            done = subprocess.run([sys.executable, '-IB', str(HERE / 'vsim_threads.py'), '--server', str(BINARY), '--port', str(PORT),
                                   '--size', 'custom', '--elements', '20000', '--dim', '32', '--clients', '2', '--queries', '200',
                                   '--threads', '0,1', '--modes', 'off,owners', '--work-dir', str(Path(folder) / 'work'), '--out', str(out)],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=600)
            self.assertEqual(done.returncode, 0, done.stderr)
            result = json.loads(out.read_text())
        self.assertEqual((result['dataset_seed'], result['problems']), (1, []))
        self.assertEqual(len(result['rows']), 8)
        for mode in ('off', 'owners'):
            self.assertEqual(len({item['reply_digest'] for item in result['rows'] if item['mode'] == mode}), 1, mode)
        self.assertTrue(all(item['jobs_submitted'] > 0 for item in result['rows'] if item['compute_threads'] and item['variant'] == 'threaded'))


if __name__ == '__main__':
    unittest.main()
