import argparse
import base64
import json
import os
from pathlib import Path
import random
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

os.environ.pop("DEBUGINFOD_URLS", None)
TARGETS = ("memcached", "expression", "restore", "restore-sanitized", "aof", "snapshot-file")
DEFAULT_ROUNDS = {"memcached": 2000, "expression": 3000, "restore": 3000, "restore-sanitized": 3000, "aof": 100, "snapshot-file": 100}
START_BOUND = 30
REPLY_BOUND = 10
ASAN_OPTIONS = "halt_on_error=1:detect_leaks=1:abort_on_error=0"
POLY = 0x95AC9329AC4BC9B5
CRC_TABLE = []
for value in range(256):
    crc = value
    for _ in range(8):
        crc = (crc >> 1) ^ POLY if crc & 1 else crc >> 1
    CRC_TABLE.append(crc)


def crc64(data, crc=0):
    for byte in data:
        crc = CRC_TABLE[(crc ^ byte) & 0xFF] ^ (crc >> 8)
    return crc


class Failure(Exception):
    pass


def encode(*args):
    out = [b"*%d\r\n" % len(args)]
    for arg in args:
        if not isinstance(arg, bytes):
            arg = str(arg).encode()
        out.append(b"$%d\r\n%s\r\n" % (len(arg), arg))
    return b"".join(out)


class Reply:
    def __init__(self, sock):
        self.sock = sock
        self.buffer = b""

    def fill(self):
        chunk = self.sock.recv(65536)
        if not chunk:
            raise EOFError("connection closed")
        self.buffer += chunk

    def line(self):
        while b"\r\n" not in self.buffer:
            self.fill()
        line, self.buffer = self.buffer.split(b"\r\n", 1)
        return line

    def take(self, n):
        while len(self.buffer) < n + 2:
            self.fill()
        data, tail, self.buffer = self.buffer[:n], self.buffer[n:n + 2], self.buffer[n + 2:]
        if tail != b"\r\n":
            raise Failure("a bulk reply does not end with CRLF")
        return data

    def read(self, depth=0):
        if depth > 1000:
            raise Failure("a reply nests deeper than 1000 levels")
        line = self.line()
        if not line:
            raise Failure("an empty reply line")
        kind, rest = line[:1], line[1:]
        if kind in b"+-:,(#_":
            if kind == b"-":
                return Error(rest)
            return rest
        if kind in b"$=!":
            n = int(rest)
            return None if n < 0 else self.take(n)
        if kind in b"*~>":
            n = int(rest)
            return None if n < 0 else [self.read(depth + 1) for _ in range(n)]
        if kind == b"%" or kind == b"|":
            items = [(self.read(depth + 1), self.read(depth + 1)) for _ in range(int(rest))]
            return items if kind == b"%" else self.read(depth + 1)
        raise Failure("a reply starts with byte %r" % kind)


class Error(bytes):
    pass


class Client:
    def __init__(self, port):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=REPLY_BOUND)
        self.reply = Reply(self.sock)

    def call(self, *args):
        self.sock.sendall(encode(*args))
        return self.reply.read()

    def close(self):
        self.sock.close()


class Server:
    def __init__(self, binary, port, folder, extra=(), mc_port=None):
        self.binary, self.port, self.folder, self.extra, self.mc_port = binary, port, folder, list(extra), mc_port
        self.process = None
        self.reports = folder / "reports"

    def command(self):
        command = [str(self.binary), "--bind", "127.0.0.1", "--port", str(self.port), "--dir", str(self.folder),
                   "--enable-debug-command", "yes"]
        if self.mc_port:
            command += ["--memcached-port", str(self.mc_port)]
        return command + self.extra

    def launch(self):
        self.reports.mkdir(parents=True, exist_ok=True)
        env = dict(os.environ, ASAN_OPTIONS=ASAN_OPTIONS + ":log_path=%s/report" % self.reports)
        log = (self.folder / "server.log").open("ab")
        self.process = subprocess.Popen(self.command(), stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                                        env=env, start_new_session=True)
        log.close()

    def wait_ready(self):
        end = time.monotonic() + START_BOUND
        while time.monotonic() < end:
            if self.process.poll() is not None:
                return False
            try:
                client = Client(self.port)
                try:
                    answer = client.call("PING")
                finally:
                    client.close()
                if answer == b"PONG":
                    return True
            except (OSError, EOFError):
                pass
            time.sleep(0.02)
        raise Failure("the server neither answered PING nor exited within %d s" % START_BOUND)

    def start(self):
        self.launch()
        if not self.wait_ready():
            raise Failure("the server exited during startup: " + self.log_tail())
        return self

    def stop(self):
        if self.process is None:
            return None
        if self.process.poll() is None:
            os.killpg(self.process.pid, signal.SIGTERM)
            try:
                self.process.wait(timeout=30)
            except subprocess.TimeoutExpired:
                os.killpg(self.process.pid, signal.SIGKILL)
                self.process.wait()
                raise Failure("the server did not stop within 30 s of SIGTERM")
        code, self.process = self.process.returncode, None
        return code

    def log_tail(self):
        path = self.folder / "server.log"
        return path.read_text(errors="replace")[-3000:] if path.exists() else ""

    def sanitizer_reports(self):
        if not self.reports.is_dir():
            return []
        return sorted(self.reports.iterdir())


