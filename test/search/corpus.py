import json
import math
from pathlib import Path
import random
import re
import signal
import socket
import struct
import subprocess
import time

WORDS = ("lamp", "rock", "fish", "bird", "door", "road", "ship", "coin", "milk", "wolf", "frog", "harp",
         "moon", "star", "sand", "salt", "wind", "snow", "leaf", "seed", "rain", "iron", "bell", "cart",
         "dust", "fern", "hill", "knot", "lark", "mint", "nest", "pond", "reef", "silk", "tusk", "wren",
         "yarn", "zinc", "sail", "slab")
TAGS = ("red", "blue", "green", "amber", "teal", "plum", "gold", "grey")
CATS = ("alpha", "bravo", "delta", "echo", "golf")
GROUPS = ("north", "south", "east", "west")
TEXT_FIELDS = ("title", "body")
DIM = 8
METRICS = ("L2", "IP", "COSINE")
VECTOR_FIELDS = tuple("v%s_%s" % (kind, metric.lower()) for kind in ("f", "h") for metric in METRICS)
HNSW = {"M": 16, "EF_CONSTRUCTION": 200, "EF_RUNTIME": 200}
LON = (2.0, 2.6)
LAT = (48.6, 49.1)
EARTH = 6372797.560856
K1 = 1.2000000476837158
B = 0.75
SCORE_TOLERANCE = 1e-9
DISTANCE_TOLERANCE = 1e-4
GEO_BAND = 5.0
QUERY_ALPHABET = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@:_ ()|-*\"{}[]$.,=>+")
BLOCKED = re.compile(r"\{\s*;")
BLOCKED_BYTES = re.compile(rb"\{\s*;")


class Error(Exception):
    pass


class Client:
    def __init__(self, port, timeout=60):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.sock.settimeout(timeout)
        self.buf = bytearray()
        self.pos = 0

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass

    def fill(self):
        chunk = self.sock.recv(1 << 20)
        if not chunk:
            raise ConnectionError("connection closed by the server")
        if self.pos > (1 << 20):
            del self.buf[:self.pos]
            self.pos = 0
        self.buf += chunk

    def line(self):
        while True:
            j = self.buf.find(b"\r\n", self.pos)
            if j >= 0:
                out = bytes(self.buf[self.pos:j])
                self.pos = j + 2
                return out
            self.fill()

    def take(self, n):
        while len(self.buf) - self.pos < n:
            self.fill()
        out = bytes(self.buf[self.pos:self.pos + n])
        self.pos += n
        return out

    def read(self):
        head = self.line()
        kind, rest = head[:1], head[1:]
        if kind == b"+":
            return rest
        if kind == b"-":
            return Error(rest.decode("utf-8", "replace"))
        if kind == b":":
            return int(rest)
        if kind == b"$":
            n = int(rest)
            return None if n < 0 else self.take(n + 2)[:-2]
        if kind == b"*":
            n = int(rest)
            return None if n < 0 else [self.read() for _ in range(n)]
        raise ConnectionError("unexpected reply type %r" % head[:40])

    def send(self, commands):
        payload = bytearray()
        for argv in commands:
            payload += b"*%d\r\n" % len(argv)
            for arg in argv:
                arg = arg if isinstance(arg, bytes) else str(arg).encode()
                payload += b"$%d\r\n%s\r\n" % (len(arg), arg)
        self.sock.sendall(payload)

    def call(self, *argv):
        self.send([argv])
        return self.read()

    def ok(self, *argv):
        reply = self.call(*argv)
        if isinstance(reply, Error):
            raise Error("%s -> %s" % (shown(argv), reply))
        return reply

    def pipeline(self, commands):
        replies = []
        for start in range(0, len(commands), 200):
            chunk = commands[start:start + 200]
            self.send(chunk)
            replies += [self.read() for _ in chunk]
        return replies


def shown(argv):
    out = []
    for arg in argv:
        if isinstance(arg, bytes):
            try:
                text = arg.decode("ascii")
                out.append(text if text.isprintable() else "hex:" + arg.hex())
            except UnicodeDecodeError:
                out.append("hex:" + arg.hex())
        else:
            out.append(str(arg))
    return out


