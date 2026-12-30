import argparse
from collections import Counter
import json
import os
from pathlib import Path
import random
import re
import sys
import tempfile
import time

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import corpus as c

KEYS = 40
OUTSIDE = 10
VSETS = 4
ELEMENTS = 24
VDIM = 8
BATTERY = {"filter": 30, "scored": 15, "knn": 6, "range": 3, "hybrid": 6, "sorted": 12}
PAGES = ((0, 12), (3, 7), (30, 50))
PADDING = "7777"
ALLOWED_ERRORS = ("ERR no such key", "ERR source and destination objects are the same", "ERR new objects must be created at the root", "ERR Path", "ERR path",
                  "WRONGTYPE", "ERR could not perform this operation on a key that doesn't exist", "Existing key has wrong Redis type")
WAIT = 30
RIGHTS = ("on", "nopass", "~*", "&*", "+@all")
LEVELS = ("S", "C", "U")
LOGINS = {"owners": (("keeper", "owner-operator"), ("alice", "owner:alice"), ("bob", "owner:bob")),
          "labels": (("keeper", "clearance:*"), *((level, "clearance:" + level) for level in LEVELS))}
SETTINGS = {"owners": ("--owners", "yes"), "labels": ("--label-levels", ",".join(reversed(LEVELS)), "--label-compartments", "A")}
FLAT = "flat:"
KEYS_ONLY = {"scored": "filter", "hybrid": "hybrid-keys"}


def parse_seeds(text):
    lo, _, hi = text.partition("-")
    lo, hi = int(lo), int(hi or lo)
    if hi < lo:
        raise argparse.ArgumentTypeError("a seed range is low-high")
    return list(range(lo, hi + 1))


def wait_until(predicate, what, limit=WAIT):
    until = time.monotonic() + limit
    while time.monotonic() < until:
        if predicate():
            return
        time.sleep(0.01)
    raise c.Error("timed out waiting for %s" % what)


def info_map(reply):
    return dict(zip(reply[::2], reply[1::2]))


def text_value(rng, low, high):
    return " ".join(rng.choice(c.WORDS) for _ in range(rng.randint(low, high)))


class Failures:
    def __init__(self):
        self.rows = []

    def add(self, **row):
        self.rows.append(row)


class User:
    def __init__(self, name, client):
        self.name = name
        self.client = client
        self.extra = False
        self.indexes = {}
        self.maker = self
        self.below = []
        self.allowed = ALLOWED_ERRORS


