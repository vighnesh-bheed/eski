import socket


class ReplyError(Exception):
    pass


class Wire:
    def __init__(self, port, username=None, password=None, timeout=10):
        self.socket = socket.create_connection(('127.0.0.1', port), timeout=timeout)
        self.file = self.socket.makefile('rb')
        if username is not None:
            self.call('AUTH', username, password)

    def close(self):
        self.file.close()
        self.socket.close()

    def call(self, *arguments):
        out = [b'*%d\r\n' % len(arguments)]
        for value in arguments:
            data = value if isinstance(value, bytes) else str(value).encode()
            out.append(b'$%d\r\n%s\r\n' % (len(data), data))
        self.socket.sendall(b''.join(out))
        reply = self.read()
        if isinstance(reply, ReplyError):
            raise reply
        return reply

    def read(self):
        line = self.file.readline()
        if not line.endswith(b'\r\n'):
            raise ConnectionError('the server closed the connection')
        kind, rest = line[:1], line[1:-2]
        if kind == b'+':
            return rest.decode()
        if kind == b'-':
            return ReplyError(rest.decode(errors='replace'))
        if kind == b':':
            return int(rest)
        if kind == b'$':
            size = int(rest)
            return None if size < 0 else self.file.read(size + 2)[:-2].decode(errors='replace')
        if kind == b'*':
            count = int(rest)
            return None if count < 0 else [self.read() for _ in range(count)]
        raise ValueError('unexpected reply %r' % line)
