import array
import json
import socket
import struct

FORMS = {}
KEY_PREFIX = b'v:'
COPY_SIGNATURE = b'PGCOPY\n\xff\r\n\x00'
EXECUTE = b'E' + struct.pack('!i', 9) + b'\x00' + struct.pack('!i', 0)
SYNC = b'S' + struct.pack('!i', 4)
PROTOCOL = 196608


def vector_text(blob):
    values = array.array('f', blob)
    form = FORMS.get(len(values))
    if form is None:
        form = FORMS[len(values)] = ','.join(['%.9g'] * len(values))
    return form % tuple(values)


def big_endian(blob):
    values = array.array('f', blob)
    values.byteswap()
    return values.tobytes()


def pg_vector(blob):
    return struct.pack('!hh', len(blob) // 4, 0) + big_endian(blob)


def ft_ids(reply, prefix=KEY_PREFIX):
    if not isinstance(reply, list) or not reply or not isinstance(reply[0], int) or len(reply) % 2 != 1:
        raise ValueError('not a search reply: %r' % (reply[:3] if isinstance(reply, list) else reply,))
    found = []
    for key in reply[1::2]:
        if not isinstance(key, bytes) or not key.startswith(prefix) or not key[len(prefix):].isdigit():
            raise ValueError('a search reply names the key %r' % (key,))
        found.append(int(key[len(prefix):]))
    return found


def vsim_ids(reply):
    if not isinstance(reply, list) or not all(isinstance(item, bytes) and item.isdigit() for item in reply):
        raise ValueError('not a VSIM reply of element names: %r' % (reply[:3] if isinstance(reply, list) else reply,))
    return [int(item) for item in reply]


def qdrant_ids(body):
    value = json.loads(body)
    if not isinstance(value, dict) or value.get('status') != 'ok':
        raise ValueError('Qdrant did not answer ok: %s' % bytes(body[:300]).decode('utf-8', 'replace'))
    result = value.get('result')
    points = result.get('points') if isinstance(result, dict) else result
    if not isinstance(points, list) or not all(isinstance(point, dict) and isinstance(point.get('id'), int) for point in points):
        raise ValueError('Qdrant answered no list of points with integer ids: %s' % bytes(body[:300]).decode('utf-8', 'replace'))
    return [point['id'] for point in points]


def metrics_memory(text):
    found = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0].startswith('memory_'):
            try:
                found[parts[0]] = float(parts[1])
            except ValueError:
                continue
    return found


def http_request(method, path, body=b''):
    return b'%s %s HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s' % (method, path, len(body), body)


class Http:
    def __init__(self, port=None, sock=None, timeout=600):
        if sock is None:
            sock = socket.create_connection(('127.0.0.1', port), timeout=timeout)
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.s = sock
        self.buf = bytearray()

    def close(self):
        self.s.close()

    def fill(self):
        chunk = self.s.recv(1 << 20)
        if not chunk:
            raise EOFError('the server closed the connection')
        self.buf += chunk

    def until(self, marker):
        while True:
            index = self.buf.find(marker)
            if index >= 0:
                found = bytes(self.buf[:index])
                del self.buf[:index + len(marker)]
                return found
            self.fill()

    def exactly(self, size):
        while len(self.buf) < size:
            self.fill()
        found = bytes(self.buf[:size])
        del self.buf[:size]
        return found

    def chunked(self):
        parts = []
        while True:
            size = int(self.until(b'\r\n').split(b';', 1)[0].strip(), 16)
            if size == 0:
                while self.until(b'\r\n'):
                    pass
                return b''.join(parts)
            parts.append(self.exactly(size))
            if self.exactly(2) != b'\r\n':
                raise ValueError('an HTTP chunk does not end with CRLF')

    def response(self):
        head = self.until(b'\r\n\r\n').split(b'\r\n')
        status = head[0].split(None, 2)
        if len(status) < 2 or not status[0].startswith(b'HTTP/') or not status[1].isdigit():
            raise ValueError('not an HTTP status line: %r' % head[0][:200])
        headers = {}
        for line in head[1:]:
            name, _, value = line.partition(b':')
            headers[name.strip().lower()] = value.strip()
        if headers.get(b'transfer-encoding', b'').lower() == b'chunked':
            body = self.chunked()
        elif b'content-length' in headers:
            body = self.exactly(int(headers[b'content-length']))
        else:
            raise ValueError('an HTTP response without a length cannot be read on a kept connection')
        return int(status[1]), body

    def send(self, raw):
        self.s.sendall(raw)
        return self.response()

    def call(self, method, path, value=None):
        body = json.dumps(value, separators=(',', ':')).encode() if value is not None else b''
        status, reply = self.send(http_request(method, path, body))
        if status != 200:
            raise RuntimeError('%s %s answered HTTP %d: %s' % (method.decode(), path.decode(), status, reply[:500].decode('utf-8', 'replace')))
        return json.loads(reply)


