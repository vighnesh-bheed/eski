import argparse
from collections import Counter
import json
import os
from pathlib import Path
import sys
import tempfile
import time

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import corpus as c

SIZES = {"default": (500, 200), "large": (3000, 400)}
RECALL_FLOOR = 0.95
FAILURES_SHOWN = 20


def parse_seeds(text):
    lo, _, hi = text.partition("-")
    lo, hi = int(lo), int(hi or lo)
    if hi < lo:
        raise argparse.ArgumentTypeError("a seed range is low-high")
    return list(range(lo, hi + 1))


def load(client, docs, storage, index, prefix):
    commands = []
    for i, doc in enumerate(docs):
        commands += c.write_commands(storage, "%s%d" % (prefix, i), doc)
    for argv, reply in zip(commands, client.pipeline(commands)):
        if isinstance(reply, c.Error):
            raise c.Error("loading the corpus: %s -> %s" % (c.shown(argv)[:3], reply))
    info = client.ok("FT.INFO", index)
    values = dict(zip(info[::2], info[1::2]))
    if int(values[b"num_docs"]) != len(docs):
        raise c.Error("index %s holds %s documents after loading %d" % (index, values[b"num_docs"], len(docs)))


class Oracle:
    def __init__(self, client, docs, keys, seed, size):
        self.client = client
        self.docs = docs
        self.keys = keys
        self.seed = seed
        self.size = size
        self.stats = c.Stats(docs)
        self.position = {key: i for i, key in enumerate(keys)}
        self.flat = {}
        self.recall = Counter()

    def evaluate(self, node):
        values = [c.match(node, d) for d in self.docs]
        must = {self.keys[i] for i, v in enumerate(values) if v is True}
        maybe = {self.keys[i] for i, v in enumerate(values) if v is None}
        return must, maybe

    def eligible(self, node):
        return lambda i: c.match(node, self.docs[i]) is True

    def check(self, case):
        kind = case["kind"]
        reply = self.client.call(*case["argv"])
        if isinstance(reply, c.Error):
            return ["error reply %s" % reply]
        if kind in ("filter", "scored"):
            total, keys, scores = c.search_pairs(reply, kind == "scored")
            must, maybe = self.evaluate(case["node"])
            problems = []
            got = set(keys)
            if len(got) != len(keys):
                problems.append("a key is returned twice")
            if must - got:
                problems.append("missing %s" % sorted(must - got)[:10])
            if got - must - maybe:
                problems.append("unexpected %s" % sorted(got - must - maybe)[:10])
            if total != len(keys):
                problems.append("total %d for %d returned keys" % (total, len(keys)))
            if kind == "scored" and not problems:
                expected = {key: self.stats.score(case["node"], self.position[key]) for key in keys}
                for key, score in zip(keys, scores):
                    if not c.close(score, expected[key], c.SCORE_TOLERANCE):
                        problems.append("score of %s is %r, BM25STD gives %r" % (key, score, expected[key]))
                        break
                for (a, sa), (b, sb) in zip(zip(keys, scores), zip(keys[1:], scores[1:])):
                    if sa < sb:
                        problems.append("%s scored %r comes before %s scored %r" % (a, sa, b, sb))
                        break
                    if sa == sb and self.position[a] > self.position[b]:
                        problems.append("equal scores not in document id order: %s before %s" % (a, b))
                        break
            return problems
        if kind == "sorted":
            total, rows = c.field_rows(reply)
            must, maybe = self.evaluate(case["node"])
            problems = []
            got = [key for key, _ in rows]
            if set(got) != must or total != len(got):
                problems.append("keys %d returned, total %d, expected %d" % (len(got), total, len(must)))
            values = [float(fields["n"]) for _, fields in rows]
            want = [float(self.docs[self.position[key]]["n"]) for key in got]
            if values != want:
                problems.append("returned n values differ from the documents")
            ordered = sorted(values, reverse=case["order"] == "DESC")
            if values != ordered:
                problems.append("n values are not in %s order" % case["order"])
            return problems
        if kind.startswith("knn") or kind.startswith("range"):
            total, rows = c.field_rows(reply)
            got = [key for key, _ in rows]
            dists = [float(fields["dist"]) for _, fields in rows]
            expected = c.exact_neighbours(self.docs, self.keys, case["metric"], case["vector"], self.eligible(case["node"]))
            problems = []
            if total != len(got):
                problems.append("total %d for %d returned rows" % (total, len(got)))
            if len(set(got)) != len(got):
                problems.append("a key is returned twice")
            if kind == "knn-flat":
                problems += c.check_knn(expected, got, dists, case["k"])
                self.flat[case["group"]] = got
            elif kind == "range-flat":
                problems += c.check_range(expected, got, dists, case["radius"])
                self.flat[case["group"]] = got
            else:
                exact = {key: d for d, key in expected}
                for key, d in zip(got, dists):
                    if key not in exact:
                        problems.append("%s is not eligible" % key)
                        break
                    if not c.close(d, exact[key], c.DISTANCE_TOLERANCE):
                        problems.append("distance of %s is %r, exact %r" % (key, d, exact[key]))
                        break
                if kind == "range-hnsw":
                    outside = [key for key, d in zip(got, dists) if d > case["radius"] + c.DISTANCE_TOLERANCE]
                    if outside:
                        problems.append("rows outside the radius %s" % outside[:5])
                truth = set(self.flat.get(case["group"], []))
                label = "%s-%s" % (kind, "filtered" if case["node"][0] != "all" else "plain")
                self.recall[label + "-wanted"] += len(truth)
                self.recall[label + "-found"] += len(truth & set(got))
            return problems
        if kind == "aggregate":
            must, maybe = self.evaluate(case["node"])
            if maybe:
                return []
            matched = sorted(self.position[key] for key in must)
            expected = c.expected_aggregate(self.docs, matched, case["spec"])
            return c.compare_aggregate(case["spec"], expected, c.aggregate_rows(reply))
        raise ValueError(kind)

    def wildcard(self, index):
        reply = self.client.call("FT.SEARCH", index, "*", "NOCONTENT", "WITHSCORES", "LIMIT", 0, max(1000, self.size),
                                 "DIALECT", 2)
        total, keys, scores = c.search_pairs(reply, True)
        problems = []
        if total != len(self.docs) or set(keys) != set(self.keys):
            problems.append("the wildcard returned %d of %d documents" % (len(keys), len(self.docs)))
        for key, score in zip(keys, scores):
            want = self.stats.wildcard(self.position[key])
            if not c.close(score, want, c.SCORE_TOLERANCE):
                problems.append("wildcard score of %s is %r, BM25STD gives %r" % (key, score, want))
                break
        return problems