def mutate(rng, data, tokens=()):
    data = bytearray(data)
    for _ in range(rng.randint(1, 4)):
        choice = rng.randrange(9)
        if choice == 0 and data:
            data[rng.randrange(len(data))] ^= 1 << rng.randrange(8)
        elif choice == 1 and data:
            data[rng.randrange(len(data))] = rng.choice((0, 0xFF, 0x7F, 0x80, 0xC0, 0xFE, rng.randrange(256)))
        elif choice == 2 and data:
            del data[rng.randrange(len(data)):]
        elif choice == 3:
            at = rng.randrange(len(data) + 1)
            data[at:at] = bytes(rng.randrange(256) for _ in range(rng.randint(1, 8)))
        elif choice == 4 and data:
            at = rng.randrange(len(data))
            size = rng.randint(1, min(64, len(data) - at))
            data[at:at] = data[at:at + size] * rng.randint(1, 4)
        elif choice == 5 and data:
            at = rng.randrange(len(data))
            del data[at:at + rng.randint(1, 16)]
        elif choice == 6 and tokens:
            at = rng.randrange(len(data) + 1)
            data[at:at] = rng.choice(tokens)
        elif choice == 7 and len(data) >= 4 and rng.random() < 0.5:
            at = rng.randrange(len(data) - 3)
            data[at:at + 4] = rng.choice((b"\xff\xff\xff\xff", b"\x00\x00\x00\x80", b"\xff\xff\xff\x7f", b"\x00\x00\x00\x00"))
        elif data:
            at = rng.randrange(len(data))
            data[at] = (data[at] + rng.choice((-4, -3, -2, -1, 1, 2, 3, 4))) & 0xFF
    return bytes(data)


def alive(server):
    if server.process.poll() is not None:
        raise Failure("the server exited with %s: %s" % (server.process.returncode, server.log_tail()))
    client = Client(server.port)
    try:
        if client.call("PING") != b"PONG":
            raise Failure("the server does not answer PING")
    finally:
        client.close()


MC_COMMANDS = [b"get", b"gets", b"gat", b"gats", b"set", b"add", b"replace", b"append", b"prepend", b"cas", b"incr",
               b"decr", b"touch", b"delete", b"flush_all", b"version", b"verbosity", b"stats", b"mn", b"mg", b"ms",
               b"md", b"ma", b"me", b"quit"]
MC_FLAGS = [b"v", b"f", b"t", b"c", b"k", b"s", b"q", b"b", b"N30", b"T0", b"E5", b"MI", b"MD", b"MA", b"D1", b"J2", b"Oab",
            b"I", b"h", b"l", b"x"]


