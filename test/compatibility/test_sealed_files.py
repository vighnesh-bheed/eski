from pathlib import Path
import sys
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import sealed_files as sf


class Primitives(unittest.TestCase):
    def test_gcm_matches_the_published_aes_256_cases_with_a_zero_key(self):
        self.assertEqual(sf.gcm(bytes(32), bytes(12), b'', b''), (b'', bytes.fromhex('530f8afbc74536b9a963b4f1c4cb738b')))
        self.assertEqual(sf.gcm(bytes(32), bytes(12), b'', bytes(16)),
                         (bytes.fromhex('cea7403d4d606b6e074ec5d3baf39d18'), bytes.fromhex('d0d1c8a799996bf0265b98b5d48ab919')))

    def test_hkdf_matches_rfc_5869_case_one(self):
        okm = sf.hkdf(bytes([0x0b] * 22), bytes(range(13)), bytes(range(0xf0, 0xfa)), 42)
        self.assertEqual(okm.hex(), '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865')

    def test_a_file_with_a_changed_header_or_another_key_is_refused(self):
        opener = sf.Opener('00' * 32)
        header = sf.MAGIC + bytes([4, 1]) + opener.key_id + bytes(32)
        with self.assertRaises(ValueError):
            opener.open(header[:30])
        with self.assertRaises(ValueError):
            opener.open(sf.MAGIC + bytes([4, 1]) + bytes(16) + bytes(32))
        with self.assertRaises(ValueError):
            opener.open(sf.MAGIC + bytes([9, 1]) + opener.key_id + bytes(32))
        with self.assertRaises(ValueError):
            opener.open(header)
        with self.assertRaises(ValueError):
            opener.open(b'*1\r\n$4\r\nPING\r\n')


class Reads(unittest.TestCase):
    def test_sealed_bytes_open_to_what_they_were(self):
        opener = sf.Opener('22' * 32)
        data = bytes(range(256)) * 3
        for kind in sf.INFOS:
            for size in (100, len(data)):
                whole = opener.seal(kind, data, size)
                self.assertEqual(opener.open(whole), data)
                last = len(data) % size or size
                shorter = whole[:-(sf.WORD + last + sf.TAG)]
                if kind in sf.UNCLOSED:
                    self.assertEqual(opener.open(shorter), data[:-last])
                else:
                    with self.assertRaises(ValueError):
                        opener.open(shorter)
                damaged = bytearray(whole)
                damaged[-1] ^= 1
                with self.assertRaises(ValueError):
                    opener.open(bytes(damaged))

    def test_a_plain_data_file_under_a_key_is_refused_and_counted(self):
        import tempfile
        with tempfile.TemporaryDirectory() as folder:
            reads = sf.SealedReads('11' * 32, 'a-driver-not-listed')
            directory = Path(folder) / 'appendonlydir'
            directory.mkdir()
            sealed, plain, empty, other = directory / 'a.1.incr.aof', directory / 'b.1.incr.aof', directory / 'c.1.incr.aof', Path(folder) / 'notes.txt'
            sf.ORIGINAL['write_bytes'](sealed, reads.opener.seal(2, b'*1\r\n$4\r\nPING\r\n'))
            sf.ORIGINAL['write_bytes'](plain, b'*1\r\n$4\r\nPING\r\n')
            sf.ORIGINAL['write_bytes'](empty, b'')
            sf.ORIGINAL['write_bytes'](other, b'plain text')
            self.assertEqual(reads.problems()[0][:20], 'no sealed segment wa')
            reads.install()
            try:
                self.assertEqual(sealed.read_bytes(), b'*1\r\n$4\r\nPING\r\n')
                self.assertEqual(sealed.read_text(), '*1\r\n$4\r\nPING\r\n')
                self.assertEqual(empty.read_bytes(), b'')
                self.assertEqual(other.read_text(), 'plain text')
                with self.assertRaises(ValueError):
                    plain.read_bytes()
                with self.assertRaises(ValueError):
                    plain.read_text()
                with self.assertRaises(unittest.SkipTest):
                    plain.write_bytes(b'x')
            finally:
                reads.remove()
                sf.INSTALLED.remove(reads)
            self.assertEqual((reads.opener.segments, reads.plain, reads.empty, reads.skipped), (2, 2, 1, 1))
            problems = reads.problems()
            self.assertTrue(any('plain data files were read' in problem for problem in problems))
            self.assertTrue(any('more than the 0 listed' in problem for problem in problems))
            self.assertEqual(sf.finish(True), 0)


if __name__ == '__main__':
    unittest.main()
