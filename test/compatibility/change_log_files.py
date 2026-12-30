import os
from pathlib import Path
import struct
import subprocess

LABELLED = 1
OWNERS = 2
FLAGS = {'': None, 'labels': LABELLED, 'owners': OWNERS, 'both': LABELLED | OWNERS}
PREFIX = 'eski-change-segment-'
SUFFIX = '.log'


def crc_table():
    out = []
    for value in range(256):
        for _ in range(8):
            value = value >> 1 ^ (0x82F63B78 if value & 1 else 0)
        out.append(value)
    return out


TABLE = crc_table()


def crc32c(data):
    crc = 0xFFFFFFFF
    for byte in data:
        crc = crc >> 8 ^ TABLE[(crc ^ byte) & 0xFF]
    return crc ^ 0xFFFFFFFF


def summed(data):
    return data + struct.pack('<I', crc32c(data))


def marker(flags):
    return b'*4\r\n$11\r\nESKI-ACCESS\r\n$1\r\n1\r\n$1\r\n%d\r\n$1\r\n%d\r\n' % (flags & LABELLED, flags >> 1)


def epoch_file(epoch, flags=None):
    if flags is None:
        return summed(b'ESKICE01' + epoch)
    return summed(b'ESKICE02' + epoch + bytes([flags, 0, 0, 0]))


def scope_record(flags, forget, levels, compartments=(), trusts=()):
    lists = (levels, compartments, trusts)
    out = struct.pack('<BBHQ3HH', 1, flags, 0, forget, *map(len, lists), 0)
    return out + b''.join(bytes([len(name)]) + name.encode() for names in lists for name in names)


def frame(position, db, payload):
    head = struct.pack('<4sIQiI', b'CLF1', len(payload), position, db, crc32c(payload))
    return summed(head) + payload


def segment_file(epoch, first, frames, scope=None):
    head = epoch + struct.pack('<Q', first)
    if scope is None:
        start = summed(b'ESKICS01' + head)
    else:
        start = summed(b'ESKICS02' + head + struct.pack('<I', len(scope))) + summed(scope)
    return start + b''.join(frame(first + i, db, payload) for i, (db, payload) in enumerate(frames))


def segment_name(epoch, first):
    return '%s%s-%016x%s' % (PREFIX, epoch.hex(), first, SUFFIX)


def anchor_record(epoch, position, scope=None):
    version, flags = (1, 0) if scope is None else (2, scope[1])
    scope = scope or b''
    return summed(struct.pack('<4B16sQI', 1, version, flags, 0, epoch, position, len(scope)) + scope)


def make_folder(path):
    path = Path(path)
    path.mkdir()
    path.chmod(0o700)
    return path


def put_file(path, data):
    path.write_bytes(data)
    path.chmod(0o600)


def write_log(folder, epoch, segments, flags=None):
    put_file(folder / 'eski-change-epoch', epoch_file(epoch, flags))
    for first, frames, scope in segments:
        put_file(folder / segment_name(epoch, first), segment_file(epoch, first, frames, scope))


class Input:
    def __init__(self, data, what):
        self.data = data
        self.what = what
        self.at = 0

    def take(self, size):
        if size > len(self.data) - self.at:
            raise ValueError('%s ends inside a field at byte %d' % (self.what, self.at))
        self.at += size
        return self.data[self.at - size:self.at]

    def number(self, size):
        return int.from_bytes(self.take(size), 'little')

    def check(self, start):
        want = crc32c(self.data[start:self.at])
        if self.number(4) != want:
            raise ValueError('%s has a wrong checksum before byte %d' % (self.what, self.at))

    def done(self):
        return self.at == len(self.data)


