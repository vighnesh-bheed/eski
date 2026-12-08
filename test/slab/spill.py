import argparse
import json
import os
from pathlib import Path
import resource
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/rdb"))
import resp

LIMIT = 2 << 20
SLOT = 19
CLASSES = tuple(range(8, 129, 8)) + (160, 192, 224, 256, 320, 384, 448, 512, 640, 768, 896, 1024, 1280, 1536, 1792, 2048, 2560, 3072, 3584, 4096)
OOM = "OOM command not allowed when used memory > 'maxmemory'."
OOM_LABEL = "OOM command not allowed when used memory > 'label-quota'."
OOM_OWNER = "OOM command not allowed when used memory > 'owner-quota'."
REPORTS = (b"AddressSanitizer", b"LeakSanitizer", b"ThreadSanitizer")
BUILD_FLAGS = {"none": ["-o:speed"], "address": ["-debug", "-sanitize:address"], "thread": ["-debug", "-sanitize:thread"]}
checks = 0


def expect(condition, message):
    global checks
    checks += 1
    if not condition:
        raise AssertionError(message)


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def cell(length):
    return next(size for size in CLASSES if size >= length)


def table_charge(live):
    if live == 0:
        return 0
    capacity = 16
    while live > capacity - capacity // 8:
        capacity *= 2
    return (((capacity + 63) & ~63) + capacity * 18 + 4095) & ~4095


def small_value(i):
    if i % 11 == 0:
        return b"%d" % (10 ** 12 + i)
    stem = b"%08d|" % i
    return (stem * 15)[:8 + (i * 37) % 121]


def wide_value(i):
    stem = b"wide%06d/" % i
    return (stem * 410)[:129 + (i * 211) % 3968]


def encoding(value):
    if len(value) <= 20 and value.isdigit() and (value == b"0" or not value.startswith(b"0")):
        return b"int"
    return b"embstr" if len(value) <= 44 else b"raw"


def info(client, section, prefix=()):
    text = client.check(*prefix, "INFO", section).decode()
    return dict(line.split(":", 1) for line in text.splitlines() if ":" in line)


def dataset_bytes(client, prefix=()):
    reply = client.check(*prefix, "MEMORY", "STATS")
    return dict(zip(reply[::2], reply[1::2]))[b"dataset.bytes"]


def batches(items, size=500):
    for start in range(0, len(items), size):
        yield items[start:start + size]


def run_all(client, commands):
    replies = []
    for chunk in batches(commands):
        replies.extend(client.pipeline(chunk))
    return replies


def fill(client, pairs, prefix=()):
    replies = run_all(client, [prefix + ("SET", key, value) for key, value in pairs])
    expect(replies == ["OK"] * len(pairs), "every SET past the slab ceiling answers OK")


def verify(client, model, prefix=()):
    keys = sorted(model)
    replies = run_all(client, [prefix + ("GET", key) for key in keys])
    wrong = [key for key, reply in zip(keys, replies) if reply != model[key]]
    expect(not wrong, "%d of %d values differ from the model, first %r" % (len(wrong), len(keys), wrong[:1]))


def usages(client, keys, prefix=()):
    return run_all(client, [prefix + ("MEMORY", "USAGE", key) for key in keys])


def wait_for(predicate, label, timeout=120):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.02)
    raise AssertionError("timed out waiting for " + label)


class Node:
    def __init__(self, binary, directory, port, arguments=(), address_space=0):
        self.binary = str(binary)
        self.directory = Path(directory)
        self.directory.mkdir(parents=True, exist_ok=True)
        self.port = port
        self.arguments = [str(argument) for argument in arguments]
        self.address_space = address_space
        self.process = None
        self.clients = []

    def limit(self):
        hard = resource.getrlimit(resource.RLIMIT_AS)[1]
        resource.setrlimit(resource.RLIMIT_AS, (self.address_space, hard))

    def start(self, appendonly="no"):
        command = [self.binary, "--bind", "127.0.0.1", "--port", str(self.port), "--dir", str(self.directory), "--save", "",
                   "--appendonly", appendonly, "--enable-debug-command", "yes"] + self.arguments
        with (self.directory / "server.log").open("ab") as log:
            self.process = subprocess.Popen(command, cwd=self.directory, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                                            preexec_fn=self.limit if self.address_space else None)
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                raise AssertionError("the server exited during startup with status %s" % self.process.returncode)
            try:
                client = resp.Client(self.port)
            except OSError:
                time.sleep(0.02)
                continue
            reply = client.call("PING")
            if reply == "PONG":
                self.clients.append(client)
                return client
            client.close()
            time.sleep(0.02)
        raise AssertionError("the server did not become ready")

    def connect(self):
        client = resp.Client(self.port)
        self.clients.append(client)
        return client

    def log(self):
        path = self.directory / "server.log"
        return path.read_bytes() if path.exists() else b""

    def alive(self):
        expect(self.process.poll() is None, "the server is still running")

    def stop(self):
        for client in self.clients:
            client.close()
        self.clients.clear()
        if self.process is None:
            return
        process, self.process = self.process, None
        if process.poll() is None:
            process.send_signal(signal.SIGTERM)
            try:
                process.wait(timeout=120)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
                raise AssertionError("the server did not stop on SIGTERM")
        expect(process.returncode == 0, "the server stopped with status %s" % process.returncode)
        expect(not any(name in self.log() for name in REPORTS), "the server log holds a sanitizer report")

    def kill(self):
        for client in self.clients:
            client.close()
        self.clients.clear()
        if self.process is not None and self.process.poll() is None:
            self.process.kill()
            self.process.wait()
        self.process = None