def free_port(port):
    with socket.socket() as probe:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        probe.bind(("127.0.0.1", port))
        return probe.getsockname()[1]


def compute_jobs(client):
    for line in client.ok("INFO", "server").decode().splitlines():
        if line.startswith("compute_jobs_submitted:"):
            return int(line.split(":", 1)[1])
    raise Error("INFO server has no compute_jobs_submitted")


def wait_ping(port, process=None, limit=30):
    until = time.monotonic() + limit
    while time.monotonic() < until:
        if process is not None and process.poll() is not None:
            raise RuntimeError("the server exited with %s before answering PING" % process.returncode)
        try:
            client = Client(port, 2)
            try:
                if client.call("PING") == b"PONG":
                    return
            finally:
                client.close()
        except (OSError, ConnectionError):
            pass
        time.sleep(0.05)
    raise RuntimeError("no PING answer on loopback port %s" % port)


class Server:
    def __init__(self, binary, port, folder, extra=()):
        self.binary = Path(binary).resolve()
        self.port = port
        self.folder = Path(folder)
        self.folder.mkdir(parents=True, exist_ok=True)
        self.extra = tuple(map(str, extra))
        self.process = None
        self.log = None
        self.starts = 0

    def start(self, extra=()):
        free_port(self.port)
        self.starts += 1
        self.log = (self.folder / ("server-%d.log" % self.starts)).open("wb")
        argv = [str(self.binary), "--bind", "127.0.0.1", "--port", str(self.port), "--dir", str(self.folder),
                "--memcached-port", "0", *self.extra, *map(str, extra)]
        self.process = subprocess.Popen(argv, cwd=self.folder, stdout=self.log, stderr=subprocess.STDOUT,
                                        stdin=subprocess.DEVNULL)
        wait_ping(self.port, self.process)
        return self.process.pid

    def alive(self):
        return self.process is not None and self.process.poll() is None

    def stop(self, wait=60):
        if self.process is None:
            return None
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGTERM)
            try:
                self.process.wait(timeout=wait)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        code = self.process.returncode
        self.process = None
        if self.log:
            self.log.close()
            self.log = None
        return code

    def shutdown(self, client, mode="NOSAVE"):
        try:
            client.send([("SHUTDOWN", mode)])
            client.read()
        except (OSError, ConnectionError):
            pass
        client.close()
        try:
            self.process.wait(timeout=60)
        finally:
            self.stop()


def f32(x):
    return struct.unpack("<f", struct.pack("<f", x))[0]


def vector_blob(values):
    return struct.pack("<%df" % len(values), *values)


def random_vector(rng):
    return [f32(round(rng.uniform(-1, 1), 3)) for _ in range(DIM)]


def distance(metric, a, b):
    if metric == "L2":
        return sum((x - y) ** 2 for x, y in zip(a, b))
    dot = sum(x * y for x, y in zip(a, b))
    if metric == "IP":
        return 1.0 - dot
    na = math.sqrt(sum(x * x for x in a))
    nb = math.sqrt(sum(y * y for y in b))
    if na == 0 or nb == 0:
        return None
    return 1.0 - dot / (na * nb)


def haversine(lon1, lat1, lon2, lat2):
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = p2 - p1
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * EARTH * math.asin(math.sqrt(a))


def make_doc(rng, extra_field=False):
    doc = {}
    if rng.random() > 0.05:
        doc["title"] = [rng.choice(WORDS) for _ in range(rng.randint(1, 4))]
    if rng.random() > 0.05:
        doc["body"] = [rng.choice(WORDS) for _ in range(rng.randint(3, 12))]
    if extra_field and rng.random() > 0.3:
        doc["extra"] = [rng.choice(WORDS) for _ in range(rng.randint(1, 3))]
    if rng.random() > 0.1:
        doc["tags"] = sorted(set(rng.choice(TAGS) for _ in range(rng.randint(1, 3))))
    doc["cat"] = rng.choice(CATS)
    doc["grp"] = rng.choice(GROUPS)
    doc["n"] = rng.randint(-50, 50) if rng.random() < 0.7 else rng.randint(-100, 100) / 2
    if rng.random() > 0.3:
        doc["m"] = round(rng.uniform(0, 1000), 2)
    if rng.random() > 0.15:
        doc["loc"] = (round(rng.uniform(*LON), 6), round(rng.uniform(*LAT), 6))
    if rng.random() > 0.1:
        doc["vec"] = random_vector(rng)
    return doc


