import argparse
from collections import Counter
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import compare
import corpus as c

wire = compare.wire
DEFAULT_SIZE = 300
DEFAULT_QUERIES = 150
SHOWN = 20


def parse_seeds(text):
    lo, _, hi = text.partition("-")
    lo, hi = int(lo), int(hi or lo)
    if hi < lo:
        raise argparse.ArgumentTypeError("a seed range is low-high")
    return list(range(lo, hi + 1))


def as_bytes(argv):
    return [arg if isinstance(arg, bytes) else str(arg).encode() for arg in argv]


def load_listed(path):
    data = json.loads(path.read_text())
    listed = {}
    for group in data["categories"]:
        if not group.get("id") or not group.get("reason") or not group.get("must_match") or group["id"] in listed:
            raise ValueError("listed generated differences need distinct ids, a reason and what must still match")
        if group["id"] not in RULES:
            raise ValueError("listed difference %s has no rule in the comparison" % group["id"])
        listed[group["id"]] = group
    return listed


RULES = {}


def rule(name):
    def register(function):
        RULES[name] = function
        return function
    return register


def distance_rows(node):
    data = compare.fields(node) if node.kind == b"%" else None
    out = []
    if data is not None:
        for hit in compare.children(data.get(b"results"), b"*") or []:
            values = compare.fields(hit)
            extra = compare.fields(values.get(b"extra_attributes")) if values else None
            if not extra or b"dist" not in extra or b"id" not in values:
                return None
            out.append((wire.text(values[b"id"]), wire.text(extra[b"dist"])))
        return out
    items = compare.children(node, b"*")
    if items is None or not items or items[0].kind != b":" or len(items) % 2 != 1:
        return None
    for key, value in zip(items[1::2], items[2::2]):
        extra = compare.fields(value)
        if extra is None or b"dist" not in extra:
            return None
        out.append((wire.text(key), wire.text(extra[b"dist"])))
    return out


@rule("hnsw-approximate")
def hnsw_approximate(argv, eski, redis, probe):
    if argv[0].upper() != b"FT.SEARCH" or not re.search(rb"@vh_[a-z0-9]+[:\s$]", argv[2] + b" "):
        return False
    mine, theirs = distance_rows(eski), distance_rows(redis)
    if mine is None or theirs is None:
        return False
    if b"KNN" in argv[2] and len(mine) != len(theirs):
        return False
    for rows in (mine, theirs):
        values = [float(d) for _, d in rows]
        if values != sorted(values) or len({key for key, _ in rows}) != len(rows):
            return False
    common = dict(mine).keys() & dict(theirs).keys()
    return all(compare.distance_close(dict(mine)[key], dict(theirs)[key]) for key in common)


def search_view(node, argv):
    upper = [arg.upper() for arg in argv]
    sort_field = argv[upper.index(b"SORTBY") + 1] if b"SORTBY" in upper else None
    data = compare.fields(node) if node.kind == b"%" else None
    if data is not None:
        hits = compare.children(data.get(b"results"), b"*")
        if hits is None:
            return None
        rest = sorted(key.raw + value.raw for key, value in zip(node.value[::2], node.value[1::2]) if wire.text(key) != b"results")
        keys = []
        for hit in hits:
            values = compare.fields(hit)
            extra = compare.fields(values.get(b"extra_attributes")) if values and b"extra_attributes" in values else {}
            if values is None or extra is None:
                return None
            keys.append(extra[sort_field].raw if sort_field and sort_field in extra else None)
        return rest, sorted(hit.raw for hit in hits), keys
    items = compare.children(node, b"*")
    if items is None or not items or items[0].kind != b":":
        return None
    rows, keys = [], []
    step = 1 if b"NOCONTENT" in upper else 2
    if (len(items) - 1) % step:
        return None
    for i in range(1, len(items), step):
        row = b"".join(item.raw for item in items[i:i + step])
        rows.append(row)
        extra = compare.fields(items[i + 1]) if step == 2 else None
        keys.append(extra[sort_field].raw if extra and sort_field and sort_field in extra else None)
    return [items[0].raw], sorted(rows), keys