def mc_line(rng):
    name = rng.choice(MC_COMMANDS)
    key = rng.choice([b"k", b"key%d" % rng.randrange(8), b"a" * rng.choice((1, 250, 251)), b"\x00k", b""])
    if name in (b"set", b"add", b"replace", b"append", b"prepend", b"cas"):
        size = rng.choice((0, 1, 5, 1024, -1, 2 ** 31, 2 ** 63))
        data = b"x" * rng.choice((0, 1, 5, 1024)) if size < 0 or size > 4096 else b"y" * size
        parts = [name, key, b"%d" % rng.choice((0, 1, 2 ** 32 - 1, 2 ** 32, -1)), b"%d" % rng.choice((0, 100, -1)), b"%d" % size]
        if name == b"cas":
            parts.append(b"%d" % rng.choice((0, 1, 2 ** 64 - 1)))
        if rng.random() < 0.2:
            parts.append(b"noreply")
        return b" ".join(parts) + b"\r\n" + data + b"\r\n"
    if name == b"ms":
        size = rng.choice((0, 3, -1, 2 ** 40))
        data = b"z" * (size if 0 <= size <= 4096 else 3)
        flags = b" ".join(rng.sample(MC_FLAGS, rng.randint(0, 4)))
        return b"ms " + key + b" %d " % size + flags + b"\r\n" + data + b"\r\n"
    if name in (b"mg", b"md", b"ma", b"me"):
        return name + b" " + key + b" " + b" ".join(rng.sample(MC_FLAGS, rng.randint(0, 6))) + b"\r\n"
    if name in (b"incr", b"decr"):
        return name + b" " + key + b" " + rng.choice((b"1", b"18446744073709551615", b"-1", b"x", b"")) + b"\r\n"
    if name in (b"gat", b"gats", b"touch"):
        return name + b" " + rng.choice((b"0", b"-1", b"99999999999")) + b" " + key + b"\r\n"
    if name in (b"get", b"gets"):
        return name + b" " + b" ".join([key] * rng.randint(1, 30)) + b"\r\n"
    if name == b"stats":
        return b"stats " + rng.choice((b"", b"items", b"slabs", b"settings", b"conns", b"detail dump", b"cachedump 1 0", b"sizes", b"reset")) + b"\r\n"
    return name + b"\r\n"


def drain(sock, wait=0.05):
    sock.settimeout(wait)
    got = b""
    try:
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                return got, True
            got += chunk
    except socket.timeout:
        return got, False
    finally:
        sock.settimeout(REPLY_BOUND)


def run_memcached(server, rng, rounds, log):
    sock = socket.create_connection(("127.0.0.1", server.mc_port), timeout=REPLY_BOUND)
    try:
        for index in range(rounds):
            batch = b"".join(mc_line(rng) for _ in range(rng.randint(1, 4)))
            if rng.random() < 0.3:
                batch = mutate(rng, batch, (b"\r\n", b" ", b"noreply", b"\x00"))
            log["last"] = batch
            try:
                sock.sendall(batch)
                got, closed = drain(sock, 0.005)
            except OSError:
                closed = True
                got = b""
            if got and not got.endswith(b"\r\n") and not closed:
                more, closed = drain(sock, 0.2)
                got += more
            if closed:
                sock.close()
                sock = socket.create_connection(("127.0.0.1", server.mc_port), timeout=REPLY_BOUND)
            if index % 200 == 0:
                alive(server)
    finally:
        sock.close()
    alive(server)


EXPR_FUNCTIONS = {"exists": (1, 1), "case": (3, 3), "log": (1, 1), "abs": (1, 1), "ceil": (1, 1), "floor": (1, 1),
                  "log2": (1, 1), "exp": (1, 1), "sqrt": (1, 1), "upper": (1, 1), "lower": (1, 1), "startswith": (2, 2),
                  "contains": (2, 2), "strlen": (1, 1), "substr": (3, 3), "format": (1, 5), "split": (1, 3),
                  "timefmt": (1, 2), "parsetime": (2, 2), "geodistance": (2, 4), "matched_terms": (0, 1), "day": (1, 1),
                  "hour": (1, 1), "minute": (1, 1), "month": (1, 1), "dayofweek": (1, 1), "dayofmonth": (1, 1),
                  "dayofyear": (1, 1), "year": (1, 1), "monthofyear": (1, 1), "nosuch": (0, 2)}
EXPR_OPERATORS = ["+", "-", "*", "/", "%", "^", "==", "!=", "<", "<=", ">", ">=", "&&", "||"]
EXPR_ATOMS = ["@a", "@b", "@t", "@missing", "@x", "1", "-2.5", "1e308", "inf", "-inf", "NULL", "0", "'s'", "\"str\"",
              "'%s-%d'", "'a,b,c'", "\"%Y\"", "''", "'\\''"]