def number_text(value):
    if isinstance(value, int):
        return str(value)
    return repr(float(value))


def hash_fields(doc):
    out = []
    for name in ("title", "body", "extra"):
        if name in doc:
            out += [name, " ".join(doc[name])]
    if "tags" in doc:
        out += ["tags", ",".join(doc["tags"])]
    out += ["cat", doc["cat"], "grp", doc["grp"], "n", number_text(doc["n"])]
    if "m" in doc:
        out += ["m", number_text(doc["m"])]
    if "loc" in doc:
        out += ["loc", "%.6f,%.6f" % doc["loc"]]
    if "vec" in doc:
        blob = vector_blob(doc["vec"])
        for name in VECTOR_FIELDS:
            out += [name, blob]
    return out


def json_value(doc):
    value = {}
    for name in ("title", "body", "extra"):
        if name in doc:
            value[name] = " ".join(doc[name])
    if "tags" in doc:
        value["tags"] = list(doc["tags"])
    value["cat"] = doc["cat"]
    value["grp"] = doc["grp"]
    value["n"] = doc["n"]
    if "m" in doc:
        value["m"] = doc["m"]
    if "loc" in doc:
        value["loc"] = "%.6f,%.6f" % doc["loc"]
    if "vec" in doc:
        for name in VECTOR_FIELDS:
            value[name] = list(doc["vec"])
    return json.dumps(value, separators=(",", ":"))


def write_commands(storage, key, doc):
    if storage == "hash":
        return [("DEL", key), ("HSET", key, *hash_fields(doc))]
    return [("JSON.SET", key, "$", json_value(doc))]


def vector_schema(name, storage):
    kind, metric = name[1], name.split("_")[1].upper()
    head = ["$." + name, "AS", name] if storage == "json" else [name]
    if kind == "f":
        return head + ["VECTOR", "FLAT", 6, "TYPE", "FLOAT32", "DIM", DIM, "DISTANCE_METRIC", metric]
    return head + ["VECTOR", "HNSW", 10, "TYPE", "FLOAT32", "DIM", DIM, "DISTANCE_METRIC", metric,
                   "M", HNSW["M"], "EF_CONSTRUCTION", HNSW["EF_CONSTRUCTION"]]


def field_schema(name, storage):
    path = (lambda p: ["$." + p, "AS", name]) if storage == "json" else (lambda p: [name])
    if name in ("title", "body", "extra"):
        return path(name) + ["TEXT", "NOSTEM"]
    if name == "tags":
        return (["$.tags[*]", "AS", "tags"] if storage == "json" else ["tags"]) + ["TAG"]
    if name in ("cat", "grp"):
        return path(name) + ["TAG"]
    if name in ("n", "m"):
        return path(name) + ["NUMERIC"]
    if name == "loc":
        return path(name) + ["GEO"]
    return vector_schema(name, storage)


BASE_FIELDS = ("title", "body", "tags", "cat", "grp", "n", "m", "loc") + VECTOR_FIELDS


def create_command(index, storage, prefix, fields=BASE_FIELDS):
    argv = ["FT.CREATE", index, "ON", storage.upper(), "PREFIX", 1, prefix, "SCHEMA"]
    for name in fields:
        argv += field_schema(name, storage)
    return argv


def corpus(seed, size):
    rng = random.Random("corpus-%s" % seed)
    return [make_doc(rng) for _ in range(size)]


def tokens(doc, field=None):
    if field is not None:
        return doc.get(field, [])
    out = []
    for name in ("title", "body", "extra"):
        out += doc.get(name, [])
    return out


def num_bound(rng):
    if rng.random() < 0.15:
        return None
    return rng.randint(-120, 120) / 2


def render_number(value):
    if value == int(value):
        return str(int(value))
    return repr(value)


