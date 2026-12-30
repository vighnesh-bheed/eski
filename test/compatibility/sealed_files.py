import atexit
import hashlib
import hmac
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import labelled_files as lf

MAGIC = b'ESKIENC1'
HEADER = 58
TAG = 16
WORD = 4
LENGTH_MASK = 0x7fffffff
AES_256_GCM = 1
INFOS = {1: b'eski snapshot v1', 2: b'eski append v1', 3: b'eski append v1', 4: b'eski manifest v1', 5: b'eski ship log v1',
         6: b'eski ship manifest v1'}
UNCLOSED = (3, 5)
REDUCTION = 0xE1 << 120
ORIGINAL = {name: getattr(Path, name) for name in ('read_bytes', 'read_text', 'write_bytes', 'write_text')}
ALLOWED_SKIPS = {'labelled-log': 20, 'labelled-aof': 12, 'labelled-twins': 0, 'labelled-rejects': 0, 'field-expiry-aof': 0}
INSTALLED = []


def write_key(path):
    text = subprocess.run(['openssl', 'rand', '-hex', '32'], capture_output=True, check=True).stdout.decode().strip()
    path = Path(path)
    ORIGINAL['write_text'](path, text + '\n')
    path.chmod(0o600)
    return text


def hkdf(key, salt, info, size):
    prk = hmac.new(salt, key, hashlib.sha256).digest()
    out = b''
    block = b''
    counter = 1
    while len(out) < size:
        block = hmac.new(prk, block + info + bytes([counter]), hashlib.sha256).digest()
        out += block
        counter += 1
    return out[:size]


def blocks(key, data):
    if not data:
        return b''
    return subprocess.run(['openssl', 'enc', '-aes-256-ecb', '-nopad', '-nosalt', '-K', key.hex()], input=data,
                          capture_output=True, check=True).stdout


def tables(h):
    powers = [h]
    for _ in range(127):
        v = powers[-1]
        powers.append((v >> 1) ^ REDUCTION if v & 1 else v >> 1)
    out = []
    for k in range(16):
        row = [0] * 256
        for b in range(1, 256):
            low = b & -b
            row[b] = row[b ^ low] ^ powers[8 * k + 7 - low.bit_length() + 1]
        out.append(row)
    return out


def ghash(table, aad, text):
    def padded(data):
        return data + bytes(-len(data) % 16)
    x = 0
    stream = padded(aad) + padded(text) + (len(aad) * 8).to_bytes(8, 'big') + (len(text) * 8).to_bytes(8, 'big')
    for at in range(0, len(stream), 16):
        y = x ^ int.from_bytes(stream[at:at + 16], 'big')
        z = 0
        for k in range(16):
            z ^= table[k][(y >> (8 * (15 - k))) & 0xff]
        x = z
    return x.to_bytes(16, 'big')


def nonce(index, last):
    return index.to_bytes(8, 'little') + bytes([1 if last else 0]) + bytes(3)


def counters(n, count, first):
    return b''.join(n + (first + i).to_bytes(4, 'big') for i in range(count))


def gcm(key, nonce, aad, plain):
    count = (len(plain) + 15) // 16
    stream = blocks(key, bytes(16) + counters(nonce, 1, 1) + counters(nonce, count, 2))
    table = tables(int.from_bytes(stream[:16], 'big'))
    cipher = bytes(a ^ b for a, b in zip(plain, stream[32:]))
    tag = bytes(a ^ b for a, b in zip(ghash(table, aad, cipher), stream[16:32]))
    return cipher, tag


def sealed(data):
    return data[:8] == MAGIC


class Opener:
    def __init__(self, key_text):
        self.key = bytes.fromhex(key_text)
        if len(self.key) != 32:
            raise ValueError('an encryption key holds 32 bytes')
        self.key_id = hkdf(self.key, bytes(32), b'eski key id v1', 16)
        self.segments = 0

    def __call__(self, path):
        return self.open(ORIGINAL['read_bytes'](Path(path)), str(path))

    def open(self, data, name='the file'):
        if not sealed(data):
            raise ValueError('%s is not sealed' % name)
        if len(data) < HEADER:
            raise ValueError('%s ends inside its header' % name)
        header = data[:HEADER]
        kind, algorithm, key_id, salt = header[8], header[9], header[10:26], header[26:58]
        if kind not in INFOS or algorithm != AES_256_GCM:
            raise ValueError('%s has kind %d and algorithm %d' % (name, kind, algorithm))
        if key_id != self.key_id:
            raise ValueError('%s was sealed under another key' % name)
        file_key = hkdf(self.key, salt, INFOS[kind], 32)
        pieces = []
        at = HEADER
        while at + WORD <= len(data):
            word = data[at:at + WORD]
            size = int.from_bytes(word, 'little') & LENGTH_MASK
            end = at + WORD + size + TAG
            if end > len(data):
                break
            pieces.append((len(pieces), word, data[at + WORD:at + WORD + size], data[end - TAG:end], end == len(data)))
            at = end
        tail = len(data) - at
        requests = [bytes(16)]
        layout = []
        for index, word, text, tag, final in pieces:
            count = (len(text) + 15) // 16
            options = (False, True) if final else (False,)
            spans = []
            for last in options:
                n = nonce(index, last)
                spans.append((last, len(requests)))
                requests.append(counters(n, 1, 1))
                requests.append(counters(n, count, 2))
            layout.append(spans)
        stream = blocks(file_key, b''.join(requests))
        table = tables(int.from_bytes(stream[:16], 'big'))
        offsets = []
        position = 0
        for request in requests:
            offsets.append(position)
            position += len(request)
        out = []
        closed = False
        for (index, word, text, tag, final), spans in zip(pieces, layout):
            expected = ghash(table, header + word, text)
            for last, first in spans:
                mask = stream[offsets[first]:offsets[first] + 16]
                if bytes(a ^ b for a, b in zip(expected, mask)) == tag:
                    keys = stream[offsets[first + 1]:offsets[first + 1] + len(text)]
                    out.append(bytes(a ^ b for a, b in zip(text, keys)))
                    closed = last
                    break
            else:
                raise ValueError('segment %d of %s fails its check' % (index, name))
        self.segments += len(pieces)
        if kind not in UNCLOSED and (tail or not closed):
            raise ValueError('%s does not end with its closing segment' % name)
        return b''.join(out)

    def read(self, path):
        data = ORIGINAL['read_bytes'](Path(path))
        return self.open(data, str(path)) if sealed(data) else data

    def seal(self, kind, data, size=65536):
        salt = os.urandom(32)
        header = MAGIC + bytes([kind, AES_256_GCM]) + self.key_id + salt
        file_key = hkdf(self.key, salt, INFOS[kind], 32)
        pieces = [data[at:at + size] for at in range(0, len(data), size)] or [b'']
        out = [header]
        for index, piece in enumerate(pieces):
            word = len(piece).to_bytes(WORD, 'little')
            last = kind not in UNCLOSED and index == len(pieces) - 1
            out += [word, *gcm(file_key, nonce(index, last), header + word, piece)]
        return b''.join(out)