def expr(rng, depth=0):
    if depth > 6 or rng.random() < 0.3:
        return rng.choice(EXPR_ATOMS)
    roll = rng.random()
    if roll < 0.35:
        return "%s %s %s" % (expr(rng, depth + 1), rng.choice(EXPR_OPERATORS), expr(rng, depth + 1))
    if roll < 0.5:
        return "(%s)" % expr(rng, depth + 1)
    if roll < 0.6:
        return rng.choice(["-", "!", "+"]) + expr(rng, depth + 1)
    name = rng.choice(sorted(EXPR_FUNCTIONS))
    low, high = EXPR_FUNCTIONS[name]
    count = rng.randint(low, high) if rng.random() < 0.9 else rng.randint(0, 5)
    return "%s(%s)" % (name, ", ".join(expr(rng, depth + 1) for _ in range(count)))


def run_expression(server, rng, rounds, log):
    client = Client(server.port)
    try:
        client.call("FT.CREATE", "fz", "ON", "HASH", "PREFIX", "1", "fz:", "SCHEMA", "a", "NUMERIC", "SORTABLE",
                    "b", "NUMERIC", "t", "TEXT", "g", "TAG", "loc", "GEO")
        for i in range(20):
            client.call("HSET", "fz:%d" % i, "a", str(i - 5), "b", str(i * 1.5), "t", "word%d text" % (i % 3),
                        "g", "x,y" if i % 2 else "z", "loc", "%f,%f" % (-122 + i * 0.01, 37 + i * 0.01))
        for index in range(rounds):
            first = expr(rng).encode()
            second = expr(rng).encode()
            if rng.random() < 0.3:
                first = mutate(rng, first, (b"(", b")", b"@a", b"'", b",", b"\\"))
            args = ["FT.AGGREGATE", "fz", "*", "LOAD", "4", "@a", "@b", "@t", "@g", "APPLY", first, "AS", "v"]
            if rng.random() < 0.5:
                args += ["FILTER", second]
            if rng.random() < 0.3:
                args += ["GROUPBY", "1", "@v", "REDUCE", "COUNT", "0", "AS", "n"]
            if rng.random() < 0.3:
                args += ["SORTBY", "2", "@v", rng.choice(["ASC", "DESC"])]
            log["last"] = b"\n".join(a if isinstance(a, bytes) else a.encode() for a in args)
            answer = client.call(*args)
            log["errors" if isinstance(answer, Error) else "rows"] = log.get("errors" if isinstance(answer, Error) else "rows", 0) + 1
            if index % 200 == 0:
                alive(server)
    finally:
        client.close()
    alive(server)


def build_values(client):
    client.call("SET", "s:small", "v")
    client.call("SET", "s:int", "12345")
    client.call("SET", "s:big", "x" * 300)
    client.call("RPUSH", "l:small", "a", "b", "1", "-7")
    client.call("RPUSH", "l:big", *["e%d" % i for i in range(300)])
    client.call("SADD", "set:int", "1", "2", "3", "-9")
    client.call("SADD", "set:small", "a", "b", "c")
    client.call("SADD", "set:big", *["m%d" % i for i in range(300)])
    client.call("ZADD", "z:small", "1", "a", "2.5", "b", "-inf", "c")
    client.call("ZADD", "z:big", *[x for i in range(200) for x in (str(i), "m%d" % i)])
    client.call("HSET", "h:small", "f", "v", "n", "1")
    client.call("HSET", "h:big", *[x for i in range(200) for x in ("f%d" % i, "v%d" % i)])
    client.call("HSET", "h:ttl", "f", "v", "g", "w")
    client.call("HPEXPIRE", "h:ttl", "100000", "FIELDS", "1", "f")
    client.call("XADD", "x:stream", "1-1", "a", "1")
    client.call("XADD", "x:stream", "2-1", "b", "2", "c", "3")
    client.call("XGROUP", "CREATE", "x:stream", "grp", "0")
    client.call("XREADGROUP", "GROUP", "grp", "consumer", "COUNT", "1", "STREAMS", "x:stream", ">")
    client.call("PFADD", "hll", "a", "b", "c")
    client.call("JSON.SET", "j:doc", "$", '{"a":[1,2,{"b":"c"}],"d":null}')
    client.call("VADD", "v:set", "VALUES", "3", "0.1", "0.2", "0.3", "e1", "SETATTR", '{"year":1}')
    client.call("VADD", "v:set", "VALUES", "3", "0.3", "0.2", "0.1", "e2")
    payloads = []
    for key in ("s:small", "s:int", "s:big", "l:small", "l:big", "set:int", "set:small", "set:big", "z:small", "z:big",
                "h:small", "h:big", "h:ttl", "x:stream", "hll", "j:doc", "v:set"):
        payload = client.call("DUMP", key)
        if isinstance(payload, bytes) and not isinstance(payload, Error) and payload:
            payloads.append((key, payload))
    return payloads