class Grammar:
    def __init__(self, rng, docs, text_fields=TEXT_FIELDS):
        self.rng = rng
        self.docs = docs
        self.text_fields = text_fields

    def word(self):
        return self.rng.choice(WORDS)

    def leaf(self, text_only=False):
        r = self.rng.random()
        if text_only:
            field = self.rng.choice((None,) + self.text_fields)
            return ("term", field, self.word())
        if r < 0.3:
            return ("term", self.rng.choice((None, None) + self.text_fields), self.word())
        if r < 0.38:
            word = self.word()
            return ("prefix", self.rng.choice((None,) + self.text_fields), word[:self.rng.randint(2, 3)])
        if r < 0.45:
            field = self.rng.choice(self.text_fields)
            docs = [d for d in self.docs if len(d.get(field, [])) >= 2]
            pairs = [(d[field][i], d[field][i + 1]) for d in docs for i in range(len(d[field]) - 1)
                     if d[field][i] != d[field][i + 1]]
            if pairs:
                return ("phrase", field, list(self.rng.choice(pairs)))
            first, second = self.rng.sample(WORDS, 2)
            return ("phrase", field, [first, second])
        if r < 0.6:
            field = self.rng.choice(("tags", "tags", "cat", "grp"))
            pool = {"tags": TAGS, "cat": CATS, "grp": GROUPS}[field]
            return ("tag", field, sorted(set(self.rng.choice(pool) for _ in range(self.rng.randint(1, 3)))))
        if r < 0.82:
            field = self.rng.choice(("n", "n", "m"))
            lo, hi = num_bound(self.rng), num_bound(self.rng)
            if field == "m":
                lo = None if lo is None else (lo + 60) * 8
                hi = None if hi is None else (hi + 60) * 8
            if lo is not None and hi is not None and lo > hi:
                lo, hi = hi, lo
            return ("num", field, lo, self.rng.random() < 0.3, hi, self.rng.random() < 0.3)
        lon = round(self.rng.uniform(*LON), 4)
        lat = round(self.rng.uniform(*LAT), 4)
        radius = self.rng.choice((2, 5, 8, 12, 20))
        unit = self.rng.choice(("km", "m"))
        return ("geo", "loc", lon, lat, radius * 1000 if unit == "m" else radius, unit)

    def tree(self, depth=0, text_only=False):
        r = self.rng.random()
        if depth >= 3 or r < 0.4:
            node = self.leaf(text_only)
        elif r < 0.7:
            node = ("and", [self.tree(depth + 1, text_only) for _ in range(self.rng.randint(2, 3))])
        else:
            node = ("or", [self.tree(depth + 1, text_only) for _ in range(self.rng.randint(2, 3))])
        if depth > 0 and node[0] != "all" and self.rng.random() < 0.15:
            node = ("not", node)
        return node

    def query(self, text_only=False):
        node = self.tree(0, text_only)
        if node[0] == "or" and self.rng.random() < 0.3:
            node = ("and", [node, ("not", self.leaf(text_only))])
        return node


def render(node):
    kind = node[0]
    if kind == "all":
        return "*"
    if kind == "term":
        return ("@%s:%s" % (node[1], node[2])) if node[1] else node[2]
    if kind == "prefix":
        return ("@%s:%s*" % (node[1], node[2])) if node[1] else node[2] + "*"
    if kind == "phrase":
        return '@%s:"%s"' % (node[1], " ".join(node[2]))
    if kind == "tag":
        return "@%s:{%s}" % (node[1], " | ".join(node[2]))
    if kind == "num":
        _, field, lo, lo_x, hi, hi_x = node
        left = "-inf" if lo is None else ("(" if lo_x else "") + render_number(lo)
        right = "+inf" if hi is None else ("(" if hi_x else "") + render_number(hi)
        return "@%s:[%s %s]" % (field, left, right)
    if kind == "geo":
        return "@%s:[%s %s %s %s]" % (node[1], node[2], node[3], node[4], node[5])
    if kind == "not":
        inner = render(node[1])
        return "(-" + (inner if node[1][0] in ("and", "or") else "(" + inner + ")") + ")"
    if kind == "and":
        parts = [render(child) for child in node[1]]
        return "(" + " ".join([p for p in parts if "@" not in p] + [p for p in parts if "@" in p]) + ")"
    if kind == "or":
        parts = [render(child) for child in node[1]]
        return "(" + " | ".join([p for p in parts if "@" in p] + [p for p in parts if "@" not in p]) + ")"
    raise ValueError(kind)