def run(args, out):
    size, count = SIZES["large" if args.large else "default"]
    size = args.size or size
    count = args.queries or count
    folder = out / "server"
    threads = ["--compute-threads", str(args.compute_threads)] if args.compute_threads else []
    server = c.Server(args.server, args.port, folder, ["--save", "", "--appendonly", "no", *threads])
    counts = Counter()
    failures = []
    recall = Counter()
    pid = server.start()
    print("oracle server pid %d on port %d" % (pid, args.port), flush=True)
    try:
        client = c.Client(args.port)
        for seed in args.seeds:
            docs = c.corpus(seed, size)
            client.ok("FLUSHALL")
            for name in client.ok("FT._LIST"):
                client.ok("FT.DROPINDEX", name)
            for storage, index, prefix in (("hash", "oh", "doc:"), ("json", "oj", "jdoc:")):
                client.ok(*c.create_command(index, storage, prefix))
                load(client, docs, storage, index, prefix)
                keys = ["%s%d" % (prefix, i) for i in range(size)]
                oracle = Oracle(client, docs, keys, seed, size)
                problems = oracle.wildcard(index)
                counts["wildcard", not problems] += 1
                if problems:
                    failures.append({"seed": seed, "storage": storage, "kind": "wildcard",
                                     "argv": ["FT.SEARCH", index, "*", "NOCONTENT", "WITHSCORES"], "problems": problems})
                for number, case in enumerate(c.cases(seed, docs, storage, index, count)):
                    problems = oracle.check(case)
                    counts[case["kind"], not problems] += 1
                    if problems:
                        failures.append({"seed": seed, "storage": storage, "kind": case["kind"], "case": number,
                                         "argv": c.shown(case["argv"]), "problems": problems})
                recall.update(oracle.recall)
            if args.progress:
                print("seed %d done, %d failures so far" % (seed, len(failures)), flush=True)
        if threads and not c.compute_jobs(client):
            failures.append({"kind": "server", "problems": ["no search ran on a compute worker"]})
        client.close()
    finally:
        code = server.stop()
        if code not in (0, None, -15):
            failures.append({"kind": "server", "problems": ["the server exited with %s" % code]})
    rates = {}
    for label in sorted({key.rsplit("-", 1)[0] for key in recall}):
        wanted = recall[label + "-wanted"]
        rates[label] = (recall[label + "-found"] / wanted) if wanted else None
        if wanted and rates[label] < RECALL_FLOOR:
            failures.append({"kind": "recall", "problems": ["%s recall %.4f below the floor %.2f" %
                                                            (label, rates[label], RECALL_FLOOR)]})
    return counts, failures, rates, size, count