def plain(path):
    return ORIGINAL['read_bytes'](Path(path))


def incr_files(directory, opener=plain):
    d = Path(directory) / 'appendonlydir'
    names = []
    for line in opener(d / 'appendonly.aof.manifest').decode().splitlines():
        parts = line.split()
        if 'type' in parts and parts[parts.index('type') + 1] == 'i':
            names.append(d / parts[parts.index('file') + 1])
    return names


def data_file(path):
    path = Path(path)
    return path.parent.name == 'appendonlydir' or path.suffix in ('.rdb', '.aof') or 'manifest' in path.name


class SealedReads:
    def __init__(self, key_text, driver=None):
        self.opener = Opener(key_text)
        self.driver = driver
        self.skipped = 0
        self.plain = 0
        self.empty = 0

    def checked(self, path):
        raw = ORIGINAL['read_bytes'](Path(path))
        if sealed(raw) or not data_file(path):
            return raw
        if not raw:
            self.empty += 1
            return raw
        self.plain += 1
        raise ValueError('%s is a plain data file written by a server that holds an encryption key' % path)

    def install(self):
        opener = self.opener
        state = self

        def read_bytes(path):
            raw = state.checked(path)
            return opener.open(raw, str(path)) if sealed(raw) else raw

        def read_text(path, encoding=None, errors=None, newline=None):
            raw = state.checked(path)
            if not sealed(raw):
                return ORIGINAL['read_text'](path, encoding=encoding, errors=errors, newline=newline)
            return opener.open(raw, str(path)).decode(encoding or 'utf-8', errors or 'strict')

        def refuse(path):
            if data_file(path):
                state.skipped += 1
                raise unittest.SkipTest('writes a plain data file, which a server with an encryption key refuses as plain')

        def write_bytes(path, data):
            refuse(path)
            return ORIGINAL['write_bytes'](path, data)

        def write_text(path, data, encoding=None, errors=None, newline=None):
            refuse(path)
            return ORIGINAL['write_text'](path, data, encoding=encoding, errors=errors, newline=newline)

        Path.read_bytes = read_bytes
        Path.read_text = read_text
        Path.write_bytes = write_bytes
        Path.write_text = write_text
        INSTALLED.append(self)
        return self

    def remove(self):
        for name, method in ORIGINAL.items():
            setattr(Path, name, method)

    def problems(self):
        found = []
        if self.opener.segments == 0:
            found.append('no sealed segment was opened, so nothing proved that the data files are sealed')
        allowed = ALLOWED_SKIPS.get(self.driver, 0)
        if self.skipped > allowed:
            found.append('%d tests were skipped for writing a plain data file, more than the %d listed for %s' % (self.skipped, allowed, self.driver))
        if self.plain:
            found.append('%d plain data files were read' % self.plain)
        return found


def use_key(driver=None):
    folder = Path(tempfile.mkdtemp(prefix='eski-sealed-key-'))
    atexit.register(shutil.rmtree, folder, True)
    key = folder / 'key'
    text = write_key(key)
    lf.KEY_FILE = key
    return SealedReads(text, driver).install()


def finish(successful):
    code = 0 if successful else 1
    for reads in INSTALLED:
        print('sealed reads of %s: %d segments opened, %d plain data files read, %d empty data files read, %d tests skipped for writing a plain '
              'data file' % (reads.driver, reads.opener.segments, reads.plain, reads.empty, reads.skipped), file=sys.stderr)
        for problem in reads.problems():
            print('sealed reads of %s: %s' % (reads.driver, problem), file=sys.stderr)
            code = 1
    return code


def main(driver_argv):
    program = unittest.main(argv=driver_argv, verbosity=1, exit=False)
    sys.exit(finish(program.result.wasSuccessful()))