def guard_query(text):
    if not set(text) <= QUERY_ALPHABET or ";" in text or BLOCKED.search(text):
        raise ValueError("generated query outside the generator's alphabet: %r" % text)
    return text


def match(node, doc):
    kind = node[0]
    if kind == "all":
        return True
    if kind == "term":
        return node[2] in tokens(doc, node[1])
    if kind == "prefix":
        return any(t.startswith(node[2]) for t in tokens(doc, node[1]))
    if kind == "phrase":
        if not all(word in doc.get(node[1], []) for word in node[2]):
            return False
        seq = tokens(doc)
        return any(seq[i:i + len(node[2])] == node[2] for i in range(len(seq) - len(node[2]) + 1))
    if kind == "tag":
        value = doc.get(node[1])
        values = value if isinstance(value, list) else [] if value is None else [value]
        return any(v in node[2] for v in values)
    if kind == "num":
        _, field, lo, lo_x, hi, hi_x = node
        if field not in doc:
            return False
        v = doc[field]
        if lo is not None and (v <= lo if lo_x else v < lo):
            return False
        if hi is not None and (v >= hi if hi_x else v > hi):
            return False
        return True
    if kind == "geo":
        if "loc" not in doc:
            return False
        radius = node[4] * (1000 if node[5] == "km" else 1)
        d = haversine(doc["loc"][0], doc["loc"][1], node[2], node[3])
        if abs(d - radius) <= GEO_BAND:
            return None
        return d <= radius
    if kind == "not":
        inner = match(node[1], doc)
        return None if inner is None else not inner
    if kind == "and":
        values = [match(child, doc) for child in node[1]]
        if False in values:
            return False
        return None if None in values else True
    if kind == "or":
        values = [match(child, doc) for child in node[1]]
        if True in values:
            return True
        return None if None in values else False
    raise ValueError(kind)


def text_only(node):
    kind = node[0]
    if kind == "term":
        return True
    if kind == "not":
        return text_only(node[1])
    if kind in ("and", "or"):
        return all(text_only(child) for child in node[1])
    return False


class Stats:
    def __init__(self, docs):
        self.docs = docs
        self.n_docs = len(docs)
        self.lengths = [len(tokens(d)) for d in docs]
        self.avgdl = sum(self.lengths) / self.n_docs if self.n_docs else 0.0
        self.frequency = {}
        for d in docs:
            for t in set(tokens(d)):
                self.frequency[t] = self.frequency.get(t, 0) + 1

    def idf(self, term):
        n = self.frequency.get(term, 0)
        return math.log(1 + (self.n_docs - n + 0.5) / (n + 0.5))

    def term(self, term, index):
        doc = self.docs[index]
        f = tokens(doc).count(term)
        dl = self.lengths[index]
        return 1.0 * self.idf(term) * f * (K1 + 1) / (f + K1 * (1 - B + B * dl / self.avgdl))

    def score(self, node, index):
        doc = self.docs[index]
        kind = node[0]
        if kind == "term":
            return self.term(node[2], index) if match(node, doc) else 0.0
        if kind == "not":
            return 0.0
        if kind == "and":
            return sum(self.score(child, index) for child in node[1])
        if kind == "or":
            return sum(self.score(child, index) for child in node[1] if match(child, doc))
        raise ValueError(kind)

    def wildcard(self, index):
        dl = self.lengths[index]
        return 1.0 * 1.0 * 1.0 * (K1 + 1) / (1.0 + K1 * (1 - B + B * dl / self.avgdl))


def close(a, b, tolerance):
    return abs(a - b) <= tolerance * max(1.0, abs(a), abs(b))


def search_pairs(reply, with_scores):
    if isinstance(reply, Error) or not isinstance(reply, list) or not reply or not isinstance(reply[0], int):
        raise Error("not a search reply: %r" % (reply,))
    items = reply[1:]
    step = 2 if with_scores else 1
    if len(items) % step:
        raise Error("search reply has an odd shape")
    keys = [items[i].decode() for i in range(0, len(items), step)]
    scores = [float(items[i + 1]) for i in range(0, len(items), step)] if with_scores else None
    return reply[0], keys, scores