def main():
    parser = argparse.ArgumentParser(description="Check search answers against a brute-force evaluation of seeded corpora.")
    parser.add_argument("--server", type=Path, default=ROOT / "bin/eski")
    parser.add_argument("--port", type=int, default=int(os.getenv("ESKI_ORACLE_PORT", "6493")))
    parser.add_argument("--seeds", type=parse_seeds, default=parse_seeds("1-10"), help="seed range low-high")
    parser.add_argument("--large", action="store_true", help="use the large corpus and query count")
    parser.add_argument("--size", type=int, help="documents per corpus")
    parser.add_argument("--queries", type=int, help="generated cases per corpus and storage type")
    parser.add_argument("--compute-threads", type=int, default=0, help="compute threads of the server, 0 through 64")
    parser.add_argument("--out", type=Path, help="empty output directory")
    parser.add_argument("--progress", action="store_true")
    args = parser.parse_args()
    if not 0 <= args.compute_threads <= 64:
        parser.error("--compute-threads takes 0 through 64")
    if args.port and not 1024 <= args.port <= 65535:
        parser.error("choose a non-privileged loopback port, or 0 for any free one")
    args.port = args.port or c.free_port(0)
    out = Path(tempfile.mkdtemp(prefix="eski-oracle-")) if args.out is None else args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    print("search oracle seeds %d-%d output %s" % (args.seeds[0], args.seeds[-1], out), flush=True)
    start = time.monotonic()
    rc = 1
    try:
        counts, failures, rates, size, count = run(args, out)
        rc = int(bool(failures))
    except (OSError, ConnectionError, RuntimeError, c.Error, ValueError, KeyError, IndexError, TypeError) as e:
        counts, failures, rates, size, count = Counter(), [{"kind": "run", "problems": [str(e)]}], {}, None, None
        rc = 2
    kinds = sorted({kind for kind, _ in counts})
    summary = {"seeds": [args.seeds[0], args.seeds[-1]], "documents": size, "cases_per_storage": count,
               "hnsw": c.HNSW, "recall_floor": RECALL_FLOOR, "recall": rates,
               "tolerances": {"score": c.SCORE_TOLERANCE, "distance": c.DISTANCE_TOLERANCE, "geo_metres": c.GEO_BAND},
               "counts": {kind: {"passed": counts[kind, True], "failed": counts[kind, False]} for kind in kinds},
               "failures": failures, "exit_code": rc}
    if args.compute_threads:
        summary["compute_threads"] = args.compute_threads
    (out / "oracle.json").write_text(json.dumps(summary, indent=1) + "\n")
    for kind in kinds:
        print("%-12s %5d passed %4d failed" % (kind, counts[kind, True], counts[kind, False]))
    for label, rate in sorted(rates.items()):
        print("recall %s %s" % (label, "n/a" if rate is None else "%.4f" % rate))
    for failure in failures[:FAILURES_SHOWN]:
        print("FAIL seed %s %s %s: %s" % (failure.get("seed"), failure.get("storage"), failure["kind"],
                                          "; ".join(failure["problems"])))
        if "argv" in failure:
            print("  query %s" % json.dumps(failure["argv"]))
    if failures:
        print("replay a seed with: python3 -I test/search/oracle.py --seeds <seed> --size %s --queries %s%s" % (
            size, count, " --compute-threads %d" % args.compute_threads if args.compute_threads else ""))
    print("search oracle %s, %d failures, %.1f s" % ("passed" if rc == 0 else "failed", len(failures),
                                                     time.monotonic() - start))
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
