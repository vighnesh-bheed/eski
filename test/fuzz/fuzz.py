import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.dont_write_bytecode = True
os.environ.pop("DEBUGINFOD_URLS", None)
sys.path.insert(0, str(HERE))
import seeds

TARGETS = ("resp", "query", "json", "jsonpath", "vfilter", "snapshot", "changelog", "ship")
DEFAULT_RUNS = 100000
DEFAULT_SEED = 1
MAX_LEN = 4096
INPUT_TIMEOUT = 10
RSS_LIMIT_MB = 2048
MALLOC_LIMIT_MB = 256
ASAN_OPTIONS = "halt_on_error=1:detect_leaks=1:abort_on_error=0:allocator_may_return_null=0:symbolize=1"
STAT = re.compile(r"^stat::(\w+):\s+(\d+)", re.M)


def odin_binary():
    given = os.environ.get("ODIN")
    if given:
        return shutil.which(given) or given
    found = shutil.which("odin")
    if found:
        return found
    fallback = Path.home() / "odin/current/odin"
    if fallback.is_file():
        return str(fallback)
    raise SystemExit("odin compiler not found; set ODIN or put odin on PATH")


def build(target, out):
    ir = out / "ir"
    objects = out / "objects"
    for folder in (ir, objects):
        shutil.rmtree(folder, ignore_errors=True)
        folder.mkdir(parents=True)
    subprocess.run([odin_binary(), "build", str(HERE / "harness"), "-build-mode:llvm-ir", "-no-entry-point",
                    "-define:FUZZ_TARGET=" + target, "-debug", "-out:" + str(ir)],
                   check=True, cwd=ROOT)
    units = sorted(ir.glob("*.ll"))
    if not units:
        raise SystemExit("odin emitted no LLVM IR for target " + target)

    def compile_unit(pair):
        index, unit = pair
        obj = objects / ("%04d.o" % index)
        subprocess.run(["clang", "-O1", "-g", "-Wno-override-module", "-fsanitize=fuzzer-no-link,address",
                        "-c", str(unit), "-o", str(obj)], check=True)
        return obj

    with ThreadPoolExecutor(max_workers=4) as pool:
        built = list(pool.map(compile_unit, enumerate(units)))
    binary = out / ("fuzz-" + target)
    subprocess.run(["clang", "-fsanitize=fuzzer,address", *map(str, built), "-o", str(binary), "-lm", "-lpthread"],
                   check=True)
    shutil.rmtree(ir)
    shutil.rmtree(objects)
    return binary


def write_seeds(target, folder):
    folder.mkdir(parents=True, exist_ok=True)
    for index, item in enumerate(seeds.SEEDS[target]):
        (folder / ("seed-%03d" % index)).write_bytes(item)


def write_dictionary(target, path):
    lines = []
    for token in seeds.DICTIONARIES[target]:
        escaped = "".join(chr(c) if 32 <= c < 127 and c not in (34, 92) else "\\x%02x" % c for c in token)
        lines.append('"%s"' % escaped)
    path.write_text("\n".join(lines) + "\n")


def environment():
    env = dict(os.environ)
    env["ASAN_OPTIONS"] = ASAN_OPTIONS
    return env


def flags(args, artifacts):
    return ["-max_len=%d" % MAX_LEN, "-timeout=%d" % INPUT_TIMEOUT, "-rss_limit_mb=%d" % RSS_LIMIT_MB,
            "-malloc_limit_mb=%d" % MALLOC_LIMIT_MB, "-artifact_prefix=%s/" % artifacts, "-print_final_stats=1"]


def fuzz(target, binary, args, work):
    corpus = work / "corpus"
    initial = work / "seeds"
    artifacts = work / "artifacts"
    for folder in (corpus, initial, artifacts):
        shutil.rmtree(folder, ignore_errors=True)
        folder.mkdir(parents=True)
    write_seeds(target, initial)
    dictionary = work / (target + ".dict")
    write_dictionary(target, dictionary)
    command = [str(binary), "-seed=%d" % args.seed, "-runs=%d" % args.runs, "-dict=%s" % dictionary,
               *flags(args, artifacts), str(corpus), str(initial)]
    print("fuzz %s seed %d runs %d" % (target, args.seed, args.runs), flush=True)
    started = time.monotonic()
    log = work / "fuzz.log"
    with log.open("wb") as handle:
        status = subprocess.run(command, stdout=handle, stderr=subprocess.STDOUT, env=environment(),
                                timeout=args.limit).returncode
    seconds = round(time.monotonic() - started, 2)
    text = log.read_text(errors="replace")
    stats = {name: int(value) for name, value in STAT.findall(text)}
    found = sorted(str(path) for path in artifacts.iterdir())
    saved = []
    if found and args.save:
        args.save.mkdir(parents=True, exist_ok=True)
        for path in found:
            destination = args.save / ("%s-seed%d-%s" % (target, args.seed, Path(path).name))
            shutil.copy2(path, destination)
            saved.append(str(destination))
    row = {"target": target, "seed": args.seed, "runs": args.runs, "exit_code": status, "seconds": seconds,
           "executed": stats.get("number_of_executed_units"), "peak_rss_mb": stats.get("peak_rss_mb"),
           "corpus": len(list(corpus.iterdir())), "artifacts": saved or found}
    if status != 0 or found:
        tail = text.splitlines()[-60:]
        print("\n".join(tail), file=sys.stderr)
        print("FAIL fuzz %s seed %d after %s executions: exit %d, saved %s" % (
            target, args.seed, row["executed"], status, ", ".join(row["artifacts"]) or "nothing"), flush=True)
    else:
        print("pass fuzz %s seed %d: %s executions, corpus %d, %s s" % (
            target, args.seed, row["executed"], row["corpus"], seconds), flush=True)
    return row