def field_rows(reply):
    if isinstance(reply, Error) or not isinstance(reply, list) or not reply:
        raise Error("not a search reply: %r" % (reply,))
    rows = []
    for i in range(1, len(reply), 2):
        values = reply[i + 1] or []
        rows.append((reply[i].decode(), {values[j].decode(): values[j + 1] for j in range(0, len(values), 2)}))
    return reply[0], rows


def aggregate_rows(reply):
    if isinstance(reply, Error) or not isinstance(reply, list) or not reply:
        raise Error("not an aggregate reply: %r" % (reply,))
    rows = []
    for row in reply[1:]:
        rows.append({row[j].decode(): row[j + 1] for j in range(0, len(row), 2)})
    return rows


def pick_query_vector(rng, docs):
    with_vectors = [d["vec"] for d in docs if "vec" in d]
    while True:
        if with_vectors and rng.random() < 0.5:
            base = rng.choice(with_vectors)
            vector = [f32(x + rng.uniform(-0.05, 0.05)) for x in base]
        else:
            vector = random_vector(rng)
        if not BLOCKED_BYTES.search(vector_blob(vector)):
            return vector


def exact_neighbours(docs, keys, metric, vector, eligible):
    out = []
    for i, doc in enumerate(docs):
        if "vec" not in doc or not eligible(i):
            continue
        d = distance(metric, doc["vec"], vector)
        if d is not None:
            out.append((d, keys[i]))
    out.sort()
    return out


def check_knn(expected, got_keys, got_distances, k):
    problems = []
    want = expected[:k]
    if len(got_keys) != len(want):
        problems.append("returned %d rows where %d are expected" % (len(got_keys), len(want)))
    if not want:
        return problems
    cut = want[-1][0]
    exact = {key: d for d, key in expected}
    must = {key for d, key in want if d < cut - DISTANCE_TOLERANCE}
    allowed = {key for d, key in expected if d <= cut + DISTANCE_TOLERANCE}
    missing = sorted(must - set(got_keys))
    extra = sorted(set(got_keys) - allowed)
    if missing:
        problems.append("missing nearest keys %s" % missing[:10])
    if extra:
        problems.append("keys outside the k nearest %s" % extra[:10])
    for key, d in zip(got_keys, got_distances):
        if key in exact and not close(d, exact[key], DISTANCE_TOLERANCE):
            problems.append("distance of %s is %r, exact %r" % (key, d, exact[key]))
            break
    if any(a > b + DISTANCE_TOLERANCE for a, b in zip(got_distances, got_distances[1:])):
        problems.append("distances are not in ascending order")
    return problems


def check_range(expected, got_keys, got_distances, radius):
    problems = []
    exact = {key: d for d, key in expected}
    must = {key for d, key in expected if d < radius - DISTANCE_TOLERANCE}
    allowed = {key for d, key in expected if d <= radius + DISTANCE_TOLERANCE}
    missing = sorted(must - set(got_keys))
    extra = sorted(set(got_keys) - allowed)
    if missing:
        problems.append("missing keys within the radius %s" % missing[:10])
    if extra:
        problems.append("keys outside the radius %s" % extra[:10])
    for key, d in zip(got_keys, got_distances):
        if key in exact and not close(d, exact[key], DISTANCE_TOLERANCE):
            problems.append("distance of %s is %r, exact %r" % (key, d, exact[key]))
            break
    return problems