def reseal(payload):
    body = payload[:-8]
    return body + crc64(body).to_bytes(8, "little")


READS = {b"string": [("GET",), ("STRLEN",)], b"list": [("LRANGE", "0", "-1"), ("LLEN",)],
         b"set": [("SMEMBERS",), ("SCARD",)], b"zset": [("ZRANGE", "0", "-1", "WITHSCORES"), ("ZCARD",)],
         b"hash": [("HGETALL",), ("HTTL", "FIELDS", "1", "f")], b"stream": [("XRANGE", "-", "+"), ("XINFO", "STREAM", "FULL")],
         b"ReJSON-RL": [("JSON.GET", "$")], b"vectorset": [("VCARD",), ("VINFO",), ("VRANDMEMBER", "3")]}


def read_key(client, key):
    kind = client.call("TYPE", key)
    for read in READS.get(kind, []):
        client.call(read[0], key, *read[1:])
    client.call("DUMP", key)
    client.call("MEMORY", "USAGE", key)
    client.call("OBJECT", "ENCODING", key)
    return kind


def read_every_key(client):
    for db in range(16):
        client.call("SELECT", str(db))
        answer = client.call("SCAN", "0", "COUNT", "100000")
        if not isinstance(answer, list) or len(answer) != 2 or not isinstance(answer[1], list):
            raise Failure("SCAN answered %r: an earlier reply sent more or less than it announced" % (answer,))
        for key in answer[1]:
            read_key(client, key)
    client.call("SELECT", "0")


def run_restore(server, rng, rounds, log):
    client = Client(server.port)
    try:
        payloads = build_values(client)
        for key, payload in payloads:
            if reseal(payload) != payload:
                raise Failure("DUMP of %s does not carry the CRC64 this fuzzer computes" % key)
        if not payloads:
            raise Failure("DUMP returned no payloads")
        accepted = 0
        for index in range(rounds):
            key, payload = rng.choice(payloads)
            body = mutate(rng, payload[:-10], (b"\x00", b"\xc0", b"\xc3", b"\xff", b"\x80\x00\x00\x00\x10")) + payload[-10:-8]
            candidate = body + b"\x00" * 8
            sealed = rng.random() < 0.9
            candidate = reseal(candidate)
            if not sealed:
                candidate = candidate[:-1] + bytes([candidate[-1] ^ 1])
            log["last"] = candidate
            answer = client.call("RESTORE", "fz:r", "0", candidate, "REPLACE")
            if not sealed and answer == b"OK" and candidate != payload:
                raise Failure("RESTORE accepted a payload with a wrong checksum")
            if answer == b"OK":
                accepted += 1
                read_key(client, "fz:r")
                if rng.random() < 0.1:
                    client.call("RENAME", "fz:r", "fz:keep:%d" % index)
                else:
                    client.call("DEL", "fz:r")
            if index % 200 == 0:
                alive(server)
        log["accepted"] = accepted
        client.call("DEBUG", "RELOAD")
        read_every_key(client)
    finally:
        client.close()
    alive(server)


def seed_files(binary, port, folder, extra, fill):
    server = Server(binary, port, folder, extra)
    server.start()
    client = Client(port)
    try:
        fill(client)
    finally:
        client.close()
    code = server.stop()
    if code != 0:
        raise Failure("the seed server exited with %s: %s" % (code, server.log_tail()))
    if server.sanitizer_reports():
        raise Failure("the seed server wrote a sanitizer report")


def fill_values(client):
    build_values(client)
    client.call("SELECT", "3")
    client.call("SET", "other", "db")
    client.call("EXPIRE", "other", "100000")