class Run:
    def __init__(self, args, mode, seed, folder, failures):
        self.args = args
        self.mode = mode
        self.seed = seed
        self.folder = folder
        self.failures = failures
        self.rng = random.Random("consistency-%s-%s" % (mode, seed))
        base = ["--save", "", "--enable-debug-command", "local", *SETTINGS.get(mode, ())]
        if args.threads:
            base += ["--keyspace-threads", str(args.threads), "--compute-threads", str(args.threads)]
        self.server = c.Server(args.server, args.port, folder, base)
        self.limit = 1000 + args.padding
        self.appendonly = False
        self.users = []
        self.keeper = None
        self.counts = Counter()
        self.phase = None
        vocabulary = random.Random("consistency-vocabulary-%s" % seed)
        self.sample_docs = [c.make_doc(vocabulary, True) for _ in range(60)]
        self.vectors = [c.random_vector(vocabulary) for _ in range(4)]

    def login(self, name):
        client = c.Client(self.args.port)
        client.ok("AUTH", name, "x")
        return client

    def start(self):
        pid = self.server.start(["--appendonly", "yes" if self.appendonly else "no"])
        self.counts["server starts"] += 1
        print("  %s seed %d server pid %d" % (self.mode, self.seed, pid), flush=True)
        root = c.Client(self.args.port)
        if self.mode in LOGINS:
            for name, rule in LOGINS[self.mode]:
                root.ok("ACL", "SETUSER", name, *RIGHTS, rule)
            root.close()
            (_, self.keeper), *clients = [(name, self.login(name)) for name, _ in LOGINS[self.mode]]
        else:
            self.keeper = root
            clients = [("plain", c.Client(self.args.port))]
        if not self.users:
            self.users = [User(name, client) for name, client in clients]
            if self.mode == "labels":
                for i, user in enumerate(self.users):
                    user.maker = self.users[-1]
                    user.below = self.users[i + 1:]
                    user.allowed += tuple("INUSE %s in use at %s" % (what, other.name) for other in user.below for what in ("name", "element"))
        else:
            for user, (_, client) in zip(self.users, clients):
                user.client = client

    def close_clients(self):
        for user in self.users:
            user.client.close()
        if self.keeper is not None:
            self.keeper.close()

    def stop(self):
        try:
            if self.args.threads:
                self.counts["compute jobs"] += c.compute_jobs(self.keeper)
            self.keeper.send([("SHUTDOWN", "NOSAVE")])
            self.keeper.read()
        except (OSError, ConnectionError):
            pass
        self.close_clients()
        try:
            self.server.process.wait(timeout=60)
        finally:
            code = self.server.stop()
        if code not in (0, None):
            self.failures.add(mode=self.mode, seed=self.seed, phase=self.phase, kind="shutdown",
                              problems=["the server exited with %s at a shutdown" % code])

    def schema(self, storage, user):
        return c.BASE_FIELDS + (("extra",) if user.extra else ())

    def create(self, user, name, storage):
        prefix = "doc:" if storage == "hash" else "jdoc:"
        user.client.ok(*c.create_command(name, storage, prefix, self.schema(storage, user)))

    def create_live(self, user):
        for storage, name in (("hash", "lh"), ("json", "lj")):
            self.create(user, name, storage)

    def pad(self, user):
        commands = [argv for i in range(self.args.padding) for argv in (
            ["HSET", "doc:pad%d" % i, "title", PADDING], ["JSON.SET", "jdoc:pad%d" % i, "$", json.dumps({"title": PADDING})])]
        for reply in user.client.pipeline(commands):
            if isinstance(reply, c.Error):
                raise reply

    def call(self, user, argv, may_fail=True):
        reply = user.client.call(*argv)
        self.counts[argv[0]] += 1
        if isinstance(reply, c.Error) and not (may_fail and str(reply).startswith(user.allowed)):
            self.failures.add(mode=self.mode, seed=self.seed, phase=self.phase, user=user.name, kind="write",
                              argv=c.shown(argv), problems=["unexpected error reply %s" % reply])
        return reply

    def hash_write(self, user, key):
        doc = c.make_doc(self.rng, user.extra)
        fields = c.hash_fields(doc)
        pairs = list(zip(fields[::2], fields[1::2]))
        if self.rng.random() < 0.4:
            pairs = self.rng.sample(pairs, self.rng.randint(1, len(pairs)))
        if self.rng.random() < 0.04:
            pairs.append(("n", "notanumber"))
        if self.rng.random() < 0.04:
            pairs.append(("vf_l2", c.vector_blob(c.random_vector(self.rng)[:5])))
        flat = [item for pair in pairs for item in pair]
        return ["HSET", key, *flat]

    def json_write(self, user, key):
        r = self.rng.random()
        doc = c.make_doc(self.rng, user.extra)
        if r < 0.5:
            return ["JSON.SET", key, "$", c.json_value(doc)]
        if r < 0.75:
            path, value = self.rng.choice([("$.title", json.dumps(text_value(self.rng, 1, 3))),
                                           ("$.body", json.dumps(text_value(self.rng, 2, 6))),
                                           ("$.n", json.dumps(doc["n"])), ("$.cat", json.dumps(doc["cat"])),
                                           ("$.tags", json.dumps(doc.get("tags", ["red"]))),
                                           ("$.extra", json.dumps(text_value(self.rng, 1, 3))),
                                           ("$.vf_l2", json.dumps(c.random_vector(self.rng))),
                                           ("$.loc", json.dumps("%.6f,%.6f" % (self.rng.uniform(*c.LON), self.rng.uniform(*c.LAT))))])
            return ["JSON.SET", key, path, value]
        patch = {}
        for name in self.rng.sample(["title", "n", "m", "cat", "grp", "extra", "loc"], self.rng.randint(1, 3)):
            if self.rng.random() < 0.25:
                patch[name] = None
            elif name in ("title", "extra"):
                patch[name] = text_value(self.rng, 1, 3)
            elif name == "n":
                patch[name] = doc["n"]
            elif name == "m":
                patch[name] = round(self.rng.uniform(0, 1000), 2)
            elif name == "loc":
                patch[name] = "%.6f,%.6f" % (self.rng.uniform(*c.LON), self.rng.uniform(*c.LAT))
            else:
                patch[name] = doc[name]
        return ["JSON.MERGE", key, "$", json.dumps(patch)]

    def operation(self, user):
        rng = self.rng
        k = lambda: rng.randrange(KEYS)
        r = rng.random()
        if r < 0.3:
            return [self.hash_write(user, "doc:%d" % k())]
        if r < 0.45:
            return [self.json_write(user, "jdoc:%d" % k())]
        if r < 0.5:
            return [["HDEL", "doc:%d" % k(), *rng.sample(["title", "body", "tags", "n", "m", "loc", "vf_l2", "vh_cos", "extra"], rng.randint(1, 3))]]
        if r < 0.54:
            return [["JSON.DEL", "jdoc:%d" % k(), rng.choice(["$.cat", "$.title", "$.tags", "$.n", "$.vf_l2", "$.loc", "$"])]]
        if r < 0.58:
            return [[rng.choice(["DEL", "UNLINK"]), rng.choice(["doc:%d", "jdoc:%d"]) % k()]]
        if r < 0.62:
            key = rng.choice(["doc:%d", "jdoc:%d"]) % k()
            out = [["EXPIRE", key, 100000]]
            if rng.random() < 0.6:
                out.append(["PERSIST", key])
            return out
        if r < 0.7:
            space = rng.choice([("doc:%d", "other:%d"), ("jdoc:%d", "ojdoc:%d")])
            shape = rng.randrange(3)
            if shape == 0:
                return [["RENAME", space[0] % k(), space[0] % k()]]
            if shape == 1:
                return [["RENAME", space[0] % k(), space[1] % rng.randrange(OUTSIDE)]]
            return [["RENAME", space[1] % rng.randrange(OUTSIDE), space[0] % k()]]
        if r < 0.76:
            space = rng.choice([("doc:%d", "other:%d"), ("jdoc:%d", "ojdoc:%d")])
            target = space[0] % k() if rng.random() < 0.6 else space[1] % rng.randrange(OUTSIDE)
            return [["COPY", space[0] % k(), target, "REPLACE"]]
        if r < 0.82:
            inner = [self.operation(user)[0] for _ in range(rng.randint(2, 4))]
            inner = [argv for argv in inner if argv[0] not in ("MULTI", "EXEC")]
            return [["MULTI"], *inner, ["EXEC"]]
        if r < 0.92:
            name = "vs:%d" % rng.randrange(VSETS)
            element = "e%d" % rng.randrange(ELEMENTS)
            shape = rng.random()
            if shape < 0.7:
                values = [repr(x) for x in c.random_vector(rng)]
                argv = ["VADD", name, "VALUES", VDIM, *values, element]
                if rng.random() < 0.5:
                    argv += ["SETATTR", json.dumps({"a": rng.randint(0, 9), "w": rng.choice(c.WORDS)})]
                return [argv]
            if shape < 0.85:
                return [["VREM", name, element]]
            return [["VSETATTR", name, element, json.dumps({"a": rng.randint(0, 9)})]]
        return [self.hash_write(user, "other:%d" % rng.randrange(OUTSIDE))]

    def batch(self, user, count):
        for _ in range(count):
            commands = self.operation(user)
            if commands[0][0] == "MULTI":
                replies = [self.call(user, argv, argv[0] not in ("MULTI", "EXEC")) for argv in commands]
                if isinstance(replies[-1], list):
                    for argv, reply in zip(commands[1:-1], replies[-1]):
                        if isinstance(reply, c.Error) and not str(reply).startswith(user.allowed):
                            self.failures.add(mode=self.mode, seed=self.seed, phase=self.phase, user=user.name,
                                              kind="write", argv=c.shown(argv), problems=["error in EXEC %s" % reply])
                continue
            for argv in commands:
                self.call(user, argv)

    def layer(self):
        for i in self.rng.sample(range(2 * KEYS), KEYS):
            key = ("doc:%d" if i < KEYS else "jdoc:%d") % (i % KEYS)
            for user in reversed(self.users):
                user.client.ok("DEL", key)
            for user in self.users:
                if self.rng.random() < 0.3:
                    continue
                if user.below and self.rng.random() < 0.2:
                    self.call(user, ["SET", key, "shadow"])
                elif i < KEYS:
                    self.call(user, self.hash_write(user, key))
                else:
                    self.call(user, ["JSON.SET", key, "$", c.json_value(c.make_doc(self.rng, user.extra))])

    def writes(self, seconds=False):
        if self.mode == "labels":
            self.layer()
        for user in self.users:
            self.batch(user, self.args.steps)
            self.expire_burst(user, seconds)

    def held(self, user, key):
        if self.mode == "labels":
            return user.client.ok("LABEL", "OF", key) == user.name.encode()
        return user.client.ok("EXISTS", key) == 1

    def expired(self):
        return int(re.search(rb"expired_keys:(\d+)", self.keeper.ok("INFO", "stats")).group(1))

    def expire_burst(self, user, seconds=False):
        client = user.client
        keys = sorted({self.rng.choice(["doc:%d", "jdoc:%d"]) % self.rng.randrange(KEYS) for _ in range(8)})
        keys = [key for key in keys if self.held(user, key)]
        if not keys:
            return
        past, keys = keys[:2], keys[2:]
        for key, argv in zip(past, (["EXPIRE", 0], ["PEXPIREAT", 1])):
            if client.call(argv[0], key, argv[1]) != 1 or self.held(user, key):
                raise c.Error("%s %s with a past deadline kept the key" % (argv[0], key))
            self.counts["expired by a past deadline"] += 1
        before = self.expired()
        lazy, active = keys[::2], keys[1::2]
        for i, key in enumerate(keys):
            argv = ["EXPIRE", key, 1] if seconds and i == len(keys) - 1 else ["PEXPIRE", key, 1]
            if client.call(*argv) != 1:
                raise c.Error("%s %s did not set a deadline" % (argv[0], key))
            self.counts["expired after %s" % argv[0]] += 1
        self.counts["expired lazily"] += len(lazy)
        self.counts["expired actively"] += len(active)
        for key in lazy:
            wait_until(lambda: not self.held(user, key), "lazy expiry of %s" % key)
        wait_until(lambda: self.expired() >= before + len(keys), "active expiry of %s" % active)

    def battery(self, user):
        rng = random.Random("battery-%s-%s" % (self.seed, user.extra))
        grammar = c.Grammar(rng, self.sample_docs, c.TEXT_FIELDS + (("extra",) if user.extra else ()))
        queries = []
        for _ in range(BATTERY["filter"]):
            queries.append(("filter", [c.guard_query(c.render(grammar.query())), "NOCONTENT"]))
        for _ in range(BATTERY["scored"]):
            queries.append(("scored", [c.guard_query(c.render(grammar.query(True))), "NOCONTENT", "WITHSCORES"]))
        queries.append(("scored", ["*", "NOCONTENT", "WITHSCORES"]))
        for i in range(BATTERY["knn"]):
            field = "v%s_%s" % ("f" if i % 2 == 0 else "h", c.METRICS[i % 3].lower())
            text = c.guard_query(c.knn_text("*", field, 5))
            queries.append(("knn", [text, "PARAMS", 2, "v", c.vector_blob(self.vectors[i % 4]), "SORTBY", "dist",
                                       "RETURN", 1, "dist"]))
        for i in range(BATTERY["range"]):
            field = "vf_%s" % c.METRICS[i].lower()
            radius = {"L2": "2.5", "IP": "0.6", "COSINE": "0.5"}[c.METRICS[i]]
            text = c.guard_query(c.range_text(field))
            queries.append(("range", [text, "PARAMS", 4, "r", radius, "v", c.vector_blob(self.vectors[i]),
                                       "SORTBY", "dist", "RETURN", 1, "dist"]))
        for i in range(BATTERY["hybrid"] if self.args.threads or self.args.padding else 0):
            linear = i % 2 == 0
            fusion = ["LINEAR", 6, "ALPHA", 0.6, "BETA", 0.4] if linear else ["RRF", 2]
            queries.append(("hybrid" if linear else "hybrid-keys", [
                "SEARCH", c.guard_query(c.render(grammar.query(True))), "VSIM", "@vf_%s" % c.METRICS[i % 3].lower(), "$v",
                "KNN", 2, "K", self.limit, "COMBINE", *fusion, "WINDOW", self.limit, "LIMIT", 0, self.limit,
                "PARAMS", 2, "v", c.vector_blob(self.vectors[i % 4])]))
        for i in range(BATTERY["sorted"]):
            text = "*" if i % 2 == 0 else c.guard_query(c.render(grammar.query()))
            field, order = "nm"[i // 2 % 2], ("ASC", "DESC")[i // 4 % 2]
            queries.append(("sorted", [text, "SORTBY", field, order, "RETURN", 1, field, "LIMIT", *PAGES[i % 3]]))
        return queries

    def answers(self, user, name, battery):
        out = []
        for kind, tail in battery:
            argv = ["FT.SEARCH", name, tail[0], *tail[1:], "LIMIT", 0, self.limit, "DIALECT", 2]
            if kind.startswith("hybrid"):
                argv = ["FT.HYBRID", name, *tail]
            elif kind == "sorted":
                argv = ["FT.SEARCH", name, *tail, "DIALECT", 2]
            reply = user.client.call(*argv)
            if isinstance(reply, c.Error):
                out.append((kind, argv, ("error", str(reply))))
                continue
            if kind == "filter":
                total, keys, _ = c.search_pairs(reply, False)
                out.append((kind, argv, (total, {key: None for key in keys})))
            elif kind == "scored":
                total, keys, scores = c.search_pairs(reply, True)
                out.append((kind, argv, (total, dict(zip(keys, scores)))))
            elif kind.startswith("hybrid"):
                values = info_map(reply)
                rows = {row[b"__key"].decode(): float(row[b"__score"]) for row in map(info_map, values[b"results"])}
                out.append((kind, argv, (values[b"total_results"], rows if kind == "hybrid" else dict.fromkeys(rows))))
            elif kind == "sorted":
                total, rows = c.field_rows(reply)
                read = [(key, [value if value is None else float(value) for value in fields.values()]) for key, fields in rows]
                if self.mode == "off":
                    read = [(None, [value for value in values if value is not None]) for key, values in read]
                out.append((kind, argv, (total, [(key, *values) for key, values in read])))
            else:
                total, rows = c.field_rows(reply)
                out.append((kind, argv, (total, {key: float(fields["dist"]) for key, fields in rows})))
        for tail in (["GROUPBY", 1, "@cat", "REDUCE", "COUNT", 0, "AS", "c", "REDUCE", "SUM", 1, "@n", "AS", "s",
                      "SORTBY", 2, "@cat", "ASC", "LIMIT", 0, 100],
                     ["GROUPBY", 1, "@grp", "REDUCE", "COUNT_DISTINCT", 1, "@cat", "AS", "d",
                      "SORTBY", 2, "@grp", "ASC", "LIMIT", 0, 100]):
            argv = ["FT.AGGREGATE", name, "*", *tail, "DIALECT", 2]
            reply = user.client.call(*argv)
            rows = ("error", str(reply)) if isinstance(reply, c.Error) else tuple(
                tuple(sorted((k, v.decode() if isinstance(v, bytes) else repr(v)) for k, v in row.items()))
                for row in c.aggregate_rows(reply))
            out.append(("aggregate", argv, rows))
        info = info_map(user.client.ok("FT.INFO", name))
        out.append(("info", ["FT.INFO", name], int(info[b"num_docs"])))
        return out

    def differ(self, left, right):
        problems = []
        for (kind, argv, a), (_, _, b) in zip(left, right):
            failed = any(isinstance(side, tuple) and side[:1] == ("error",) for side in (a, b))
            if kind in ("aggregate", "info", "sorted") or failed:
                if failed or a != b:
                    problems.append({"argv": c.shown(argv), "left": repr(a)[:600], "right": repr(b)[:600]})
                continue
            total_a, rows_a = a
            total_b, rows_b = b
            bad = total_a != total_b or rows_a.keys() != rows_b.keys()
            if bad and kind == "knn" and total_a == total_b and rows_a and rows_b:
                cut_a, cut_b = max(rows_a.values()), max(rows_b.values())
                bad = not c.close(cut_a, cut_b, c.DISTANCE_TOLERANCE) or any(
                    not c.close(rows_a[key], cut_a, c.DISTANCE_TOLERANCE) for key in rows_a.keys() - rows_b.keys()) or any(
                    not c.close(rows_b[key], cut_b, c.DISTANCE_TOLERANCE) for key in rows_b.keys() - rows_a.keys())
                if not bad:
                    self.counts["knn ties cut differently"] += 1
            if not bad and kind not in ("filter", "hybrid-keys"):
                tolerance = c.SCORE_TOLERANCE if kind == "scored" else c.DISTANCE_TOLERANCE
                common = rows_a.keys() & rows_b.keys()
                bad = any(not c.close(rows_a[key], rows_b[key], tolerance) for key in common)
            if bad:
                only_a = sorted(rows_a.keys() - rows_b.keys())[:10]
                only_b = sorted(rows_b.keys() - rows_a.keys())[:10]
                values = {key: (rows_a[key], rows_b[key]) for key in sorted(rows_a.keys() & rows_b.keys())
                          if rows_a[key] != rows_b[key]}
                problems.append({"argv": c.shown(argv), "totals": [total_a, total_b], "only_left": only_a,
                                 "only_right": only_b, "values": dict(list(values.items())[:5])})
        return problems

    def twin_check(self, label):
        self.phase = label
        snapshot = {}
        for user in self.users:
            battery = self.battery(user)
            for storage, live in (("hash", "lh"), ("json", "lj")):
                if live not in [n.decode() for n in user.client.ok("FT._LIST")]:
                    self.create(user.maker, live, storage)
                    self.counts["live index recreated after a flush"] += 1
                twin = "twin_" + live
                self.create(user.maker, twin, storage)
                wait_until(lambda: int(info_map(user.client.ok("FT.INFO", twin))[b"indexing"]) == 0,
                           "the initial scan of %s" % twin)
                left = self.answers(user, live, battery)
                right = self.answers(user, twin, battery)
                user.maker.client.ok("FT.DROPINDEX", twin)
                problems = self.differ(left, right)
                self.counts["twin comparisons"] += 1
                self.counts["twin queries"] += len(left)
                if problems:
                    self.failures.add(mode=self.mode, seed=self.seed, phase=label, user=user.name, kind="twin",
                                      index=live, problems=problems[:6], differing=len(problems))
                if self.mode == "labels":
                    self.view_check(user, live, storage, battery, left)
                snapshot[user.name, live] = left
            snapshot[user.name, "vector sets"] = self.vector_state(user)
        return snapshot

    def view(self, user, prefix, kind):
        keys = [prefix + name for name in (*map(str, range(KEYS)), *("pad%d" % i for i in range(self.args.padding)))]
        seen = {}
        for key, copies in zip(keys, self.keeper.pipeline([["LABEL", "COPIES", key] for key in keys])):
            held = {label.decode(): value for label, value in copies}
            holder = next((other for other in (user, *user.below) if other.name in held), None)
            if holder is not None and held[holder.name] == kind:
                seen[key] = holder
            self.counts["names held at several labels"] += len(held) > 1
        return seen

    def view_check(self, user, live, storage, battery, left):
        prefix, kind = ("doc:", b"hash") if storage == "hash" else ("jdoc:", b"ReJSON-RL")
        maker = user.maker
        seen = self.view(user, prefix, kind)
        for key, holder in seen.items():
            maker.client.ok("RESTORE", FLAT + key, 0, holder.client.ok("DUMP", key))
        maker.client.ok(*c.create_command("flat", storage, FLAT + prefix, self.schema(storage, maker)))

        def keyed(answers):
            rows = []
            for shape, argv, answer in answers:
                if shape == "sorted" and answer[0] != "error":
                    answer = (answer[0], [(key.removeprefix(FLAT), *value) for key, *value in answer[1]])
                elif shape not in ("aggregate", "info") and answer[0] != "error":
                    answer = (answer[0], {key.removeprefix(FLAT): value for key, value in answer[1].items()})
                if shape != "info":
                    rows.append((KEYS_ONLY.get(shape, shape), argv, answer))
            return rows
        problems = self.differ(keyed(left), keyed(self.answers(maker, "flat", battery)))
        maker.client.ok("FT.DROPINDEX", "flat")
        maker.client.pipeline([["DEL", FLAT + key] for key in seen])
        self.counts["view comparisons"] += 1
        if problems:
            self.failures.add(mode=self.mode, seed=self.seed, phase=self.phase, user=user.name, kind="view",
                              index=live, problems=problems[:6], differing=len(problems))

    def vector_state(self, user):
        client = user.client
        state = {}
        for i in range(VSETS):
            name = "vs:%d" % i
            card = client.call("VCARD", name)
            if not card:
                state[name] = card
                continue
            members = sorted(m.decode() for m in client.ok("VRANDMEMBER", name, card + 5))
            entry = {"card": card, "dim": client.call("VDIM", name), "members": members,
                     "random_counts": [len(client.ok("VRANDMEMBER", name, n)) for n in (1, 3, -7)]}
            entry["emb"] = {m: [x.decode() for x in client.ok("VEMB", name, m)] for m in members}
            entry["attr"] = {m: client.call("VGETATTR", name, m) for m in members}
            values = [repr(x) for x in self.vectors[i]]
            for truth in ((), ("TRUTH",)):
                entry["by-vector" + "".join(truth)] = client.ok("VSIM", name, "VALUES", VDIM, *values, "WITHSCORES",
                                                                 "COUNT", 10, "EF", 200, *truth)
                entry["by-element" + "".join(truth)] = client.ok("VSIM", name, "ELE", members[0], "WITHSCORES",
                                                                  "COUNT", 10, "EF", 200, *truth)
            state[name] = entry
        self.counts["vector set snapshots"] += 1
        return state

    def same_state(self, before, after, event):
        for key in before:
            if before[key] == after.get(key):
                continue
            if key[1] == "vector sets":
                problems = [{"set": name, "before": repr(before[key][name])[:800], "after": repr(after[key].get(name))[:800]}
                            for name in before[key] if before[key][name] != after[key].get(name)]
            else:
                problems = self.differ(before[key], after[key])
            if problems:
                self.failures.add(mode=self.mode, seed=self.seed, phase=event, user=key[0], kind="restart",
                                  index=key[1], problems=problems[:6], differing=len(problems))
        self.counts["before and after comparisons"] += 1

    def wait_rewrite(self):
        def done():
            text = self.keeper.ok("INFO", "persistence")
            return b"aof_rewrite_in_progress:0" in text and b"aof_rewrite_scheduled:0" in text
        wait_until(done, "the append-only rewrite")
        if b"aof_last_bgrewrite_status:ok" not in self.keeper.ok("INFO", "persistence"):
            raise c.Error("the append-only rewrite failed")

    def run(self):
        steps = self.args.steps
        self.start()
        try:
            self.phase = "writes"
            for user in self.users:
                if user.maker is user:
                    self.create_live(user)
                    self.pad(user)
            self.writes(seconds=True)
            self.twin_check("after writes")

            self.writes()
            before = self.twin_check("before DEBUG RELOAD")
            self.keeper.ok("DEBUG", "RELOAD")
            self.counts["DEBUG RELOAD"] += 1
            self.same_state(before, self.twin_check("after DEBUG RELOAD"), "DEBUG RELOAD")

            self.phase = "alter"
            for user in self.users:
                user.extra = True
                if user.maker is user:
                    user.client.ok("FT.ALTER", "lh", "SCHEMA", "ADD", "extra", "TEXT", "NOSTEM")
                    user.client.ok("FT.ALTER", "lj", "SCHEMA", "ADD", "$.extra", "AS", "extra", "TEXT", "NOSTEM")
                    self.counts["FT.ALTER"] += 2
            self.twin_check("after FT.ALTER")
            self.writes()
            before = self.twin_check("before snapshot restart")
            self.keeper.ok("SAVE")
            self.stop()
            self.start()
            self.same_state(before, self.twin_check("after snapshot restart"), "snapshot restart")

            self.phase = "append-only"
            self.keeper.ok("CONFIG", "SET", "appendonly", "yes")
            self.appendonly = True
            self.wait_rewrite()
            self.writes()
            before = self.twin_check("before append-only restart")
            self.stop()
            dump = self.folder / "dump.rdb"
            if dump.exists():
                dump.unlink()
            self.start()
            self.same_state(before, self.twin_check("after append-only restart"), "append-only restart")

            self.phase = "flush"
            if self.mode == "labels":
                self.layer()
            for user in self.users:
                self.batch(user, steps // 2)
                others = {other: self.answers(other, "lh", self.battery(other)) for other in self.users
                          if other is not user and user not in other.below}
                user.client.ok("FLUSHDB")
                self.counts["FLUSHDB"] += 1
                if "lh" not in [n.decode() for n in user.client.ok("FT._LIST")]:
                    self.create_live(user.maker)
                    self.counts["live index recreated after a flush"] += 1
                if user.maker is user:
                    self.pad(user)
                for other, seen in others.items():
                    problems = self.differ(seen, self.answers(other, "lh", self.battery(other)))
                    self.counts["other user unchanged by a flush"] += 1
                    if problems:
                        self.failures.add(mode=self.mode, seed=self.seed, phase="FLUSHDB of %s" % user.name,
                                          user=other.name, kind="flush", problems=problems[:6], differing=len(problems))
                self.batch(user, steps // 2)
            self.twin_check("after FLUSHDB")
            before = self.twin_check("before final DEBUG RELOAD")
            self.keeper.ok("DEBUG", "RELOAD")
            self.same_state(before, self.twin_check("after final DEBUG RELOAD"), "final DEBUG RELOAD")
        finally:
            if self.server.alive():
                self.stop()
        if self.args.threads and not self.counts["compute jobs"]:
            self.failures.add(mode=self.mode, seed=self.seed, phase=self.phase, kind="jobs",
                              problems=["no search ran on a compute worker; --padding makes the indexes large enough for them"])
        return self.counts


def main():
    parser = argparse.ArgumentParser(description="Check that indexes maintained write by write equal indexes built from the keys.")
    parser.add_argument("--server", type=Path, default=ROOT / "bin/eski")
    parser.add_argument("--port", type=int, default=int(os.getenv("ESKI_CONSISTENCY_PORT", "6497")))
    parser.add_argument("--seeds", type=parse_seeds, default=parse_seeds("1-4"), help="seed range low-high")
    parser.add_argument("--steps", type=int, default=200, help="random operations per user and phase")
    parser.add_argument("--large", action="store_true", help="use seeds 1-12 and 800 operations per phase")
    parser.add_argument("--modes", default="off,labels,owners", help="comma-separated modes: off, labels, owners")
    parser.add_argument("--threads", type=int, default=0, help="keyspace and compute threads of the server, 0 through 64")
    parser.add_argument("--padding", type=int, default=0, help="further documents in every index that no write touches")
    parser.add_argument("--out", type=Path, help="empty output directory")
    args = parser.parse_args()
    if not 0 <= args.threads <= 64:
        parser.error("--threads takes 0 through 64")
    if args.padding < 0:
        parser.error("--padding takes 0 or more")
    if args.large:
        args.seeds, args.steps = parse_seeds("1-12"), 800
    modes = [m for m in args.modes.split(",") if m]
    if not modes or set(modes) - {"off", *LOGINS}:
        parser.error("modes are off, labels and owners")
    if args.port and not 1024 <= args.port <= 65535:
        parser.error("choose a non-privileged loopback port, or 0 for any free one")
    args.port = args.port or c.free_port(0)
    out = Path(tempfile.mkdtemp(prefix="eski-consistency-")) if args.out is None else args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    print("index consistency seeds %d-%d modes %s output %s" % (args.seeds[0], args.seeds[-1], ",".join(modes), out),
          flush=True)
    start = time.monotonic()
    failures = Failures()
    totals = Counter()
    rc = 0
    for mode in modes:
        for seed in args.seeds:
            folder = out / ("%s-%d" % (mode, seed))
            run = Run(args, mode, seed, folder, failures)
            try:
                totals.update(run.run())
            except (OSError, ConnectionError, RuntimeError, c.Error, ValueError, KeyError, IndexError, TypeError) as e:
                failures.add(mode=mode, seed=seed, phase=run.phase, kind="run", problems=[str(e)])
    rc = int(bool(failures.rows))
    summary = {"seeds": [args.seeds[0], args.seeds[-1]], "modes": modes, "steps": args.steps, "threads": args.threads, "counts": dict(totals),
               "failures": failures.rows, "exit_code": rc}
    if args.padding:
        summary["padding"] = args.padding
    (out / "consistency.json").write_text(json.dumps(summary, indent=1) + "\n")
    for name in sorted(totals):
        print("%-40s %d" % (name, totals[name]))
    for row in failures.rows[:20]:
        print("FAIL %s seed %s %s %s %s: %s" % (row.get("mode"), row.get("seed"), row.get("phase"), row.get("user", ""),
                                               row["kind"], json.dumps(row["problems"])[:1500]))
    if failures.rows:
        print("replay with: python3 -I test/search/consistency.py --seeds <seed> --modes <mode> --steps %d%s" % (
            args.steps, " --threads %d --padding %d" % (args.threads, args.padding) if args.threads or args.padding else ""))
    print("index consistency %s, %d failures, %.1f s" % ("passed" if rc == 0 else "failed", len(failures.rows),
                                                        time.monotonic() - start))
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