def aggregate_query(rng, grammar, docs):
    base = plain_filter(grammar, docs) if rng.random() < 0.6 else ("all",)
    shape = rng.randrange(3)
    if shape == 0:
        field = rng.choice(("cat", "grp"))
        other = "grp" if field == "cat" else "cat"
        threshold = rng.randint(1, 4)
        argv = ["LOAD", 4, "@cat", "@grp", "@n", "@m", "GROUPBY", 1, "@" + field,
                "REDUCE", "COUNT", 0, "AS", "c", "REDUCE", "SUM", 1, "@n", "AS", "s",
                "REDUCE", "MIN", 1, "@n", "AS", "lo", "REDUCE", "MAX", 1, "@n", "AS", "hi",
                "REDUCE", "AVG", 1, "@n", "AS", "av", "REDUCE", "COUNT_DISTINCT", 1, "@" + other, "AS", "d",
                "APPLY", "@s * 2 + 1", "AS", "x", "FILTER", "@c >= %d" % threshold,
                "SORTBY", 4, "@c", "DESC", "@" + field, "ASC", "LIMIT", 0, rng.choice((2, 3, 100))]
        return base, ("group", field, other, threshold, argv[-1]), argv
    if shape == 1:
        mult, add, floor = rng.randint(2, 5), rng.randint(-10, 10), rng.randint(-50, 50)
        limit = rng.choice((5, 20, 1000))
        argv = ["LOAD", 1, "@n", "APPLY", "@n * %d + %d" % (mult, add), "AS", "y", "FILTER", "@y > %d" % floor,
                "SORTBY", 2, "@y", rng.choice(("ASC", "DESC")), "LIMIT", 0, limit]
        return base, ("apply", mult, add, floor, argv[-4], limit), argv
    argv = ["GROUPBY", 1, "@grp", "REDUCE", "COUNT", 0, "AS", "c", "REDUCE", "SUM", 1, "@m", "AS", "s",
            "SORTBY", 2, "@grp", "ASC", "LIMIT", 0, 100]
    return base, ("grp-sum",), argv


def expected_aggregate(docs, matched, spec):
    rows = [docs[i] for i in matched]
    if spec[0] == "group":
        _, field, other, threshold, limit = spec
        groups = {}
        for d in rows:
            groups.setdefault(d[field], []).append(d)
        out = []
        for value, members in groups.items():
            ns = [d["n"] for d in members]
            s = float(sum(ns))
            out.append({field: value, "c": len(members), "s": s, "lo": float(min(ns)), "hi": float(max(ns)),
                        "av": s / len(members), "d": len({d[other] for d in members}), "x": s * 2 + 1})
        out = [row for row in out if row["c"] >= threshold]
        out.sort(key=lambda row: (-row["c"], row[field]))
        return out[:limit]
    if spec[0] == "apply":
        _, mult, add, floor, order, limit = spec
        values = [d["n"] * mult + add for d in rows]
        values = [v for v in values if v > floor]
        values.sort(reverse=order == "DESC")
        return values[:limit]
    groups = {}
    for d in rows:
        entry = groups.setdefault(d["grp"], [0, []])
        entry[0] += 1
        if "m" in d:
            entry[1].append(d["m"])
    return [{"grp": g, "c": v[0], "s": float(sum(v[1])) if v[1] else math.nan} for g, v in sorted(groups.items())]


def compare_aggregate(spec, expected, rows):
    problems = []
    if spec[0] == "apply":
        got = []
        for row in rows:
            if "y" not in row or "n" not in row:
                problems.append("row without y or n: %r" % row)
                continue
            y, n = float(row["y"]), float(row["n"])
            if not close(y, n * spec[1] + spec[2], 1e-9):
                problems.append("row y %r does not follow from n %r" % (y, n))
            got.append(y)
        if len(got) != len(expected) or any(not close(a, b, 1e-9) for a, b in zip(got, expected)):
            problems.append("y sequence %r, expected %r" % (got[:20], expected[:20]))
        return problems
    if len(rows) != len(expected):
        problems.append("%d rows where %d are expected" % (len(rows), len(expected)))
    for want, row in zip(expected, rows):
        for name, value in want.items():
            if name not in row:
                problems.append("row %r misses %s" % (row, name))
            elif isinstance(value, str):
                if row[name].decode() != value:
                    problems.append("%s is %r, expected %r" % (name, row[name], value))
            elif math.isnan(value):
                if not math.isnan(float(row[name])):
                    problems.append("%s is %r, expected nan in %r" % (name, row[name], want))
            elif not close(float(row[name]), float(value), 1e-9):
                problems.append("%s is %r, expected %r in %r" % (name, row[name], value, want))
        if problems:
            break
    return problems


def knn_text(filter_text, field, k):
    runtime = " EF_RUNTIME %d" % HNSW["EF_RUNTIME"] if field[1] == "h" else ""
    return "%s=>[KNN %d @%s $v%s AS dist]" % (filter_text, k, field, runtime)


def range_text(field, filter_text=None):
    clause = "@%s:[VECTOR_RANGE $r $v]=>{$YIELD_DISTANCE_AS: dist}" % field
    return clause if filter_text is None else "%s %s" % (filter_text, clause)