class Run:
    def __init__(self, arguments, work, limit_binary):
        self.server = arguments.server.resolve()
        self.limit_binary = limit_binary
        self.sanitizer = arguments.sanitizer
        self.threads = arguments.keyspace_threads
        self.port = arguments.port
        self.work = work
        self.nodes = []
        self.figures = {}

    def node(self, name, binary=None, arguments=(), offset=0, address_space=0):
        node = Node(binary or self.limit_binary, self.work / name, self.port + offset if self.port else free_port(),
                    ("--keyspace-threads", self.threads) + tuple(arguments), address_space)
        self.nodes.append(node)
        return node


def strings_at_ceiling(run):
    node = run.node("strings")
    client = node.start()
    expect(dataset_bytes(client) == 0, "an empty server holds no dataset bytes")
    count = 40000
    keys = [b"key:%012d" % i for i in range(count)]
    model = {key: small_value(i) for i, key in enumerate(keys)}
    fill(client, [(key, model[key]) for key in keys])
    node.alive()
    expect(client.check("DBSIZE") == count, "every key written past the ceiling is present")
    for protocol in (3, 2):
        client.check("HELLO", protocol)
        verify(client, model)
    used = usages(client, keys)
    slab = [SLOT + cell(len(key)) + cell(len(model[key])) for key in keys]
    expect(all(seen >= cells for seen, cells in zip(used, slab)), "no key reports less than its slab cells")
    spilled = [key for key, seen, cells in zip(keys, used, slab) if seen > cells]
    expect(used[0] == slab[0] and count // 4 <= len(spilled) < count, "the first keys sit in slab cells and %d later keys spilled" % len(spilled))
    expect(dataset_bytes(client) == sum(used) - SLOT * count, "the dataset bytes equal the bytes of every key and value, spilled or not")
    resident = [key for key, seen, cells in zip(keys, used, slab) if seen == cells]
    sample = resident[:200] + spilled[:200] + spilled[-200:]
    replies = run_all(client, [("OBJECT", "ENCODING", key) for key in sample])
    expect(replies == [encoding(model[key]) for key in sample], "a spilled value reports the encoding of a slab value")
    expect(set(run_all(client, [("TYPE", key) for key in sample])) == {"string"}, "a spilled value is a string")
    expect(run_all(client, [("STRLEN", key) for key in sample]) == [len(model[key]) for key in sample], "a spilled value reports its length")
    run.figures["strings_spilled"] = len(spilled)

    tail = bytes(range(256)) * 2
    touched = resident[:50] + spilled[:50] + spilled[-50:]
    replies = run_all(client, [("APPEND", key, tail[:1 + i % 300]) for i, key in enumerate(touched)])
    for i, key in enumerate(touched):
        model[key] += tail[:1 + i % 300]
    expect(replies == [len(model[key]) for key in touched], "APPEND at the ceiling answers the new length")
    ranged = resident[50:80] + spilled[50:80]
    replies = run_all(client, [("SETRANGE", key, 200 + i, b"patch") for i, key in enumerate(ranged)])
    for i, key in enumerate(ranged):
        model[key] = model[key].ljust(200 + i, b"\x00")[:200 + i] + b"patch" + model[key][205 + i:]
    expect(replies == [len(model[key]) for key in ranged], "SETRANGE at the ceiling answers the new length")
    numbers = [key for key in resident[80:400] + spilled[80:400] if encoding(model[key]) == b"int"]
    expect(len(numbers) >= 20, "the fixture holds integer strings in both forms")
    replies = run_all(client, [("INCRBY", key, 7) for key in numbers])
    for key in numbers:
        model[key] = b"%d" % (int(model[key]) + 7)
    expect(replies == [int(model[key]) for key in numbers], "INCRBY on a spilled integer string answers the sum")
    swapped = resident[400:420] + spilled[400:420]
    for key in swapped:
        client.check("SET", key, b"tiny")
        client.check("SET", key, b"grown-" + key * 9)
        model[key] = b"grown-" + key * 9
    renamed = spilled[420:440] + resident[420:440]
    for key in renamed:
        fresh = b"renamed:" + key
        expect(client.check("RENAME", key, fresh) == "OK", "RENAME at the ceiling succeeds")
        model[fresh] = model.pop(key)
    copied = spilled[440:460] + resident[440:460]
    for key in copied:
        fresh = b"copied:" + key
        expect(client.check("COPY", key, fresh) == 1, "COPY at the ceiling succeeds")
        model[fresh] = model[key]
    taken = spilled[460:470]
    expect(run_all(client, [("GETDEL", key) for key in taken]) == [model.pop(key) for key in taken], "GETDEL returns and removes a spilled value")
    wide = {b"wide:%08d" % i: wide_value(i) for i in range(300)}
    fill(client, list(wide.items()))
    model.update(wide)
    grown = sorted(wide)[:40]
    replies = run_all(client, [("APPEND", key, tail * 9) for key in grown])
    for key in grown:
        model[key] += tail * 9
    expect(replies == [len(model[key]) for key in grown] and all(len(model[key]) > 4096 for key in grown), "APPEND grows a spilled value past the slab maximum")
    for key in grown[:20]:
        client.check("SET", key, model[key][:90])
        model[key] = model[key][:90]
    verify(client, model)
    node.alive()
    if run.threads:
        expect(int(info(client, "server")["keyspace_jobs_submitted"]) > 0, "keyspace workers took writes whose values were imported at the ceiling")
    born = {b"born:%011d" % i: small_value(i + 4) for i in range(400)}
    expect(run_all(client, [("SET", key, value, "PX", 3600000) for key, value in born.items()]) == ["OK"] * len(born), "SET with a deadline at the ceiling succeeds")
    expect(all(0 < left <= 3600000 for left in run_all(client, [("PTTL", key) for key in born])), "keys born with a deadline at the ceiling keep it")
    model.update(born)
    client.check("SELECT", 1)
    elsewhere = {b"else:%011d" % i: small_value(i + 6) for i in range(count)}
    fill(client, list(elsewhere.items()))
    client.check("SELECT", 0)
    moved = [key for key in resident[800:860] + spilled[800:860] if key in model]
    expect(run_all(client, [("MOVE", key, 1) for key in moved]) == [1] * len(moved), "MOVE into a database whose slab is full succeeds")
    for key in moved:
        elsewhere[key] = model.pop(key)
    client.check("SELECT", 1)
    verify(client, elsewhere)
    expect(client.check("FLUSHDB", "SYNC") == "OK", "FLUSHDB releases a database of spilled keys")
    client.check("SELECT", 0)
    verify(client, model)
    wait_for(lambda: dataset_bytes(client) == sum(usages(client, sorted(model))) - SLOT * len(model), "the flushed database's bytes")

    probe = spilled[500]
    payload = client.check("DUMP", probe)
    expect(client.check("RESTORE", b"restored:" + probe, 0, payload) == "OK", "RESTORE at the ceiling succeeds")
    model[b"restored:" + probe] = model[probe]
    expect(client.check("RESTORE", spilled[501], 0, payload, "REPLACE") == "OK", "RESTORE REPLACE over a spilled key succeeds")
    model[spilled[501]] = model[probe]

    timed = resident[600:700] + spilled[600:700]
    expect(run_all(client, [("PEXPIRE", key, 3600000) for key in timed]) == [1] * len(timed), "a deadline is set on slab and spilled keys")
    expect(all(0 < left <= 3600000 for left in run_all(client, [("PTTL", key) for key in timed])), "timed keys report their time to live")
    expect(run_all(client, [("PERSIST", key) for key in timed[::2]]) == [1] * len(timed[::2]), "PERSIST clears deadlines at the ceiling")
    expect(set(run_all(client, [("TTL", key) for key in timed[::2]])) == {-1}, "persisted keys have no deadline")
    kept = timed[1::2]
    deadlines = dict(zip(kept, run_all(client, [("PEXPIRETIME", key) for key in kept])))
    lapsing = resident[700:760] + spilled[700:760]
    expect(run_all(client, [("PEXPIRE", key, 150) for key in lapsing]) == [1] * len(lapsing), "short deadlines are set")
    time.sleep(0.6)
    expect(run_all(client, [("GET", key) for key in lapsing]) == [None] * len(lapsing), "spilled and slab keys expire")
    expect(set(run_all(client, [("TTL", key) for key in lapsing])) == {-2}, "expired keys are gone")
    for key in lapsing:
        del model[key]
    expect(client.check("DBSIZE") == len(model), "the key count follows the model after expiry")
    names = sorted(model)
    used = usages(client, names)
    expect(dataset_bytes(client) == sum(used) - SLOT * len(names), "the dataset bytes stay exact after rewrites, appends, renames and expiry")

    digest = client.check("DEBUG", "DIGEST")
    expect(client.check("DEBUG", "RELOAD") == "OK", "DEBUG RELOAD succeeds with spilled keys")
    expect(client.check("DEBUG", "DIGEST") == digest, "the dataset digest survives DEBUG RELOAD")
    verify(client, model)
    expect(run_all(client, [("PEXPIRETIME", key) for key in kept]) == [deadlines[key] for key in kept], "deadlines survive DEBUG RELOAD")
    expect(client.check("SAVE") == "OK", "SAVE succeeds with spilled keys")
    node.stop()
    client = node.start()
    expect(client.check("DBSIZE") == len(model) and client.check("DEBUG", "DIGEST") == digest, "a restart loads the snapshot to the same dataset")
    verify(client, model)

    expect(client.check("CONFIG", "SET", "appendonly", "yes") == "OK", "the append-only file is switched on")
    wait_for(lambda: (row := info(client, "persistence"))["aof_rewrite_in_progress"] == "0" and row["aof_enabled"] == "1" and row["aof_last_bgrewrite_status"] == "ok", "the first rewrite")
    logged = {b"logged:%08d" % i: small_value(i + 7) for i in range(4000)}
    fill(client, list(logged.items()))
    model.update(logged)
    more = sorted(logged)[:200]
    run_all(client, [("APPEND", key, b"+log") for key in more])
    for key in more:
        model[key] += b"+log"
    gone = sorted(logged)[200:300]
    expect(run_all(client, [("DEL", key) for key in gone]) == [1] * len(gone), "DEL of keys written at the ceiling")
    for key in gone:
        del model[key]
    digest = client.check("DEBUG", "DIGEST")
    expect(client.check("DEBUG", "LOADAOF") == "OK" and client.check("DEBUG", "DIGEST") == digest, "replaying the append-only file gives the same dataset")
    verify(client, model)
    expect(client.check("BGREWRITEAOF") in ("Background append only file rewriting started", "Background append only file rewriting scheduled"), "a rewrite starts")
    wait_for(lambda: (row := info(client, "persistence"))["aof_rewrite_in_progress"] == "0" and row.get("aof_rewrite_scheduled", "0") == "0" and row["aof_last_bgrewrite_status"] == "ok", "the rewrite")
    late = {b"late:%08d" % i: small_value(i + 3) for i in range(500)}
    fill(client, list(late.items()))
    model.update(late)
    digest = client.check("DEBUG", "DIGEST")
    node.stop()
    client = node.start(appendonly="yes")
    expect(client.check("DBSIZE") == len(model) and client.check("DEBUG", "DIGEST") == digest, "a restart replays the rewritten file and its tail to the same dataset")
    verify(client, model)
    expect(client.check("CONFIG", "SET", "appendonly", "no") == "OK", "the append-only file is switched off")

    client.check("CONFIG", "SET", "maxmemory-policy", "noeviction")
    ceiling = int(info(client, "memory")["used_memory"]) - (256 << 10)
    client.check("CONFIG", "SET", "maxmemory", ceiling)
    refused = client.call("SET", b"refused:00000001", b"x" * 64)
    expect(isinstance(refused, resp.Error) and str(refused) == OOM, "a write over maxmemory is refused with the ordinary error, got %r" % (refused,))
    expect(client.check("GET", names[0]) == model[names[0]], "reads are served over maxmemory")
    node.alive()
    before = client.check("DBSIZE")
    client.check("CONFIG", "SET", "maxmemory-policy", "allkeys-lru")
    fresh = {b"fresh:%08d" % i: small_value(i + 5) for i in range(2000)}
    fill(client, list(fresh.items()))
    evicted = int(info(client, "stats")["evicted_keys"])
    after = client.check("DBSIZE")
    expect(evicted > 0 and after == before + len(fresh) - evicted, "eviction removes keys at the ceiling and the count follows: %d keys before, %d written, %d evicted, %d left" % (before, len(fresh), evicted, after))
    expect(int(info(client, "memory")["used_memory"]) <= ceiling + (64 << 10), "eviction brings used memory back under maxmemory")
    client.check("CONFIG", "SET", "maxmemory", 0)
    client.check("CONFIG", "SET", "maxmemory-policy", "noeviction")
    model.update(fresh)
    names = sorted(model)
    replies = run_all(client, [("GET", key) for key in names])
    expect(all(reply is None or reply == model[key] for key, reply in zip(names, replies)), "every key that survived eviction holds its value")
    model = {key: reply for key, reply in zip(names, replies) if reply is not None}
    expect(len(model) == client.check("DBSIZE"), "the surviving keys are exactly the keys left")
    run.figures["strings_evicted"] = evicted

    names = sorted(model)
    expect(run_all(client, [("UNLINK", key) for key in names[::2]]) == [1] * len(names[::2]), "half of the keys are unlinked")
    for key in names[::2]:
        del model[key]
    back = small_value(500)
    client.check("SET", b"back:00000000001", back)
    model[b"back:00000000001"] = back
    expect(client.check("MEMORY", "USAGE", b"back:00000000001") == SLOT + 16 + cell(len(back)), "a key and value written after deletions take freed slab cells")
    names = sorted(model)
    used = usages(client, names)
    expect(dataset_bytes(client) == sum(used) - SLOT * len(used), "the dataset bytes stay exact after eviction and deletion")
    expect(run_all(client, [("DEL", key) for key in names]) == [1] * len(names), "the remaining keys are deleted")
    expect(client.check("DBSIZE") == 0 and dataset_bytes(client) == 0, "deleting every key returns every dataset byte")
    node.stop()


def dump_is_form_blind(run):
    node = run.node("dump")
    client = node.start()
    value = small_value(500)
    client.check("SET", b"first", value)
    plain = client.check("DUMP", b"first")
    expect(client.check("MEMORY", "USAGE", b"first") == SLOT + cell(len(value)), "the first value sits in a slab cell")
    filler = [(b"key:%012d" % i, small_value(i)) for i in range(40000)]
    fill(client, filler)
    client.check("SET", b"last:00000000001", value)
    expect(client.check("MEMORY", "USAGE", b"last:00000000001") > SLOT + 16 + cell(len(value)), "the last value spilled")
    expect(client.check("DUMP", b"last:00000000001") == plain, "DUMP of a spilled value equals DUMP of the same value in a slab cell")
    expect(client.check("DEBUG", "OBJECT", b"first").split()[2:5] == client.check("DEBUG", "OBJECT", b"last:00000000001").split()[2:5], "DEBUG OBJECT reports the same refcount, encoding and serialized length for both forms")
    expect(client.check("FLUSHALL", "ASYNC") == "OK", "FLUSHALL ASYNC hands spilled keys to the lazy-free thread")
    wait_for(lambda: dataset_bytes(client) == 0 and info(client, "memory")["lazyfree_pending_objects"] == "0", "the flushed dataset bytes")
    expect(client.check("SET", b"after:0000000001", value) == "OK" and client.check("MEMORY", "USAGE", b"after:0000000001") == SLOT + 16 + cell(len(value)), "a flushed database starts a fresh slab")
    node.stop()


def reserve_refused(run):
    node = run.node("reserve", binary=run.server, address_space=8 << 30)
    client = node.start()
    count = 5000
    keys = [b"key:%012d" % i for i in range(count)]
    model = {key: small_value(i) for i, key in enumerate(keys)}
    fill(client, [(key, model[key]) for key in keys])
    node.alive()
    verify(client, model)
    used = usages(client, keys)
    expect(all(seen > SLOT + cell(len(key)) + cell(len(model[key])) for key, seen in zip(keys, used)), "without address space for a slab every key and value takes its heap form")
    expect(dataset_bytes(client) == sum(used) - SLOT * count, "the dataset bytes equal the heap blocks of every key and value")
    digest = client.check("DEBUG", "DIGEST")
    expect(client.check("DEBUG", "RELOAD") == "OK" and client.check("DEBUG", "DIGEST") == digest, "the dataset survives DEBUG RELOAD without a slab")
    verify(client, model)
    expect(run_all(client, [("DEL", key) for key in keys]) == [1] * count and dataset_bytes(client) == 0, "deleting every key returns every dataset byte")
    node.stop()


def labelled_view(top, low, keys, model, label):
    used = usages(low, keys)
    parts = []
    spilled_keys = spilled_values = 0
    for key, seen in zip(keys, used):
        value = model[key]
        slab_key, heap_key = cell(len(key)), len(key) + 8
        slab_value, heap_value = cell(len(value)), len(value) + 16
        options = {slab_key + slab_value: (0, 0), heap_key + slab_value: (1, 0), slab_key + heap_value: (0, 1), heap_key + heap_value: (1, 1)}
        expect(len(options) == 4 and seen - SLOT in options, "a reader below top sees a key as its slot, a slab cell or a heap key, and a slab cell or a heap value: %r reports %d" % (key, seen))
        spilled_key, spilled_value = options[seen - SLOT]
        spilled_keys += spilled_key
        spilled_values += spilled_value
        parts.append(seen - SLOT)
    limit, held = top.check("LABEL", "QUOTA", label)
    expect(held == table_charge(len(keys)) + sum(parts), "the bytes charged to label %s are its key table plus every key and value, spilled or not" % label)
    return spilled_keys, spilled_values, held


def labels_at_ceiling(run):
    node = run.node("labels", arguments=("--label-levels", "U,C,S"))
    top = node.start()
    top.check("ACL", "SETUSER", "default", "clearance:*")
    top.check("ACL", "SETUSER", "low", "on", "nopass", "+@all", "~*", "clearance:U")
    low = node.connect()
    expect(low.check("AUTH", "low", "any") == "OK", "the reader below top logs in")
    first = [b"key:%012d" % i for i in range(100)]
    model = {key: small_value(i) for i, key in enumerate(first)}
    fill(low, [(key, model[key]) for key in first])
    spilled_keys, spilled_values, held = labelled_view(top, low, first, model, "U")
    expect(spilled_keys == 0 and spilled_values == 0, "a partition below its ceiling keeps everything in slab cells")
    count = 40000
    keys = [b"key:%012d" % i for i in range(count)]
    for i, key in enumerate(keys):
        model[key] = small_value(i)
    fill(low, [(key, model[key]) for key in keys[100:]])
    node.alive()
    verify(low, model)
    verify(top, model, ("LABEL", "AS", "S"))
    spilled_keys, spilled_values, held = labelled_view(top, low, keys, model, "U")
    expect(spilled_keys > 0 and spilled_values >= count // 4, "the label's partition spilled %d keys and %d values" % (spilled_keys, spilled_values))
    expect(isinstance(top.check("DEBUG", "CHARGE-CHECK"), int), "the charge check passes with spilled keys")
    run.figures["labels_spilled_keys"] = spilled_keys
    run.figures["labels_spilled_values"] = spilled_values

    hidden = {b"high:%011d" % i: small_value(i + 1) for i in range(count)}
    fill(top, list(hidden.items()), ("LABEL", "AS", "S"))
    node.alive()
    verify(top, hidden, ("LABEL", "AS", "S"))
    expect(low.check("DBSIZE") == count and top.check("LABEL", "AS", "S", "DBSIZE") == 2 * count, "each label counts its own view")
    expect(run_all(low, [("EXISTS", key) for key in sorted(hidden)[:500]]) == [0] * 500, "keys at a higher label are missing for the reader below")
    again = labelled_view(top, low, keys, model, "U")
    expect(again == (spilled_keys, spilled_values, held), "a higher label's spilled data changes nothing the lower label is charged or shown")
    expect(isinstance(top.check("DEBUG", "CHARGE-CHECK"), int), "the charge check passes with two spilled partitions")
    lowered = sorted(hidden)[:30] + sorted(hidden)[-30:]
    expect(run_all(top, [("LABEL", "AS", "S", "LABEL", "DECLASSIFY", key, "U") for key in lowered]) == ["OK"] * len(lowered), "DECLASSIFY into a partition whose slab is full succeeds")
    for key in lowered:
        model[key] = hidden.pop(key)
    keys = keys + lowered
    verify(low, model)
    verify(top, hidden, ("LABEL", "AS", "S"))
    spilled_keys, spilled_values, held = labelled_view(top, low, keys, model, "U")
    expect(isinstance(top.check("DEBUG", "CHARGE-CHECK"), int), "the charge check passes after the moves between partitions")

    top.check("CONFIG", "SET", "maxmemory-policy", "noeviction")
    expect(top.check("LABEL", "QUOTA", "U", "LIMIT", held - 1000) == "OK", "a label quota below the label's use is set")
    refused = low.call("SET", b"quota:0000000001", b"x" * 64)
    expect(isinstance(refused, resp.Error) and str(refused) == OOM_LABEL, "a write over the label quota is refused with the ordinary error, got %r" % (refused,))
    expect(low.check("GET", keys[-1]) == model[keys[-1]] and top.check("LABEL", "AS", "S", "SET", b"high:quota", b"y" * 64) == "OK", "reads at the label and writes at another label go on")
    hidden[b"high:quota"] = b"y" * 64
    top.check("CONFIG", "SET", "maxmemory-policy", "allkeys-lru")
    expect(low.check("SET", b"quota:0000000001", b"x" * 64) == "OK", "the label evicts its own keys to get under its quota")
    limit, after = top.check("LABEL", "QUOTA", "U")
    expect(after <= limit + 200 and low.check("DBSIZE") < len(keys) + 1, "eviction inside the label frees spilled and slab bytes")
    verify(top, hidden, ("LABEL", "AS", "S"))
    top.check("CONFIG", "SET", "maxmemory-policy", "noeviction")
    expect(top.check("LABEL", "QUOTA", "U", "LIMIT", 0) == "OK", "the label quota is removed")
    replies = run_all(low, [("GET", key) for key in keys])
    expect(all(reply is None or reply == model[key] for key, reply in zip(keys, replies)), "every key the quota left holds its value")
    model = {key: reply for key, reply in zip(keys, replies) if reply is not None}
    model[b"quota:0000000001"] = b"x" * 64
    names = sorted(model)
    labelled_view(top, low, names, model, "U")

    digest = top.check("DEBUG", "DIGEST-SCOPES")
    expect(top.check("DEBUG", "RELOAD") == "OK" and top.check("DEBUG", "DIGEST-SCOPES") == digest, "labelled spilled data survives DEBUG RELOAD")
    verify(low, model)
    verify(top, hidden, ("LABEL", "AS", "S"))
    labelled_view(top, low, names, model, "U")
    expect(run_all(low, [("DEL", key) for key in names]) == [1] * len(names), "the lower label deletes its keys")
    expect(top.check("LABEL", "QUOTA", "U")[1] == 0 and low.check("DBSIZE") == 0, "a label without keys is charged nothing")
    expect(isinstance(top.check("DEBUG", "CHARGE-CHECK"), int), "the charge check passes after the deletions")
    verify(top, hidden, ("LABEL", "AS", "S"))
    node.stop()


def reader_replies(low, keys, absent):
    replies = [low.check("DBSIZE"), sorted(low.check("KEYS", "*"))]
    cursor, names = b"0", []
    while True:
        cursor, batch = low.check("SCAN", cursor, "COUNT", 1000)
        names.append((cursor, sorted(batch)))
        if cursor == b"0":
            break
    replies.append(names)
    for command in (("GET",), ("STRLEN",), ("MEMORY", "USAGE"), ("OBJECT", "ENCODING"), ("PEXPIRETIME",), ("DUMP",)):
        replies.append(run_all(low, [command + (key,) for key in keys]))
    replies.append(run_all(low, [("EXISTS", key) for key in absent]))
    return replies


def hidden_twins(run):
    scheme = ("--label-levels", "U,C,S", "--debug-hash-seed", 7)
    plain = run.node("twin-plain", arguments=scheme)
    loaded = run.node("twin-loaded", arguments=scheme, offset=1)
    readers = []
    count = 30000
    keys = [b"key:%012d" % i for i in range(count)]
    values = [small_value(i) for i in range(count)]
    secret = [b"high:%011d" % i for i in range(count)]
    for node in (plain, loaded):
        top = node.start()
        top.check("ACL", "SETUSER", "default", "clearance:*")
        top.check("ACL", "SETUSER", "low", "on", "nopass", "+@all", "~*", "clearance:U")
        top.check("DEBUG", "SET-ACTIVE-EXPIRE", 0)
        low = node.connect()
        low.check("AUTH", "low", "any")
        for start in range(0, count, 5000):
            fill(low, list(zip(keys[start:start + 5000], values[start:start + 5000])))
            if node is loaded:
                fill(top, [(key, small_value(i + 9)) for i, key in enumerate(secret[start:start + 5000])], ("LABEL", "AS", "S"))
        run_all(low, [("APPEND", key, b"+tail") for key in keys[::7]])
        run_all(low, [("DEL", key) for key in keys[3::11]])
        run_all(low, [("EXPIREAT", key, 4102444800) for key in keys[5::13]])
        node.alive()
        readers.append(low)
    left, right = (reader_replies(low, keys, secret[:1000]) for low in readers)
    expect(left[0] > 0 and left[3].count(None) < count, "the reader sees its own keys")
    spilled = sum(1 for i, seen in enumerate(left[5]) if seen is not None and i % 7 and seen - SLOT - 16 >= len(values[i]) + 16)
    expect(spilled >= count // 8, "the reader's own partition spilled %d values on both servers" % spilled)
    for name, a, b in zip(("DBSIZE", "KEYS", "SCAN", "GET", "STRLEN", "MEMORY USAGE", "OBJECT ENCODING", "PEXPIRETIME", "DUMP", "EXISTS"), left, right):
        expect(a == b, "%s below the hidden label is the same on both twins" % name)
    for node in (plain, loaded):
        node.stop()


def owners_at_ceiling(run):
    node = run.node("owners", arguments=("--owners", "yes", "--memcached-port", 0, "--label-levels", "U,C,S"))
    top = node.start()
    top.check("ACL", "SETUSER", "default", "on", "nopass", "~*", "&*", "+@all", "clearance:*", "owners:*", "owner-shared", "owner-operator")
    operator = ("LABEL", "AS", "S", "SHARED")
    shared = ("LABEL", "AS", "U", "SHARED")
    user = ("LABEL", "AS", "U", "OWNER", "u1")
    other = ("LABEL", "AS", "U", "OWNER", "u2")
    count = 40000
    common = {b"key:%012d" % i: small_value(i) for i in range(count)}
    fill(top, list(common.items()), shared)
    node.alive()
    verify(top, common, shared)
    private = {b"mine:%011d" % i: small_value(i + 2) for i in range(3000)}
    fill(top, list(private.items()), user)
    verify(top, private, user)
    verify(top, common, user)
    expect(top.check(*other, "DBSIZE") == count and top.check(*user, "DBSIZE") == count + len(private), "each user counts the shared keys and its own")
    expect(isinstance(top.check(*operator, "DEBUG", "CHARGE-CHECK"), int), "the charge check passes with spilled shared keys and user partitions")
    limit, held = top.check(*operator, "LABEL", "QUOTA", "U")
    expect(held > table_charge(count) + count * (16 + 8), "the label is charged for its shared keys")
    top.check(*operator, "CONFIG", "SET", "maxmemory-policy", "noeviction")
    quota, use = top.check(*operator, "OWNERS", "QUOTA", "u1")
    expect(top.check(*operator, "OWNERS", "QUOTA", "u1", "LIMIT", use - 100) == "OK", "an owner quota below the user's use is set")
    refused = top.call(*user, "SET", b"mine:over", b"x" * 64)
    expect(isinstance(refused, resp.Error) and str(refused) == OOM_OWNER, "a write over the owner quota is refused with the ordinary error, got %r" % (refused,))
    expect(top.check(*other, "SET", b"theirs:0001", b"y" * 64) == "OK" and top.check(*shared, "SET", b"key:shared-extra", b"z" * 64) == "OK", "another user and shared data are not bound by that quota")
    common[b"key:shared-extra"] = b"z" * 64
    expect(top.check(*operator, "OWNERS", "QUOTA", "u1", "LIMIT", 0) == "OK", "the owner quota is removed")
    expect(top.check(*operator, "LABEL", "QUOTA", "U", "LIMIT", held - 1000) == "OK", "a label quota below the shared use is set")
    refused = top.call(*shared, "SET", b"key:shared-over", b"x" * 64)
    expect(isinstance(refused, resp.Error) and str(refused) == OOM_LABEL, "a shared write over the label quota is refused with the ordinary error, got %r" % (refused,))
    expect(top.check(*user, "SET", b"mine:after", b"x" * 64) == "OK", "a user's own write is not bound by the label quota")
    private[b"mine:after"] = b"x" * 64
    expect(top.check(*operator, "LABEL", "QUOTA", "U", "LIMIT", 0) == "OK", "the label quota is removed")
    digest = top.check(*operator, "DEBUG", "DIGEST-SCOPES")
    expect(top.check(*operator, "DEBUG", "RELOAD") == "OK" and top.check(*operator, "DEBUG", "DIGEST-SCOPES") == digest, "owner and shared data survive DEBUG RELOAD at the ceiling")
    verify(top, common, shared)
    verify(top, private, user)
    expect(isinstance(top.check(*operator, "DEBUG", "CHARGE-CHECK"), int), "the charge check passes after the reload")
    names = sorted(common)
    expect(run_all(top, [shared + ("DEL", key) for key in names]) == [1] * len(names), "the shared keys are deleted")
    expect(top.check(*operator, "LABEL", "QUOTA", "U")[1] == 0, "a label without shared keys is charged nothing")
    verify(top, private, user)
    node.stop()


CASES = {
    "strings": strings_at_ceiling,
    "dump": dump_is_form_blind,
    "reserve": reserve_refused,
    "labels": labels_at_ceiling,
    "twins": hidden_twins,
    "owners": owners_at_ceiling,
}


def build(odin, sanitizer, output):
    mode = "release" if sanitizer == "none" else sanitizer
    for tool in ("tools/build_lua.sh", "tools/build_diagnostics.sh"):
        subprocess.run(["bash", str(ROOT / tool), mode], check=True, cwd=ROOT, stdout=subprocess.DEVNULL, timeout=600)
    subprocess.run([odin, "build", "src", *BUILD_FLAGS[sanitizer], "-thread-count:2", "-define:ESKI_SLAB_LIMIT=%d" % LIMIT, "-out:" + str(output)],
                   check=True, cwd=ROOT, timeout=1800)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--server", type=Path, default=ROOT / "bin/eski")
    parser.add_argument("--limit-server", type=Path)
    parser.add_argument("--sanitizer", choices=tuple(BUILD_FLAGS), default="none")
    parser.add_argument("--keyspace-threads", type=int, default=0)
    parser.add_argument("--port", type=int, default=int(os.environ.get("ESKI_SLAB_SPILL_PORT", "0")))
    parser.add_argument("--case", action="append", choices=tuple(CASES))
    arguments = parser.parse_args()
    selected = arguments.case or list(CASES)
    if arguments.sanitizer != "none":
        selected = [name for name in selected if name != "reserve"]
        os.environ.setdefault("ASAN_OPTIONS", "halt_on_error=1:detect_leaks=1")
        os.environ.setdefault("TSAN_OPTIONS", "halt_on_error=1:second_deadlock_stack=1")
    odin = os.environ.get("ODIN") or shutil.which("odin") or str(Path.home() / "odin/current/odin")
    with tempfile.TemporaryDirectory(prefix="eski-slab-spill-") as temporary:
        work = Path(temporary)
        limit_binary = arguments.limit_server.resolve() if arguments.limit_server else work / "eski-slab-limit"
        if not arguments.limit_server:
            build(odin, arguments.sanitizer, limit_binary)
        run = Run(arguments, work, limit_binary)
        try:
            for name in selected:
                CASES[name](run)
        except BaseException:
            for node in run.nodes:
                tail = node.log()[-3000:].decode(errors="replace")
                status = node.process.poll() if node.process is not None else "stopped"
                sys.stderr.write("server %s status=%s log tail:\n%s\n" % (node.directory.name, status, tail))
            raise
        finally:
            for node in run.nodes:
                node.kill()
    print("PASS slab spill " + json.dumps(dict(cases=selected, checks=checks, limit_bytes=LIMIT, sanitizer=arguments.sanitizer, keyspace_threads=arguments.keyspace_threads, **run.figures), sort_keys=True), flush=True)


if __name__ == "__main__":
    main()
