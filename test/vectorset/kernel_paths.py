import argparse
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'bench'))
from harness import Server, processor, vector_kernels

SETTING = 'ESKI_AVX512'
BINARY = ROOT / 'bin/eski'
GROUPS = {'f32,f64': ('avx512f', {'avx512f'}), 'f16,bf16,byte-l2': ('avx512bw', {'avx512f', 'avx512bw'}),
          'byte-dot': ('avx512vnni', {'avx512f', 'avx512bw', 'avx512_vnni'}), 'binary': ('avx512vpopcntdq', {'avx512f', 'avx512_vpopcntdq'})}
NEEDED = {'avx2', 'fma', 'popcnt', 'f16c'}


def free_port():
    with socket.socket() as probe:
        probe.bind(('127.0.0.1', 0))
        return probe.getsockname()[1]


class KernelPaths(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='eski-kernel-paths-')
        self.addCleanup(self.temporary.cleanup)

    def named(self, setting):
        env = {key: value for key, value in os.environ.items() if key != SETTING}
        if setting is not None:
            env[SETTING] = setting
        folder = Path(self.temporary.name) / ('server-%s' % setting)
        server = Server(BINARY, free_port(), folder, env=env)
        try:
            conn = server.conn()
            self.assertEqual(conn.call('VADD', 'v', 'VALUES', 3, '1', '2', '3', 'a'), 1)
            self.assertEqual(conn.call('VSIM', 'v', 'VALUES', 3, '1', '2', '3', 'WITHSCORES')[0], b'a')
            conn.close()
        finally:
            self.assertEqual(server.stop(), 0)
        return vector_kernels(folder / 'server.log')

    def test_the_log_names_what_the_processor_offers(self):
        flags = set(processor()['flags'])
        found = self.named(None)
        self.assertEqual(set(found), set(GROUPS))
        for group, (name, needs) in GROUPS.items():
            wide = needs | NEEDED <= flags and not (group == 'byte-dot' and found[group] == 'avxvnniint8')
            self.assertEqual(found[group] == name, wide, '%s with %s' % (group, sorted(flags & (needs | NEEDED))))
        self.assertEqual(self.named('on'), found)

    def test_the_setting_only_takes_the_wide_kernels_away(self):
        found = self.named('off')
        self.assertEqual(set(found), set(GROUPS))
        self.assertFalse([name for name in found.values() if name.startswith('avx512')])
        expected = 'avx2' if NEEDED <= set(processor()['flags']) else 'base'
        self.assertEqual({found['f32,f64'], found['f16,bf16,byte-l2'], found['binary']}, {expected})

    def test_an_unknown_value_stops_the_start(self):
        for value in ('', 'no', 'OFF', 'off ', '0'):
            done = subprocess.run([str(BINARY), '--bind', '127.0.0.1', '--port', str(free_port()), '--dir', self.temporary.name, '--save', ''],
                                  env=dict(os.environ, **{SETTING: value}), stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
            self.assertEqual((done.returncode, done.stderr), (2, 'eski: %s must be on or off\n' % SETTING), repr(value))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description='The kernels that vector distances use: what the server logs, and the setting that leaves AVX-512 out.')
    parser.add_argument('--server', type=Path, default=BINARY)
    args, rest = parser.parse_known_args()
    BINARY = args.server.resolve()
    unittest.main(argv=[sys.argv[0], *rest])