def replay(target, binary, args, work):
    artifacts = work / "artifacts"
    artifacts.mkdir(parents=True, exist_ok=True)
    status = 0
    for item in args.replay:
        result = subprocess.run([str(binary), *flags(args, artifacts), "-runs=1", str(item)], env=environment(),
                                capture_output=True, text=True, timeout=args.limit)
        verdict = "pass" if result.returncode == 0 else "FAIL"
        print("%s replay %s %s" % (verdict, target, item), flush=True)
        if result.returncode != 0:
            print("\n".join(result.stderr.splitlines()[-60:]), file=sys.stderr)
            status = 1
    return status


def minimize(target, binary, args, work):
    destination = args.minimize.with_name(args.minimize.name + ".min")
    command = [str(binary), "-minimize_crash=1", "-runs=%d" % args.runs, "-exact_artifact_path=%s" % destination,
               "-max_len=%d" % MAX_LEN, "-timeout=%d" % INPUT_TIMEOUT, "-malloc_limit_mb=%d" % MALLOC_LIMIT_MB,
               str(args.minimize)]
    subprocess.run(command, env=environment(), capture_output=True, timeout=args.limit, cwd=work)
    if destination.is_file():
        print("minimised %s to %d bytes: %s" % (args.minimize, destination.stat().st_size, destination), flush=True)
        return 0
    print("minimisation of %s left no smaller crashing input" % args.minimize, flush=True)
    return 1


def main():
    parser = argparse.ArgumentParser(description="Coverage-guided fuzzing of Eski's input parsers under the address sanitizer.")
    parser.add_argument("--target", action="append", choices=TARGETS, help="target to run; repeat it, default every target")
    parser.add_argument("--runs", type=int, default=DEFAULT_RUNS, help="inputs to execute per target")
    parser.add_argument("--seed", type=int, default=DEFAULT_SEED, help="libFuzzer seed, printed with every run")
    parser.add_argument("--limit", type=int, default=3600, help="seconds one target may take before it fails")
    parser.add_argument("--work", type=Path, help="folder for builds, corpora and logs; a temporary one by default")
    parser.add_argument("--save", type=Path, help="folder that receives a copy of every crashing input")
    parser.add_argument("--summary", type=Path, help="JSON file that receives one row per target")
    parser.add_argument("--replay", type=Path, nargs="+", help="run the saved inputs once each against the one --target")
    parser.add_argument("--minimize", type=Path, help="shrink one saved crashing input of the one --target")
    parser.add_argument("--list", action="store_true", help="print the target names and exit")
    args = parser.parse_args()
    if args.list:
        print("\n".join(TARGETS))
        return 0
    if args.runs < 1:
        parser.error("--runs must be at least 1")
    targets = args.target or list(TARGETS)
    if (args.replay or args.minimize) and len(targets) != 1:
        parser.error("--replay and --minimize take exactly one --target")
    if not shutil.which("clang"):
        parser.error("clang is not on PATH")
    holder = None
    if args.work:
        work = args.work.resolve()
        work.mkdir(parents=True, exist_ok=True)
    else:
        holder = tempfile.TemporaryDirectory(prefix="eski-fuzz-")
        work = Path(holder.name)
    if args.save:
        args.save = args.save.resolve()
    try:
        rows = []
        status = 0
        for target in targets:
            folder = work / target
            folder.mkdir(parents=True, exist_ok=True)
            binary = build(target, folder)
            if args.replay:
                return replay(target, binary, args, folder)
            if args.minimize:
                return minimize(target, binary, args, folder)
            row = fuzz(target, binary, args, folder)
            rows.append(row)
            if row["exit_code"] != 0 or row["artifacts"]:
                status = 1
        if args.summary:
            args.summary.write_text(json.dumps({"seed": args.seed, "runs": args.runs, "targets": rows}, indent=2) + "\n")
        print("%d of %d fuzz targets failed" % (sum(1 for r in rows if r["exit_code"] or r["artifacts"]), len(rows)), flush=True)
        return status
    finally:
        if holder:
            holder.cleanup()


if __name__ == "__main__":
    raise SystemExit(main())