class PgError(Exception):
    pass


def pg_text(payload):
    fields = {}
    for part in payload.split(b'\x00'):
        if part:
            fields[part[:1]] = part[1:].decode('utf-8', 'replace')
    return '%s %s: %s' % (fields.get(b'S', 'ERROR'), fields.get(b'C', '?????'), fields.get(b'M', 'no message'))


def pg_message(kind, body):
    return kind + struct.pack('!i', len(body) + 4) + body


def pg_query(sql):
    return pg_message(b'Q', sql.encode() + b'\x00')


def pg_parse(name, sql):
    return pg_message(b'P', name + b'\x00' + sql.encode() + b'\x00' + struct.pack('!h', 0)) + SYNC


def pg_bound(name, value):
    body = b'\x00' + name + b'\x00' + struct.pack('!hhh', 1, 1, 1) + struct.pack('!i', len(value)) + value + struct.pack('!hh', 1, 0)
    return pg_message(b'B', body) + EXECUTE + SYNC


def pg_row(payload):
    count = struct.unpack_from('!h', payload, 0)[0]
    offset, row = 2, []
    for _ in range(count):
        size = struct.unpack_from('!i', payload, offset)[0]
        offset += 4
        if size < 0:
            row.append(None)
        else:
            row.append(payload[offset:offset + size])
            offset += size
    return row


def copy_chunks(count, vector_of, rows_per_message=256):
    chunks, rows = [], [COPY_SIGNATURE + struct.pack('!ii', 0, 0)]
    for index in range(count):
        value = pg_vector(vector_of(index))
        rows.append(struct.pack('!hii', 2, 4, index) + struct.pack('!i', len(value)) + value)
        if len(rows) >= rows_per_message:
            chunks.append(b''.join(rows))
            rows = []
    rows.append(struct.pack('!h', -1))
    chunks.append(b''.join(rows))
    return chunks


class Postgres:
    def __init__(self, port=None, sock=None, user='postgres', database='postgres', timeout=600):
        if sock is None:
            sock = socket.create_connection(('127.0.0.1', port), timeout=timeout)
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.s = sock
        self.buf = bytearray()
        self.notices = []
        self.parameters = {}
        body = struct.pack('!i', PROTOCOL) + b'user\x00' + user.encode() + b'\x00database\x00' + database.encode() + b'\x00\x00'
        try:
            self.s.sendall(struct.pack('!i', len(body) + 4) + body)
            self.startup()
        except BaseException:
            self.s.close()
            raise

    def startup(self):
        while True:
            kind, payload = self.message()
            if kind == b'R':
                code = struct.unpack_from('!i', payload, 0)[0]
                if code != 0:
                    raise PgError('the server asks for authentication method %d; the container must trust connections from 127.0.0.1' % code)
            elif kind == b'S':
                parts = payload.split(b'\x00')
                if len(parts) >= 2:
                    self.parameters[parts[0].decode('utf-8', 'replace')] = parts[1].decode('utf-8', 'replace')
            elif kind == b'E':
                raise PgError(pg_text(payload))
            elif kind == b'Z':
                return

    def fill(self):
        chunk = self.s.recv(1 << 20)
        if not chunk:
            raise EOFError('the server closed the connection')
        self.buf += chunk

    def message(self):
        while len(self.buf) < 5:
            self.fill()
        size = struct.unpack_from('!i', self.buf, 1)[0]
        while len(self.buf) < 1 + size:
            self.fill()
        kind, payload = bytes(self.buf[:1]), bytes(self.buf[5:1 + size])
        del self.buf[:1 + size]
        if kind == b'N':
            self.notices.append(pg_text(payload))
        return kind, payload

    def results(self):
        rows, error = [], None
        while True:
            kind, payload = self.message()
            if kind == b'D':
                rows.append(pg_row(payload))
            elif kind == b'E':
                error = pg_text(payload)
            elif kind == b'Z':
                if error is not None:
                    raise PgError(error)
                return rows

    def simple(self, sql):
        self.s.sendall(pg_query(sql))
        return self.results()

    def prepare(self, name, sql):
        self.s.sendall(pg_parse(name, sql))
        self.results()

    def ask(self, request):
        self.s.sendall(request)
        return self.results()

    def copy_in(self, sql, chunks):
        self.s.sendall(pg_query(sql))
        error = None
        while True:
            kind, payload = self.message()
            if kind == b'G':
                break
            if kind == b'E':
                error = pg_text(payload)
            elif kind == b'Z':
                raise PgError(error or 'the server did not enter copy-in mode')
        for chunk in chunks:
            self.s.sendall(pg_message(b'd', chunk))
        self.s.sendall(pg_message(b'c', b''))
        return self.results()

    def close(self):
        try:
            self.s.sendall(pg_message(b'X', b''))
        except OSError:
            pass
        self.s.close()