@rule("prefix-expansion-score")
def prefix_expansion_score(argv, eski, redis, probe):
    upper = [arg.upper() for arg in argv]
    if upper[0] != b"FT.SEARCH" or b"WITHSCORES" in upper or not re.search(rb"[a-z]\*", argv[2]):
        return False
    mine, theirs = search_view(eski, argv), search_view(redis, argv)
    return mine is not None and mine == theirs


def scored_rows(node):
    data = compare.fields(node) if node.kind == b"%" else None
    if data is not None:
        out = []
        for hit in compare.children(data.get(b"results"), b"*") or []:
            values = compare.fields(hit)
            if values is None or b"id" not in values or b"score" not in values:
                return None
            out.append((wire.text(values[b"id"]), wire.text(values[b"score"])))
        return out
    items = compare.children(node, b"*")
    if items is None or not items or items[0].kind != b":" or len(items) % 2 != 1:
        return None
    return [(wire.text(key), wire.text(score)) for key, score in zip(items[1::2], items[2::2])]


def plain_keys(node):
    data = compare.fields(node) if node.kind == b"%" else None
    if data is not None:
        return [wire.text(compare.fields(hit).get(b"id")) for hit in compare.children(data.get(b"results"), b"*") or []]
    items = compare.children(node, b"*")
    return None if items is None or not items else [wire.text(key) for key in items[1:]]


@rule("equal-score-order")
def equal_score_order(argv, eski, redis, probe):
    upper = [arg.upper() for arg in argv]
    if upper[0] != b"FT.SEARCH" or b"NOCONTENT" not in upper or set(upper) & {b"WITHSCORES", b"SORTBY", b"PARAMS"}:
        return False
    mine, theirs = plain_keys(eski), plain_keys(redis)
    if mine is None or theirs is None or sorted(mine) != sorted(theirs) or len(set(mine)) != len(mine):
        return False
    if eski.kind == b"%":
        rest = lambda node: sorted(k.raw + v.raw for k, v in zip(node.value[::2], node.value[1::2]) if wire.text(k) != b"results")
        if rest(eski) != rest(redis):
            return False
    elif eski.value[0].raw != redis.value[0].raw:
        return False
    scored_eski, scored_redis = probe(argv + [b"WITHSCORES"])
    a, b = scored_rows(scored_eski), scored_rows(scored_redis)
    if a is None or b is None or [k for k, _ in a] != mine or [k for k, _ in b] != theirs:
        return False
    if sorted(a) != sorted(b):
        return False
    return [score for _, score in a] == [score for _, score in b]


def check_sent(argv):
    if b";" in argv[2] or re.search(rb"\{\s*;", argv[2]):
        raise ValueError("a generated query holds a semicolon")
    compare.guard(argv)