def parse_epoch(data):
    f = Input(data, 'the epoch file')
    magic = f.take(8)
    epoch = f.take(16)
    flags = None
    if magic == b'ESKICE02':
        flags = f.number(1)
        if flags not in (1, 2, 3) or f.take(3) != bytes(3):
            raise ValueError('the epoch file has impossible mode flags')
    elif magic != b'ESKICE01':
        raise ValueError('the epoch file starts with %r' % magic)
    f.check(0)
    if not f.done() or epoch == bytes(16):
        raise ValueError('the epoch file has an impossible size or epoch')
    return epoch, flags


def parse_scope(data):
    f = Input(data, 'a scope record')
    version, flags, zero = f.number(1), f.number(1), f.number(2)
    forget = f.number(8)
    counts = [f.number(2) for _ in range(3)]
    if version != 1 or zero != 0 or f.number(2) != 0:
        raise ValueError('a scope record has an unknown form')
    lists = [[f.take(f.number(1)).decode() for _ in range(count)] for count in counts]
    if not f.done():
        raise ValueError('a scope record has bytes after its names')
    return {'flags': flags, 'forget': forget, 'levels': lists[0], 'compartments': lists[1], 'trusts': lists[2]}


class Segment:
    def __init__(self, epoch, flags, first, data):
        f = Input(data, 'segment %d' % first)
        self.first = first
        self.scope = None
        self.torn = False
        self.size = len(data)
        want = b'ESKICS01' if flags is None else b'ESKICS02'
        if f.take(8) != want or f.take(16) != epoch or f.number(8) != first:
            raise ValueError('segment %d has the header of another file' % first)
        if flags is None:
            f.check(0)
        else:
            length = f.number(4)
            f.check(0)
            start = f.at
            self.scope = parse_scope(f.take(length))
            f.check(start)
            if self.scope['flags'] != flags:
                raise ValueError('segment %d has the scope of another mode' % first)
        self.header = f.at
        self.frames = []
        while not f.done():
            start = f.at
            left = len(data) - start
            if left < 28 or left - 28 < int.from_bytes(data[start + 4:start + 8], 'little'):
                self.torn = True
                self.size = start
                return
            magic, length, position, db, payload_crc = struct.unpack('<4sIQiI', f.take(24))
            f.check(start)
            payload = f.take(length)
            if magic != b'CLF1' or position != first + len(self.frames) or crc32c(payload) != payload_crc or not payload:
                raise ValueError('segment %d has a damaged frame at byte %d' % (first, start))
            self.frames.append((position, db, payload))


class Log:
    def __init__(self, folder, epoch=None):
        self.folder = Path(folder)
        current, self.flags = parse_epoch((self.folder / 'eski-change-epoch').read_bytes())
        self.epoch = epoch or current
        self.segments = []
        self.others = []
        for path in sorted(self.folder.iterdir()):
            if not path.name.startswith(PREFIX):
                continue
            epoch, first = path.name[len(PREFIX):-len(SUFFIX)].split('-')
            if bytes.fromhex(epoch) != self.epoch:
                self.others.append(path)
                continue
            self.segments.append(Segment(self.epoch, self.flags, int(first, 16), path.read_bytes()))
        following = self.segments[0].first
        for index, segment in enumerate(self.segments):
            if segment.first != following or segment.torn and index < len(self.segments) - 1:
                raise ValueError('the segments of the log have a hole')
            following += len(segment.frames)
        self.next = following

    def frames(self):
        return [f for s in self.segments for f in s.frames]

    def payload(self, first=1):
        return b''.join(payload for position, _, payload in self.frames() if position >= first)

    def scope_at(self, position):
        return [s.scope for s in self.segments if s.first <= position][-1]


def build_reader(folder):
    odin = os.environ.get('ODIN') or 'odin'
    fallback = Path.home() / 'odin/current/odin'
    path = Path(folder) / 'eski-change-log'
    root = Path(__file__).resolve().parents[2]
    command = ['build', str(root / 'tools/change_log'), '-out:' + str(path)]
    try:
        subprocess.run([odin] + command, check=True, cwd=str(folder))
    except FileNotFoundError:
        subprocess.run([str(fallback)] + command, check=True, cwd=str(folder))
    return path