def run_file_loading(binary, port, root, rng, rounds, log, aof):
    seed = root / "seed"
    seed.mkdir(parents=True)
    extra = ["--appendonly", "yes", "--appendfsync", "always", "--aof-use-rdb-preamble", "yes" if rng.random() < 0.5 else "no"] if aof else ["--save", "", "--appendonly", "no"]

    def fill(client):
        fill_values(client)
        if aof:
            client.call("BGREWRITEAOF")
            end = time.monotonic() + START_BOUND
            while time.monotonic() < end:
                text = client.call("INFO", "persistence")
                if b"aof_rewrite_in_progress:0" in text and b"aof_rewrite_scheduled:0" in text:
                    break
                time.sleep(0.05)
            client.call("SET", "after", "rewrite")
            client.call("RPUSH", "l:small", "tail")
            client.call("MULTI")
            client.call("INCR", "s:int")
            client.call("EXEC")
        else:
            client.call("SAVE")
    seed_files(binary, port, seed, extra, fill)
    files = [p for p in seed.rglob("*") if p.is_file() and p.name not in ("server.log",) and "reports" not in p.parts]
    if not files:
        raise Failure("the seed server wrote no data files")
    outcomes = {"loaded": 0, "refused": 0}
    for index in range(rounds):
        folder = root / ("round-%03d" % index)
        shutil.copytree(seed, folder, ignore=shutil.ignore_patterns("server.log", "reports"))
        target = folder / rng.choice(files).relative_to(seed)
        data = target.read_bytes()
        if target.name.endswith(".manifest"):
            changed = mutate(rng, data, (b"file ", b" seq ", b" type b", b" type i", b" type h", b"\n", b"..", b"/"))
        else:
            changed = mutate(rng, data, (b"*3\r\n", b"$-1\r\n", b"\r\n", b"REDIS", b"\xfe\x00", b"\xff"))
            if target.suffix == ".rdb" or data.startswith(b"REDIS"):
                if len(changed) > 8 and rng.random() < 0.8:
                    changed = reseal(changed)
        target.write_bytes(changed)
        log["last"] = changed
        pristine = root / "pristine"
        shutil.rmtree(pristine, ignore_errors=True)
        shutil.copytree(folder, pristine)
        saved = Path(log["keep"]) / ("%s-seed%d-round%d" % ("aof" if aof else "snapshot", log["seed"], index))
        try:
            load_round(binary, port, folder, extra if aof else ["--save", "", "--appendonly", "no"], target, outcomes)
        except (Failure, OSError, EOFError, ValueError) as error:
            shutil.rmtree(saved, ignore_errors=True)
            shutil.copytree(pristine, saved)
            raise Failure("loading a mutated %s failed: %s; the files before loading are in %s" % (target.name, error, saved))
        shutil.rmtree(pristine)
        shutil.rmtree(folder)
    log.update(outcomes)


def load_round(binary, port, folder, extra, target, outcomes):
    server = Server(binary, port, folder, extra)
    server.launch()
    try:
        loaded = server.wait_ready()
        if loaded:
            client = Client(port)
            try:
                client.call("DBSIZE")
                client.call("INFO", "keyspace")
                read_every_key(client)
            finally:
                client.close()
            outcomes["loaded"] += 1
        else:
            outcomes["refused"] += 1
    finally:
        code = server.stop()
    reports = server.sanitizer_reports()
    if reports:
        raise Failure("the server wrote a sanitizer report: %s" % reports[0].read_text(errors="replace")[:3000])
    if loaded and code != 0:
        raise Failure("the server loaded the files and then exited with %s" % code)
    if not loaded and code != 1:
        raise Failure("the server refused the files and exited with %s instead of 1" % code)