class Generated:
    def __init__(self, ports, listed, out):
        self.ports = ports
        self.listed = listed
        self.out = out
        self.conns = {}
        self.counts = Counter()
        self.statuses = Counter()
        self.rows = []
        self.normalizations = Counter()
        self.probes = 0
        self.jobs = None

    def connection(self, proto):
        if proto not in self.conns:
            self.conns[proto] = [wire.Conn(port, proto, 30) for port in self.ports]
        return self.conns[proto]

    def close(self):
        for pair in self.conns.values():
            for conn in pair:
                conn.close()

    def reset(self):
        for conn in self.connection(2):
            for name in compare.children(conn.call([b"FT._LIST"]), b"*", b"~") or []:
                if conn.call([b"FT.DROPINDEX", wire.text(name)]).raw != b"+OK\r\n":
                    raise ValueError("could not drop an index")
            if conn.call([b"FLUSHALL", b"SYNC"]).raw != b"+OK\r\n":
                raise ValueError("could not clear a database")
            if compare.children(conn.call([b"FT._LIST"]), b"*", b"~") or conn.call([b"DBSIZE"]).raw != b":0\r\n":
                raise ValueError("a database still holds keys or indexes after a reset")

    def setup(self, argv):
        argv = as_bytes(argv)
        replies = [conn.call(argv) for conn in self.connection(2)]
        if replies[0].raw != replies[1].raw:
            raise ValueError("setup command %s answered %r and %r" % (c.shown(argv)[:3], replies[0].raw[:200], replies[1].raw[:200]))

    def load(self, commands):
        commands = [as_bytes(argv) for argv in commands]
        for start in range(0, len(commands), 200):
            chunk = commands[start:start + 200]
            answers = [conn.pipeline(chunk) for conn in self.connection(2)]
            if [n.raw for n in answers[0]] != [n.raw for n in answers[1]]:
                raise ValueError("loading the corpus produced different write replies")

    def wait_indexed(self, index):
        until = time.monotonic() + 30
        pending = list(self.connection(2))
        while pending and time.monotonic() < until:
            for conn in list(pending):
                info = compare.fields(conn.call([b"FT.INFO", index.encode()]))
                if info and wire.text(info.get(b"indexing")) == b"0" and wire.text(info.get(b"percent_indexed")) == b"1":
                    pending.remove(conn)
            if pending:
                time.sleep(0.02)
        if pending:
            raise ValueError("index %s did not finish its initial scan" % index)

    def probe(self, proto):
        def send(argv):
            check_sent(argv)
            eski_conn, redis_conn = self.connection(proto)
            self.probes += 1
            return eski_conn.call(argv), redis_conn.call(argv)
        return send

    def case(self, case_id, case, proto):
        argv = as_bytes(case["argv"])
        check_sent(argv)
        eski_conn, redis_conn = self.connection(proto)
        redis = redis_conn.call(argv)
        eski = eski_conn.call(argv)
        actual, actual_rule = compare.normalize(argv, eski)
        reference, reference_rule = compare.normalize(argv, redis)
        for name in {actual_rule, reference_rule} - {None}:
            self.normalizations[name] += 1
        status, category = "passed", None
        if actual != reference and compare.distance_equivalent(argv, actual, reference):
            self.normalizations["distance-tolerance"] += 1
        elif actual != reference:
            status = "unexpected"
            for name, group in self.listed.items():
                if RULES[name](argv, compare.parse_reply(actual), compare.parse_reply(reference), self.probe(proto)):
                    status, category = "listed", name
                    break
        self.statuses[status] += 1
        self.counts[case["kind"], status] += 1
        if redis.kind == b"-" or eski.kind == b"-":
            self.counts[case["kind"], "error-replies"] += 1
        if status != "passed":
            row = {"id": case_id, "kind": case["kind"], "status": status, "argv": c.shown(argv),
                   "eski": wire.esc(actual[:16384]), "redis": wire.esc(reference[:16384])}
            if category:
                row["category"] = category
            self.rows.append(row)


def run(args, out):
    listed = load_listed(args.expected)
    size, count = args.size, args.queries
    generated = Generated((args.port, args.reference_port), listed, out)
    with ExitStack() as stack:
        stack.enter_context(compare.reference_server(args.reference_port, out / "redis", name=args.reference_name))
        stack.enter_context(compare.eski_server(args.port, out / "eski", args.server.resolve(), {"compute": args.compute_threads}))
        stack.callback(generated.close)
        for seed in args.seeds:
            docs = c.corpus(seed, size)
            generated.reset()
            for storage, index, prefix in (("hash", "gh%d" % seed, "doc:"), ("json", "gj%d" % seed, "jdoc:")):
                generated.setup(c.create_command(index, storage, prefix))
                generated.wait_indexed(index)
                commands = []
                for i, doc in enumerate(docs):
                    commands += c.write_commands(storage, "%s%d" % (prefix, i), doc)
                generated.load(commands)
                generated.wait_indexed(index)
                for number, case in enumerate(c.cases(seed, docs, storage, index, count)):
                    proto = 3 if number % 4 == 3 else 2
                    generated.case("generated/resp%d/%d-%s-%d" % (proto, seed, storage, number), case, proto)
            if args.progress:
                print("seed %d done" % seed, flush=True)
        if args.compute_threads:
            client = c.Client(args.port)
            generated.jobs = c.compute_jobs(client)
            client.close()
    return generated


