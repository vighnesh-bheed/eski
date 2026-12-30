from collections import namedtuple
import hashlib
import os
from pathlib import Path
import re
import struct
import subprocess

LABELLED = 1
OWNERS = 2
FLAGS = {'': None, 'labels': LABELLED, 'owners': OWNERS, 'both': LABELLED | OWNERS}
PREFIX = 'eski-change-segment-'
SUFFIX = '.log'
SHIP_LOCK = 'eski-ship.lock'
SHIP_MANIFEST = 'eski-ship-manifest'
OBJECT_SUFFIX = {'snapshot': '.rdb', 'log': '.log'}
SEALED_KINDS = {'snapshot': 1, 'log': 5, 'manifest': 6}
KEY = None
SECTION_LINE = re.compile(r'epoch ([0-9a-f]{32}) version ([12]) flags ([0-3]) state (open|ended|lost)')
ENTRY_LINE = re.compile(r'(?:snapshot ([1-9][0-9]*)|log ([1-9][0-9]*) ([1-9][0-9]*)) size ([1-9][0-9]*) sha256 ([0-9a-f]{64}) forget (0|[1-9][0-9]*)')
Section = namedtuple('Section', 'epoch flags state entries')
Entry = namedtuple('Entry', 'kind first last size digest forget')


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


def parse_anchor(data):
    f = Input(data, 'an anchor')
    form, version, flags, zero = (f.number(1) for _ in range(4))
    epoch = f.take(16)
    position = f.number(8)
    scope = f.take(f.number(4))
    f.check(0)
    if form != 1 or version not in (1, 2) or zero or not f.done() or bool(scope) != (version == 2):
        raise ValueError('an anchor has an unknown form')
    return epoch, flags if scope else None, position, parse_scope(scope) if scope else None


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


def object_name(epoch, entry):
    return 'eski-ship-%s-%s-%016x%s' % (entry.kind, epoch.hex(), entry.first, OBJECT_SUFFIX[entry.kind])


def entry_end(entry):
    return entry.last + 1 if entry.kind == 'log' else entry.first


def manifest_text(sections):
    lines = ['eski-ship 1']
    for epoch, flags, state, entries in sections:
        lines.append('epoch %s version %d flags %d state %s' % (epoch.hex(), 1 if flags is None else 2, flags or 0, state))
        for e in entries:
            place = '%d %d' % (e.first, e.last) if e.kind == 'log' else '%d' % e.first
            lines.append('%s %s size %d sha256 %s forget %d' % (e.kind, place, e.size, e.digest, e.forget))
    body = ''.join(line + '\n' for line in lines).encode()
    return body + b'end %s\n' % hashlib.sha256(body).hexdigest().encode()


def parse_manifest(data):
    sections = []
    for line in data.decode('ascii').splitlines()[1:-1]:
        head = SECTION_LINE.fullmatch(line)
        entry = ENTRY_LINE.fullmatch(line)
        if head:
            flags = int(head[3]) if head[2] == '2' else None
            sections.append(Section(bytes.fromhex(head[1]), flags, head[4], []))
        elif entry and sections:
            kind, first, last = ('snapshot', entry[1], entry[1]) if entry[1] else ('log', entry[2], entry[3])
            sections[-1].entries.append(Entry(kind, int(first), int(last), int(entry[4]), entry[5], int(entry[6])))
        else:
            raise ValueError('the manifest has the line %r' % line)
    if manifest_text(sections) != data:
        raise ValueError('the manifest is not written in its one form or has a wrong last line')
    return sections


def runs(entries):
    out = []
    end = 0
    for entry in entries:
        if entry.first > end:
            out.append([])
        out[-1].append(entry)
        end = max(end, entry_end(entry))
    return out


def check_manifest(sections):
    epochs = [s.epoch for s in sections]
    forgets = [e.forget for s in sections for e in s.entries]
    covered = {e.forget for s in sections for e in s.entries if e.kind == 'snapshot'}
    if bytes(16) in epochs or len(set(epochs)) != len(epochs):
        raise ValueError('an epoch is empty or listed twice')
    if any(s.state == 'open' for s in sections[:-1]) or not all(s.entries for s in sections):
        raise ValueError('an older epoch is open or an epoch has no entry')
    if forgets != sorted(forgets) or forgets and covered != {forgets[0]}:
        raise ValueError('the forget numbers fall or a snapshot has another one')
    for s in sections:
        order = [(e.first, e.kind == 'log') for e in s.entries]
        logs = [e for e in s.entries if e.kind == 'log']
        if s.flags == 0 or not (s.flags or 0) & OWNERS and any(e.forget for e in s.entries):
            raise ValueError('an epoch has impossible flags or a forget number without owners')
        if order != sorted(set(order)) or any(e.last < e.first for e in logs) or any(a.last >= b.first for a, b in zip(logs, logs[1:])):
            raise ValueError('the entries are not in order or overlap')
        for run in runs(s.entries):
            if run[0].kind == 'log' and (len(run) < 2 or run[1].kind == 'log' or run[1].first > run[0].last):
                raise ValueError('nothing can be restored from the log at position %d' % run[0].first)


def stored(kind, data):
    return KEY.seal(SEALED_KINDS[kind], data, 16 if kind == 'log' else 65536) if KEY else data


def opened(kind, data):
    if KEY and data[8:9] != bytes([SEALED_KINDS[kind]]):
        raise ValueError('a %s of a sealed copy begins with %r' % (kind, data[:9]))
    return KEY.open(data) if KEY else data


def content(path):
    for kind in SEALED_KINDS:
        if path.name.startswith('eski-ship-' + kind):
            return opened(kind, path.read_bytes())
    return path.read_bytes()


class Target:
    def __init__(self, folder):
        self.folder = Path(folder)
        self.sections = parse_manifest(content(self.folder / SHIP_MANIFEST))
        check_manifest(self.sections)

    def objects(self):
        return [(s, e, self.folder / object_name(s.epoch, e)) for s in self.sections for e in s.entries]

    def snapshots(self):
        return [(s.epoch, e.first) for s, e, _ in self.objects() if e.kind == 'snapshot']

    def ranges(self):
        return [(s.epoch, next(e.first for e in run if e.kind == 'snapshot'), max(map(entry_end, run))) for s in self.sections for run in runs(s.entries)]

    def store(self):
        put_file(self.folder / SHIP_MANIFEST, stored('manifest', manifest_text(self.sections)))


def write_target(folder, epoch, flags, objects, state='open'):
    entries = []
    for kind, first, last, forget, data in objects:
        data = stored(kind, data)
        entries.append(Entry(kind, first, last, len(data), hashlib.sha256(data).hexdigest(), forget))
        put_file(folder / object_name(epoch, entries[-1]), data)
    put_file(folder / SHIP_MANIFEST, stored('manifest', manifest_text([Section(epoch, flags, state, entries)])))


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