def run_target(args, target, ports, work):
    rng = random.Random("%s-%d" % (target, args.seed))
    rounds = args.rounds or DEFAULT_ROUNDS[target] * args.scale
    folder = work / target
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir(parents=True)
    log = {"target": target, "seed": args.seed, "rounds": rounds, "keep": str(args.save or work)}
    print("wire %s seed %d rounds %d" % (target, args.seed, rounds), flush=True)
    started = time.monotonic()
    status = 0
    server = None
    try:
        if target in ("aof", "snapshot-file"):
            run_file_loading(args.server, ports[0], folder, rng, rounds, log, target == "aof")
        else:
            extra = ["--save", "", "--appendonly", "no"]
            if target == "restore-sanitized":
                extra += ["--sanitize-dump-payload", "yes"]
            server = Server(args.server, ports[0], folder / "server", extra, ports[1] if target == "memcached" else None)
            server.folder.mkdir(parents=True)
            server.start()
            runner = {"memcached": run_memcached, "expression": run_expression, "restore": run_restore,
                      "restore-sanitized": run_restore}[target]
            runner(server, rng, rounds, log)
            code = server.stop()
            if code != 0:
                raise Failure("the server exited with %s after the run: %s" % (code, server.log_tail()))
            reports = server.sanitizer_reports()
            if reports:
                raise Failure("the server wrote a sanitizer report: %s" % reports[0].read_text(errors="replace")[:4000])
    except (Failure, OSError, EOFError, ValueError) as error:
        status = 1
        log["error"] = str(error)
        if isinstance(error, TimeoutError):
            log["error"] = "no complete reply within %d s: a reply announced more than it sent, or the server stopped answering" % REPLY_BOUND
        if server is not None and server.process is not None and server.process.poll() is not None:
            log["error"] += "; the server exited with %s: %s" % (server.process.returncode, server.log_tail())
            for report in server.sanitizer_reports()[:1]:
                log["error"] += "\nsanitizer report:\n" + report.read_text(errors="replace")[:4000]
        print("FAIL wire %s seed %d: %s" % (target, args.seed, log["error"]), flush=True)
        if log.get("last") is not None:
            saved = (args.save or work) / ("%s-seed%d-last.bin" % (target, args.seed))
            saved.parent.mkdir(parents=True, exist_ok=True)
            saved.write_bytes(log["last"])
            log["saved"] = str(saved)
            print("saved the last input to %s; base64 %s" % (saved, base64.b64encode(log["last"][:65536]).decode()), flush=True)
    finally:
        if server is not None and server.process is not None:
            server.stop()
    log["seconds"] = round(time.monotonic() - started, 2)
    log["exit_code"] = status
    log.pop("last", None)
    log.pop("keep", None)
    if status == 0:
        print("pass wire %s seed %d: %d rounds, %s s" % (target, args.seed, rounds, log["seconds"]), flush=True)
        if not args.keep:
            shutil.rmtree(folder, ignore_errors=True)
    return log


def port_range(text):
    first, _, last = text.partition("-")
    low, high = int(first), int(last or first)
    if high - low < 1:
        raise argparse.ArgumentTypeError("give at least two ports, as FIRST-LAST")
    return [low, low + 1]


def main():
    parser = argparse.ArgumentParser(description="Seeded mutation fuzzing of the parsers a running Eski server exposes.")
    parser.add_argument("--server", type=Path, required=True, help="Eski binary, built with ./build.sh sanitizer")
    parser.add_argument("--ports", type=port_range, default=os.environ.get("ESKI_FUZZ_PORTS", "6490-6491"),
                        help="two loopback ports as FIRST-LAST")
    parser.add_argument("--target", action="append", choices=TARGETS, help="target to run; repeat it, default every target")
    parser.add_argument("--rounds", type=int, help="inputs per target; each target has its own default")
    parser.add_argument("--scale", type=int, default=1, help="multiply every default budget by this whole number")
    parser.add_argument("--seed", type=int, default=1, help="seed of every random choice, printed with every run")
    parser.add_argument("--work", type=Path, help="folder for server directories; a temporary one by default")
    parser.add_argument("--keep", action="store_true", help="keep the server directories of passing targets")
    parser.add_argument("--save", type=Path, help="folder that receives the last input of a failing target")
    parser.add_argument("--summary", type=Path, help="JSON file that receives one row per target")
    args = parser.parse_args()
    if args.scale < 1 or (args.rounds is not None and args.rounds < 1):
        parser.error("--scale and --rounds must be at least 1")
    if isinstance(args.ports, str):
        args.ports = port_range(args.ports)
    args.server = args.server.resolve()
    if args.save:
        args.save = args.save.resolve()
    if not args.server.is_file():
        parser.error("no server binary at %s" % args.server)
    holder = None
    if args.work:
        work = args.work.resolve()
        work.mkdir(parents=True, exist_ok=True)
    else:
        holder = tempfile.TemporaryDirectory(prefix="eski-wire-fuzz-")
        work = Path(holder.name)
    try:
        rows = [run_target(args, target, args.ports, work) for target in (args.target or TARGETS)]
        if args.summary:
            args.summary.write_text(json.dumps(rows, indent=2) + "\n")
        failed = sum(1 for row in rows if row["exit_code"])
        print("%d of %d wire fuzz targets failed" % (failed, len(rows)), flush=True)
        return 1 if failed else 0
    finally:
        if holder:
            holder.cleanup()


if __name__ == "__main__":
    raise SystemExit(main())