def plain_filter(grammar, docs, tries=8):
    for _ in range(tries):
        node = grammar.query()
        if all(match(node, d) is not None for d in docs):
            return node
    return ("all",)


def cases(seed, docs, storage, index, count):
    rng = random.Random("cases-%s-%s-%d" % (seed, storage, count))
    grammar = Grammar(rng, docs)
    limit = max(1000, len(docs))
    out = []
    for i in range(count):
        r = rng.random()
        if r < 0.45:
            node = grammar.query()
            text = guard_query(render(node))
            argv = ["FT.SEARCH", index, text, "NOCONTENT", "LIMIT", 0, limit, "DIALECT", 2]
            out.append({"kind": "filter", "node": node, "argv": argv})
        elif r < 0.6:
            node = grammar.query(text_only=True)
            text = guard_query(render(node))
            argv = ["FT.SEARCH", index, text, "NOCONTENT", "WITHSCORES", "LIMIT", 0, limit, "DIALECT", 2]
            out.append({"kind": "scored", "node": node, "argv": argv})
        elif r < 0.65:
            node = plain_filter(grammar, docs)
            order = rng.choice(("ASC", "DESC"))
            text = guard_query(render(node))
            argv = ["FT.SEARCH", index, text, "RETURN", 1, "n", "SORTBY", "n", order, "LIMIT", 0, limit, "DIALECT", 2]
            out.append({"kind": "sorted", "node": node, "order": order, "argv": argv})
        elif r < 0.82:
            metric = rng.choice(METRICS)
            filtered = rng.random() < 0.4
            node = plain_filter(grammar, docs) if filtered else ("all",)
            if node[0] == "all":
                filter_text = "*"
            else:
                filter_text = render(node)
                filter_text = filter_text if filter_text.startswith("(") else "(" + filter_text + ")"
            k = rng.randint(1, 20)
            vector = pick_query_vector(rng, docs)
            for kind in ("f", "h"):
                field = "v%s_%s" % (kind, metric.lower())
                text = guard_query(knn_text(filter_text, field, k))
                argv = ["FT.SEARCH", index, text, "PARAMS", 2, "v", vector_blob(vector), "SORTBY", "dist",
                        "RETURN", 1, "dist", "LIMIT", 0, k, "DIALECT", 2]
                out.append({"kind": "knn-" + ("flat" if kind == "f" else "hnsw"), "metric": metric, "node": node,
                            "k": k, "vector": vector, "group": i, "argv": argv})
        elif r < 0.9:
            metric = rng.choice(METRICS)
            vector = pick_query_vector(rng, docs)
            exact = exact_neighbours(docs, list(range(len(docs))), metric, vector, lambda j: True)
            positive = [d for d, _ in exact if d > 0.01]
            if not positive:
                continue
            j = rng.randint(0, min(30, len(positive) - 1))
            radius = round(positive[j] + 0.0005, 4)
            if any(abs(d - radius) <= DISTANCE_TOLERANCE * 2 for d, _ in exact):
                radius = round(radius + 0.0021, 4)
            filtered = rng.random() < 0.3
            node = plain_filter(grammar, docs) if filtered else ("all",)
            filter_text = None
            if node[0] != "all":
                filter_text = render(node)
                filter_text = filter_text if filter_text.startswith("(") else "(" + filter_text + ")"
            for kind in ("f", "h"):
                field = "v%s_%s" % (kind, metric.lower())
                text = guard_query(range_text(field, filter_text))
                argv = ["FT.SEARCH", index, text, "PARAMS", 4, "r", repr(radius), "v", vector_blob(vector),
                        "SORTBY", "dist", "RETURN", 1, "dist", "LIMIT", 0, limit, "DIALECT", 2]
                out.append({"kind": "range-" + ("flat" if kind == "f" else "hnsw"), "metric": metric, "node": node,
                            "radius": radius, "vector": vector, "group": i, "argv": argv})
        else:
            node, spec, tail = aggregate_query(rng, grammar, docs)
            argv = ["FT.AGGREGATE", index, guard_query(render(node)), *tail, "DIALECT", 2]
            out.append({"kind": "aggregate", "node": node, "spec": spec, "argv": argv})
    return out