def main():
    parser = argparse.ArgumentParser(description="Compare Eski and the reference on seeded corpora and generated queries.")
    parser.add_argument("--server", type=Path, default=ROOT / "bin/eski")
    parser.add_argument("--port", type=int, default=int(os.getenv("ESKI_GENERATED_PORT", "6495")))
    parser.add_argument("--reference-port", type=int, default=int(os.getenv("ESKI_GENERATED_REF_PORT", "6496")))
    parser.add_argument("--reference-name", help="container name for the reference")
    parser.add_argument("--seeds", type=parse_seeds, default=parse_seeds("1-10"), help="seed range low-high")
    parser.add_argument("--size", type=int, default=DEFAULT_SIZE, help="documents per corpus, at most 1000")
    parser.add_argument("--queries", type=int, default=DEFAULT_QUERIES, help="generated cases per corpus and storage type")
    parser.add_argument("--large", action="store_true", help="use 1000 documents and 400 cases per corpus")
    parser.add_argument("--compute-threads", type=int, default=0, help="compute threads of the Eski server, 0 through 64")
    parser.add_argument("--expected", type=Path, default=HERE / "generated-expected.json")
    parser.add_argument("--out", type=Path, help="empty output directory")
    parser.add_argument("--progress", action="store_true")
    args = parser.parse_args()
    if args.large:
        args.size, args.queries = 1000, 400
    if not 1 <= args.size <= 1000:
        parser.error("the reference comparison keeps every LIMIT at or below 1,000, so --size is at most 1000")
    if not 0 <= args.compute_threads <= 64:
        parser.error("--compute-threads takes 0 through 64")
    if args.port == args.reference_port or not all(1024 <= p <= 65535 for p in (args.port, args.reference_port)):
        parser.error("choose two distinct non-privileged loopback ports")
    try:
        out = compare.output_directory(args.out, "eski-generated-")
    except (OSError, ValueError) as e:
        parser.exit(2, "generated comparison: %s\n" % e)
    signal.signal(signal.SIGTERM, compare.interrupted)
    print("generated reference comparison seeds %d-%d output %s" % (args.seeds[0], args.seeds[-1], out), flush=True)
    start = time.monotonic()
    report = {"seeds": [args.seeds[0], args.seeds[-1]], "documents": args.size, "cases_per_storage": args.queries,
              "reference_image": compare.IMAGE}
    rc = 2
    generated = None
    try:
        generated = run(args, out)
        rc = int(generated.statuses["unexpected"] > 0 or not sum(generated.statuses.values()) or generated.jobs == 0)
    except (ValueError, OSError, wire.ServerGone, subprocess.SubprocessError, KeyError, TypeError, IndexError,
            KeyboardInterrupt, RuntimeError) as e:
        report["error"] = str(e) or type(e).__name__
        print("generated comparison:", report["error"], file=sys.stderr)
    if generated is not None:
        kinds = sorted({kind for kind, _ in generated.counts})
        report.update(statuses=dict(generated.statuses), normalizations=dict(generated.normalizations), probes=generated.probes,
                      counts={kind: {s: generated.counts[kind, s] for s in ("passed", "listed", "unexpected", "error-replies")}
                              for kind in kinds},
                      listed={name: {"reason": g["reason"], "must_match": g["must_match"]} for name, g in generated.listed.items()},
                      cases=generated.rows)
        for kind in kinds:
            print("%-12s %5d passed %4d listed %4d unexpected %4d error replies" % (
                kind, generated.counts[kind, "passed"], generated.counts[kind, "listed"],
                generated.counts[kind, "unexpected"], generated.counts[kind, "error-replies"]))
        for row in [r for r in generated.rows if r["status"] == "unexpected"][:SHOWN]:
            print("UNEXPECTED %s %s" % (row["id"], json.dumps(row["argv"])))
            print("  eski  %s" % row["eski"][:400])
            print("  redis %s" % row["redis"][:400])
        if generated.jobs is not None:
            report.update(compute_threads=args.compute_threads, compute_jobs=generated.jobs)
            print("%d searches ran on compute workers" % generated.jobs)
    report["exit_code"] = rc
    (out / "generated.json").write_text(json.dumps(report, indent=1) + "\n")
    print("generated reference comparison %s, %.1f s" % ("passed" if rc == 0 else "failed", time.monotonic() - start))
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
