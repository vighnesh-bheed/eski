import os
import socket

from ..base.module import BaseANN

KEY = 'ann:vectors'
BATCH = 128
TIMEOUT = 600


def encode(args):
    out = [b'*%d\r\n' % len(args)]
    for value in args:
        if not isinstance(value, bytes):
            value = str(value).encode()
        out.append(b'$%d\r\n%s\r\n' % (len(value), value))
    return b''.join(out)


class Client:
    def __init__(self, connection):
        self.connection = connection
        self.reader = connection.makefile('rb', 1 << 16)

    def close(self):
        self.reader.close()
        self.connection.close()

    def reply(self):
        line = self.reader.readline()
        if not line.endswith(b'\r\n'):
            raise ConnectionError('the server closed the connection')
        kind, rest = line[:1], line[1:-2]
        if kind == b'+':
            return rest
        if kind == b':':
            return int(rest)
        if kind == b'-':
            raise RuntimeError('the server answered %s' % rest.decode(errors='replace'))
        if kind == b'$':
            size = int(rest)
            if size < 0:
                return None
            body = self.reader.read(size + 2)
            if len(body) != size + 2:
                raise ConnectionError('the server closed the connection')
            return body[:-2]
        if kind == b'*':
            return [self.reply() for _ in range(int(rest))]
        raise ValueError('unknown reply %r' % line[:80])

    def call(self, *args):
        self.connection.sendall(encode(args))
        return self.reply()


class VectorSets(BaseANN):
    def __init__(self, quantisation, m, ef_construction):
        self.build = ('EF', ef_construction, 'M', m)
        self.quantisation = quantisation
        self.label = '%s, M=%d, efConstruction=%d' % (quantisation, m, ef_construction)
        self.name = 'vector-sets(%s)' % self.label
        address = os.environ.get('VECTOR_SETS_HOST', '127.0.0.1'), int(os.environ.get('VECTOR_SETS_PORT', '6379'))
        connection = socket.create_connection(address, timeout=TIMEOUT)
        connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.client = Client(connection)
        self.client.call('DEL', KEY)
        self.empty = self.used_memory()
        self.additional = {}

    def used_memory(self):
        lines = self.client.call('INFO', 'memory').splitlines()
        return next(int(line.split(b':')[1]) for line in lines if line.startswith(b'used_memory:'))

    def get_memory_usage(self):
        return (self.used_memory() - self.empty) / 1024

    def added(self, number):
        for _ in range(number):
            reply = self.client.reply()
            if reply != 1:
                raise RuntimeError('VADD answered %r instead of 1' % (reply,))

    def fit(self, X):
        vectors = X.astype('<f4', copy=False)
        waiting = 0
        for start in range(0, len(vectors), BATCH):
            batch = vectors[start:start + BATCH]
            self.client.connection.sendall(b''.join(encode(('VADD', KEY, 'FP32', vector.tobytes(), start + offset, self.quantisation, *self.build))
                                                    for offset, vector in enumerate(batch)))
            self.added(waiting)
            waiting = len(batch)
        self.added(waiting)
        count = self.client.call('VCARD', KEY)
        if count != len(vectors):
            raise RuntimeError('VCARD is %r after %d vectors were added' % (count, len(vectors)))
        info = [value.decode() if isinstance(value, bytes) else value for value in self.client.call('VINFO', KEY)]
        self.additional = {'vinfo-%s' % name: value for name, value in zip(info[::2], info[1::2])}

    def set_query_arguments(self, ef):
        self.ef = ef
        self.name = 'vector-sets(%s, ef=%d)' % (self.label, ef)

    def query(self, v, n):
        vector = v.astype('<f4', copy=False).tobytes()
        return [int(name) for name in self.client.call('VSIM', KEY, 'FP32', vector, 'COUNT', n, 'EF', self.ef)]

    def get_additional(self):
        return self.additional

    def done(self):
        self.client.close()
