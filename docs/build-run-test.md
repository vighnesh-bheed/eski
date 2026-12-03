# Build, run and test

## Build

The server uses Linux system calls and epoll. Its host implementation is Odin and its embedded Lua runtime is C, with the Lua MIT notice retained in [third-party notices](../THIRD_PARTY_NOTICES.md#lua515). The supplied container build targets Linux amd64 and pins its compiler archive and distribution packages in [Dockerfile](../Dockerfile). Native builds need Odin, clang, OpenSSL 3 and libunwind development libraries, GNU ar, sha256sum, flock and Python. On Ubuntu, the library development packages are `libssl-dev` and `libunwind-dev`; libunwind also depends on liblzma. The label and owner test drivers also need the `openssl` command line of OpenSSL 3, which signs their tokens; on Ubuntu it is the `openssl` package. Build scripts choose `ODIN` when set, then `odin` on PATH, then `$HOME/odin/current/odin`. The compiler selected must be executable; clang must be on PATH.

Run from the repository root:

```sh
./build.sh check
./build.sh
```

The build first verifies and compiles the pinned Lua 5.1.5 sources and permissively licensed helper modules from Valkey, local patches and protection shim vendored under `third_party/lua`. Normal native builds download nothing. Generated static archives live under `.build/lua`; unchanged, hash-verified dependencies are reused. `ESKI_LUA_CC` and `ESKI_LUA_AR` select the C compiler and archiver when needed.

`check` type-checks the source, test and benchmark packages with vet and strict style and scans Odin source for comments. The default build is the optimized release executable at `bin/eski`. `./build.sh debug`, `./build.sh sanitizer` and `./build.sh thread-sanitizer` replace that same output with a debug, address-sanitized or thread-sanitized build. The VM and shim are instrumented together for either sanitizer mode. Rebuild release before comparing performance. A compiler can be selected explicitly with `ODIN=/path/to/odin ./build.sh`.

Prepare dependencies before invoking Odin directly:

```sh
bash tools/build_lua.sh all
bash tools/build_diagnostics.sh all
```

Both helpers also accept `release`, `address` or `thread` to prepare one archive. Debug and ordinary builds use the release archives. The Odin bindings select the address or thread archives through `ODIN_SANITIZER_FLAGS` when the matching sanitizer is enabled. The original C diagnostic bridge builds separately under `.build/diagnostics` and dynamically links the system libunwind library. Its cache identity covers preprocessed header contents and the actual linked library. Keep `.build` beside `src` when copying the source into another build directory; the storage test driver preserves this layout automatically.

The compiler's default target for amd64 is x86-64-v2, so every build needs a processor with SSE4.2 and POPCNT. The vector kernels of the vector set type pick a faster path at run time from the processor's CPUID and XGETBV reports: AVX2 when FMA, POPCNT and F16C are also present, then AVX-VNNI and AVX-VNNI-INT8 for 8-bit vectors, and a portable path otherwise. Graph traversal uses the fastest available kernel, while the scores that VSIM reports are computed in one fixed summation order on every path, so they do not depend on the processor.

## Run and configure

```sh
mkdir -p /tmp/eski-data
./bin/eski --bind 127.0.0.1 --port 6399 --dir /tmp/eski-data
```

The default RESP port is 6399. Bind loopback explicitly for a local instance: the default configuration has neither authentication nor protected-mode enforcement enabled. Persistent files use `dir`, which must exist. Snapshot scheduling and append-only persistence are off until configured; see [persistence](persistence.md).

The command-line forms are:

```sh
./bin/eski
./bin/eski /path/to/eski.conf
./bin/eski /path/to/eski.conf --port 6399 --loglevel verbose
./bin/eski -
./bin/eski /path/to/eski.conf --port 6399 -
./bin/eski -v
./bin/eski --version
./bin/eski -h
./bin/eski --help
```

`-` requests configuration from standard input. Configuration options can be passed as `--name value`; the `-p` shortcut is accepted for `--port`. A configuration file uses whitespace-separated directives and supports quoted arguments. Command-line directives are applied through the same configuration loader. Check actual values with `CONFIG GET`; use [server management](server.md) for runtime changes and immutable or protected settings. The CLI version output includes the project licence, while protocol version fields retain their protocol meaning.

Optional LCS compute workers use `--compute-threads 2 --compute-max-memory 128mb`. They are disabled by default and both controls are startup-only. They parallelize eligible calculations over owned snapshots while the coordinator keeps keyspace and connection ownership. See [threading](threading.md) for fallback behavior, INFO counters and the current scope.

The separate keyspace pool executes eligible commands across all supported datatype families, including string options/TTL, atomic multi-key work and nonblocking stream groups. Enable it with `--keyspace-threads N` (0 through 64, default 0) and `--keyspace-max-memory N` (default 128 MiB; zero forces coordinator execution). Both are startup-only, hidden from wildcard CONFIG discovery and inspectable by exact name. The budget covers admitted worker allocations/reservations, not process RSS. AOF and observers retain ordered coordinator publication; blocked keys, Memcached metadata, actual pressure and global operations take coordinator boundaries. See [threading](threading.md#keyspace-workers) for precise admission and memory costs.

For example:

```sh
printf 'bind 127.0.0.1\nport 6399\nmaxmemory 256mb\nmaxmemory-policy allkeys-lru\n' | ./bin/eski -
```

## Container

```sh
docker build -t eski:local .
docker volume create eski-data
docker run --rm --name eski -p 127.0.0.1:6399:6399 \
  -v eski-data:/data eski:local --bind 0.0.0.0 --port 6399 --appendonly yes
```

The runtime image runs as its unprivileged Eski user and uses `/data`. A named volume preserves local persistence across replacement containers. `bench/image.sh` builds and verifies an image manifest and can export/import an image archive; use `bash bench/image.sh --help` for its options. Its source identity covers Odin source, the vendored Lua runtime and patches, and the dependency build scripts. The image's documentation directory carries the project and applicable third-party licence notices, and its build-info records the Lua source, manifest and compiled library hashes. The Ubuntu base and linked system libraries retain their distribution licences, including glibc's LGPL terms; the project's Apache-2.0 licence does not relicense those packages.

## Verification

```sh
bash test/run_packages.sh
./test/conformance/run.sh --suite redis --baseline test/conformance/baseline-redis.json
bash test/smoke.sh
```

The package runner prepares all three Lua archives, executes native unit packages in debug, address-sanitizer and release modes, then runs the Python harness drivers. Every package and driver is one item and every item runs: a failing one prints a `FAIL` line with its last 40 log lines, and at the end the runner names every failed item and exits 1. An item's name is its two columns in the `pass` or `FAIL` line joined by a colon, such as `sanitizer:src/hnsw` or `owners-compact-workers:test/compatibility/owners_compact.py`. `--list` prints every item with its group, `--group debug,sanitizer,release,drivers` runs only the named groups, and `--only NAME,NAME` runs only the named items, so a failed driver can be rerun without the sanitizer builds. `--group drivers --keyspace-threads N --compute-threads N` runs the drivers group with workers: every driver that takes `--keyspace-threads` or `--compute-threads` runs once with the given counts, an item declared with `--keyspace-threads 0` is left out because its twin with workers is then the same run, and every driver that takes neither option is left out and named in a `without workers` line at the end; with `--list` it prints each item that would run with its arguments. `--group drivers-address` and `--group drivers-thread` run every driver that starts a server once more, as items named with an `-address` or `-thread` suffix, against a server the runner builds with `./build.sh sanitizer` or `./build.sh thread-sanitizer` into its temporary folder, or against the one `ESKI_ADDRESS_BIN` or `ESKI_THREAD_BIN` names. Each item runs with `ASAN_OPTIONS=halt_on_error=1:detect_leaks=1` or `TSAN_OPTIONS=halt_on_error=1:second_deadlock_stack=1`, both with `log_path` pointing into the item's own folder, so a report from any process the driver starts fails the item, whatever the driver does with the server's exit; the runner prints every report with its stacks. No suppression file is used. `diagnostics.py` is the one exception to `log_path`: it provokes a sanitizer report on purpose and requires it in the server log, so its reports go there. Drivers that start no server (the `--odin`, `--mode` and offline tests) are not items of these groups. The thread sanitizer runtime runs a signal handler only when the interrupted call returns, so `test/threading/run.py` skips its case that requires an exit right after a second `SIGINT` during `DEBUG SLEEP` on a thread sanitizer build; the address sanitizer and release builds run it. It writes temporary test binaries and removes them on exit. Individual packages can be tested with `odin test src/listpack -debug`; drivers such as `python3 -I test/request_parser/run.py` include their own boundary and model checks.

The LCS driver can target a separate executable with `python3 -I test/threading/run.py --server /path/to/eski`. Current datatype coverage uses `python3 -I test/threading/full_keyspace.py --server /path/to/eski`; observer/AOF/blocked-key integration uses `python3 -I test/threading/features.py --server /path/to/eski`; memory/LFU/Memcached coverage uses `python3 -I test/compatibility/memory_threading.py --server /path/to/eski`. These correctness drivers never rebuild or benchmark the supplied binary. The feature driver skips only independent reference-server replay unless `--reference-port PORT` names an explicitly disposable, empty local reference. The [threading coverage matrix](threading.md#keyspace-correctness-checks) describes each driver and sanitizer use. The package runner explicitly includes the broad datatype/feature, lifecycle, memory, transport, field-expiry AOF and Lua debugger drivers. Set `ESKI_TEST_BIN=/path/to/eski` when invoking `test/run_packages.sh` to select one existing candidate for server-based drivers; otherwise it uses `ESKI_THREADING_BIN` or `bin/eski`, with the legacy scripting-specific override preserved.

The scripting driver is `python3 -I test/scripting/run.py --server /path/to/eski`, with separate Function and debugger drivers under `test/functions` and `test/scripting`. The package runner uses `ESKI_TEST_BIN` for one prepared executable across server drivers, with the older per-driver environment settings retained as fallbacks. Cases cover source/cache behavior, persistent library state, command effects, persistence, ACL/read-only policy, Lua libraries, optional resource limits, BUSY/KILL lifetime, observers and worker boundaries. These drivers do not collect benchmarks. Reference-port modes require disposable reference instances and clear their data/cache state. See the [scripting verification commands](scripting.md#verification).

Qualification uses separate native, whole-node and upstream checkpoints. The counts below overlap between harnesses and should be read by row.

| Checkpoint | Recorded result |
| --- | --- |
| Native packages | 84 package/mode runs across debug, address-sanitizer and release, with 2,175 passing test executions. The affected main package was subsequently retested with its added logging regression: 36 cases in each mode. |
| Python package phase | All 44 driver runs passed on the prepared release candidate. This phase was executed separately from the native checkpoint. |
| Upstream conformance suite, external-server mode | All 43 selected units passed with workers disabled and with two keyspace workers: 2,082 passes, zero failures, 137 skips and zero unit errors per run. All 1,504 historical baseline passes were preserved; the compared units now contain 1,528 passes. |
| Managed scripting and Functions | 433 passes, zero failures, 41 skips and zero unit errors across the two upstream units. |
| Managed command and server units | 2,233 passes, zero failures, 91 skips and zero unit errors across 51 units, including AOF rewrite, networking, client eviction, output buffers and shutdown. |
| Managed persistence integration | 104 passes with no failures, skips or unit errors across RDB, multipart AOF and AOF integration. Utility assertions used a separately supplied, pinned reference checker. |
| Smoke | 2,428 passes and zero failures with workers disabled and with two keyspace workers, including corrupt payloads, every datatype, persistence and Memcached. The optional benchmark step was disabled. |
| Whole-node sanitizers | Ten drivers passed in each of address-sanitizer and thread-sanitizer builds. Separate field-expiry/AOF/metadata checks passed across release and both sanitizers with workers disabled and enabled. |

The final build passed the affected main-package tests, configuration/logging stress, whole-node sanitizers and container checks after the logging concurrency and shutdown fixes. The broad upstream and smoke counts are from the preceding checkpoints; each run retains its own source and executable identity. Strict checking covers 52 packages. The broad container checkpoint passed 23 portable Lua cases, 19 Function cases and 168 functional assertions; subsequent image checks cover the final configuration/logging changes, transport, scripts, Functions and persistence replacements.

Managed mode starts isolated Eski processes from pristine, checksum-verified upstream test files. The adapter replaces the upstream suite's readiness-log matching with actual endpoint readiness and omits unconditional distributed TLS setup. Test assertions remain unchanged. For example:

```sh
./test/conformance/run.sh --suite redis --managed --server "$PWD/bin/eski" \
  --units scripting,functions \
  --tags "-needs:repl -cluster -needs:cluster -large-memory"
```

The 51-unit managed run includes the curated 43 units plus `aofrw`, `client-eviction`, `obuf-limits`, `oom-score-adj`, `printver`, `replybufsize`, `shutdown` and `violations`. Use `--client /path/to/redis-cli` for tests that need the external CLI. Persistence integration selects `integration/rdb,integration/aof-multi-part,integration/aof`; utility assertions can use `--aof-checker test/conformance/aof_checker.py` with `ESKI_AOF_CHECKER_IMAGE` set to an immutable, already-local reference image ID or digest. The wrapper runs that utility without network access on owned fixture files and records its identity. The Eski server and runtime image bundle no upstream server executable or implementation source. `--tls` creates real managed fixture certificates and requires the native Tcl TLS package. See the runner's `--help` for exact selection and fixture options.

The recorded managed filter is `-needs:repl -cluster -needs:cluster -large-memory`; it does not suppress the broad `repl` tag. Modules, replication, Sentinel and Cluster are outside the product scope. Exact exclusions are recorded in `test/conformance/known-failures.txt`. Allocator and storage-representation assertions retain their actual semantics: Eski reports its own table/memory counts, and this libc build rejects active defragmentation instead of pretending to enable it. Skips, omitted units and resource limits do not establish coverage.

Two upstream JSON encoding cases over 2 GB remain unqualified after an isolated 14 GiB memory limit ended in a kernel OOM kill. Four separate upstream large escape-sequence/newline cases passed on the unchanged Lua runtime; they do not establish the JSON boundary. See [scripting verification](scripting.md#verification). Historical LCS measurements and the committed benchmark dataset describe their recorded source. Expanded keyspace/Lua performance benchmarking is deferred.

Conformance downloads the pinned upstream Tcl test suite and verifies its archive hash. It prefers a native Tcl interpreter and can use Docker when needed. `--baseline` fails when a previously passing test regresses. Without that option, the runner applies its stricter failure policy. It restarts Eski for each unit; `--external HOST:PORT` instead uses an existing server. `--keyspace-threads N` and `--compute-threads N` start the server, and with `--managed` every fixture server, with that many workers; without them the server keeps its defaults of 0, and managed fixtures keep the `compute-threads 0` they always had. The same two options work for `--suite vectorset`. Results and unit logs go to `test/conformance/results/`. See `./test/conformance/run.sh --help` for unit selection, tags, Tcl selection, ports and timeouts. The [generated conformance page](conformance.md) separates the baseline from the recorded expanded run and explains the recorded skips and coverage limits.

Run conformance before smoke on a fresh clone so smoke can use the downloaded corrupt-payload fixtures. Smoke starts its own Eski and reference containers, compares protocol replies, checks persistence and tests the memcached endpoint. `ESKI_SMOKE_PORT`, `ESKI_SMOKE_REF_PORT`, `ESKI_SMOKE_MC_PORT` and `ESKI_SMOKE_MC_REF_PORT` change its ports. `ESKI_REDIS_IMAGE` and `ESKI_MEMCACHED_IMAGE` select references. The raw socket comparisons of pub/sub, transactions, ACL and MONITOR log only the first 400 characters of each side of a difference; both full strings go to `ESKI_SMOKE_FULL_DIR`, or to a new directory under `TMPDIR` that smoke keeps, and a `full:` line under the failure names the two files. Their steps that contain `FLUSHALL` or `FLUSHDB` wait for every reply of the flushing connection before the next step. The optional `ESKI_SMOKE_BENCH=1` step is a functional benchmark invocation, not the dedicated comparison method.

Native comparison harnesses include `bash test/listtype/compare.sh`, `bash test/hashtype/compare.sh`, `bash test/settype/compare.sh`, `bash test/zsettype/compare.sh`, `bash test/bitmap/compare.sh`, `bash test/hll/compare.sh`, `bash test/geo/compare.sh` and `bash test/streamtype/compare.sh`. They build their drivers, start reference containers and compare generated operation sequences. Persistence-specific commands include `bash test/rdb/roundtrip.sh` and `bash test/aof/roundtrip.sh`. The group pages link the most relevant checks.

## Optional formal verification

The optional [formal verification projects](../proofs/README.md) group hash-table migration and memory accounting, worker rollback and expiry-aware persistence, request parsing and packed codecs, and bitfield arithmetic. Each project uses the pinned Lean toolchain to check properties of an executable model and compares selected behavior against actual Odin code with independent expectations. These projects are separate from the server build and introduce no server runtime dependency.

With the pinned Lean toolchain and Odin on PATH:

```sh
python3 -I proofs/verify.py
```

Each project documents its theorem domains, compatibility edge cases and implementation boundary. The aggregate runner verifies projects sequentially and records evidence for each covered area. Model proofs and finite implementation comparisons provide different evidence; they do not establish formal verification of the compiled Odin server. Follow the project instructions to run focused verification separately from the ordinary package and conformance suites.

Worker scheduling and fork/shutdown have separate [bounded state-space and runtime checks](../verification/README.md):

```sh
python3 -I verification/verify.py --server /absolute/path/to/qualified/eski
```

Add `--tsan-server /absolute/path/to/qualified/eski-tsan` for the targeted instrumented server checks. The scheduling harness also builds its own ThreadSanitizer control and requires the deliberate race to be detected. Supplied binaries must match the projects' pinned qualified checkpoint. These checks cover the documented finite scenarios, source-informed models and targeted real paths; they do not establish unbounded concurrency or universal race freedom. The runners start and clean up their own small local fixtures and perform no benchmarks.

## Generate the published tables

```sh
python3 -I test/readme_tables.py
python3 -I test/readme_tables.py --check
```

The generator queries `COMMAND DOCS` from a temporary Eski instance, reads the tracked baseline and observed conformance snapshot, and reads the dataset of the recorded run under `bench/testbed/runs` with the latest finish time. It updates the generated pages, README tables and SVG badges. Check mode reports drift without changing those files. It cleans up the temporary server; `--server HOST:PORT` uses an existing instance instead, and `--server-binary PATH` selects another binary.

After a real conformance run, refresh its sanitized published snapshot with:

```sh
python3 -I test/readme_tables.py --record-conformance test/conformance/results/latest-redis.json
python3 -I test/readme_tables.py --check
```

The inputs can be selected with `--baseline PATH`, `--observed-conformance PATH` and `--benchmark-results DIRECTORY_OR_DATASET_JSON`. The generated tables are historical measurements from those inputs, not a substitute for running the current tree's checks.

## Benchmark and exam workflow

`bash bench/run.sh --help` describes native and container targets, scenario selection, specification cases, plan files and CPU/memory overrides. A quick functional run is `bash bench/run.sh --quick --targets eski --scenarios get_p1 --label local`; use the scenario names printed by its help if changing that selection. `bash bench/pts.sh --help` describes the fixed profile invocations.

The dedicated-machine workflow is defined by `bench/testbed/design.json` and the server designs in `bench/testbed/designs/`; [run the comparison on a new machine](benchmarks.md#run-the-comparison-on-a-new-machine) lists the machine requirements and every command from a fresh machine to the published tables. `python3 -I bench/testbed/plans.py --out /tmp/eski-plans` renders plans. Its `gates.power_source` declares the power gate: `mains`, the default when it is absent, requires an online Mains power supply device in every sample, as on a laptop; `no-power-supply-devices` admits a server that exposes no power supply device and still holds the gate or invalidates the case when a battery, mains or other power supply device appears. `python3 -I bench/testbed/install.py install --help` describes installation over SSH; installation creates a new run root and does not start it. The installed `exam.sh` starts once on its first no-argument invocation; later no-argument calls show status. Use `exam.sh status`, `inspect`, `resume` and `collect` according to `exam.sh help`. Do not treat repeated invocations as independent runs.

Use `python3 -I bench/testbed/collect.py --help` for receipt-verified collection. `combine.py` produces the dataset, `charts.py` renders SVGs and `page.py` builds the standalone report. Every tool exposes its required paths with `--help`. `test/readme_tables.py` takes the run name from the dataset's `run.root`, expects that dataset at `bench/testbed/runs/<run>/dataset.json` and, without `--benchmark-results`, uses the recorded run there with the latest finish time. The [benchmark page](benchmarks.md) describes the committed run's workload, equal resource assignments, exclusions and client-limited observations.

### Labelled-mode A/B

[Local relative measurement](benchmarks.md#local-relative-measurement) with `bench/ab.py` compares two builds with labels off. The same workloads in label-only labelled mode run with the scheme of the labelled-mode gate, the memcached endpoint off and a default login at the top label, so that memtier's unprefixed commands run at one label; `bench/ab.py` already starts both servers with `save ""` and `appendonly no`:

```sh
LABELLED="--label-levels UNCLASSIFIED,CONFIDENTIAL,SECRET --label-compartments A,B --label-trust-levels WEB,VETTED --memcached-port 0 --user default on nopass ~* &* +@all clearance:*"
python3 -I bench/ab.py --a A_BINARY --b B_BINARY --label LABEL --out RESULTS --max-load 3 --extra-a "$LABELLED" --extra-b "$LABELLED"
python3 -I bench/ab_report.py RESULTS/LABEL --floor LABELLED_FLOOR
```

`--extra-a` and `--extra-b` are split on spaces and passed to the server without a shell, so the ACL rules need no quoting there. The floor in `bench/ab_floor.json` was recorded with labels off; labelled mode needs its own, recorded first from an A/A session of one build against itself with the same options and written with `--write-floor` to a file of its own, which `--floor` then names. The labels v1 binary accepts the same options, so A can be the labels v1 tree and B the candidate.

### Speed-pass harness

Timing on the shared development machine is not trusted, so the tools below run there at small sizes only, to show that they work and that what they check holds; their timing fields are recorded in their output files and read in a speed pass on a quiet machine with the conditions of [local relative measurement](benchmarks.md#local-relative-measurement). Each uses its own ports from 7650 by default, starts and stops its own servers by process id, and writes nothing into the checkout.

`bench/micro/store.py` measures the store's hot paths in process, without the network: insert, overwrite, hit, miss, remove and timed insert of 7-byte and 14-byte keys at a chosen key count, through the real store and table code of each source tree. `python3 -I bench/micro/store.py build --tree A=CHECKOUT_A --tree B=CHECKOUT_B --control A --work WORK` copies each tree's `src`, `third_party` and `tools` into WORK, adds the probe package `bench/micro/store` and builds it, and `--control A` builds A a second time with its source files laid out in another order, an identical-code control for layout effects; `run --work WORK --keys 20000 --reps 5 --rounds 8 --cpu N --out FILE` runs the builds in interleaved rounds, and `report FILE --base A` prints each phase in nanoseconds per operation for the base and as a ratio for the others, with the control's ratio as the noise band. It informs the store layout, the lookup forms and the role tests at the allocation points.

`bench/disasm.py` compares the machine code of procedures between two binaries, which load does not affect: `compare A B [PROC ...]` gives each procedure's instruction count in both and whether only displacements changed, `net A B [PROC ...]` lists the instructions added and removed, and `diff A B PROC` prints the changed hunks. Without names it covers the store and command hot paths. It judges a hot-path change while timing is not trusted, against the labels v1 binary or the parent build.

`bench/owners/scale.py` builds the owner scale shape: many users, each with one small key and one 128-dimension Q8 vector set element, beside a shared graph in the same set. While it loads it checks every user: its key reads back, its element is present, it counts the shared graph and its own element, it sees a shared element, it does not see its neighbour's element, and its view holds its key and the two shared keys; for a sample it also reads the vector back, finds its own element and a shared element by exact search, does not find its neighbour's element by searching with that vector, and is refused a search from the neighbour's element as from a missing one. It reports `used_memory`, allocator, resident and owner bytes per user. `--size smoke`, the default, loads 2,000 users beside 1,000 shared elements in seconds; `--size full` loads 300,000 users beside a 50,000-element graph. `--probes` adds the timing probes, recorded with `--out FILE`: the creation rate and the server CPU per user, the server's idle CPU without owners and with them, and the round trip of a user's `GET` and `VSIM` against a shared reader's, interleaved. It informs the memory per user and the cost of owner partitions under load.

`bench/owners/bytes.py --shape inline|small|hash|timed|two|five|vset --users N` reports the bytes per user of one data shape, the change in `used_memory`, `allocator_allocated`, the table lookup bytes of `MEMORY STATS`, resident memory and `owner_bytes`, after a warm-up of 2,000 users; `--extra "--owner-compact no"` measures the fixed partition form. It informs the compact partition and the savings listed for it.

`bench/owners/forms.py --users N --rounds R --out FILE` runs the compact owner partition and the fixed form (`owner-compact no`) of one binary in alternating order over the phases create, hit, miss, overwrite, ladder, compaction churn and remove, and records server CPU and wall time per phase; `--report FILE` prints the median server CPU per command of each phase in both forms. It judges the table ladder's allocations and the settle compaction.

`bench/owners/vset` is an in-process program over `src/vsettype` for the vector set owner shapes: the creation and forgetting of many owners with one element each, `view_open` and `VSIM` for one owner beside many others, a name an owner holds that is also shared, and a large shared graph seen by a shared reader, an owner without data and an owner with its own elements. Build it with `odin build bench/owners/vset -o:speed -out:WORK/vset-owners` and run `WORK/vset-owners all OWNERS GRAPH ROUNDS` (defaults 2,000, 1,000 and 200; the scale run is `all 300000 50000 4000`); it prints one JSON line per probe and exits non-zero when a check fails, such as a view of the wrong size or a set whose bytes do not return to their value before the owners. It informs the owner index, the collision scan and the compact blocks.

`bench/scripts/digest.py --a A --b B --out DIR` runs one fixed session of 1,093 script and function commands against two binaries with labels off and compares the replies byte for byte, so that a change to the script path is shown to keep every reply. `bench/scripts/load.py --binary A=PATH --binary B=PATH --mode off|labelled|owners --out FILE` is the matching load generator: `EVAL`, `EVALSHA`, `EVAL_RO` and `FCALL` of a one-key read and `GET` as the control, pipelined, binaries alternating per round, checking every reply and recording server CPU and wall time per workload; `--report FILE` prints the median server CPU per command and each binary's ratio to the first. Labelled mode measures the restore of the engine settings at the start of every run, owner mode the per-scope cache.

`bench/persist/save_load.py --server BIN --size smoke|full|custom --modes off,labels,owners --encryption off,on --out FILE` generates the same number of strings and vector set elements for every partition (a label in label mode, a user in owner mode) and, for each chosen mode with the data files plain or encrypted, times `SAVE`, a background save and the startup load, from the server's CPU time and its own log line, then checks that the digest of the whole dataset is the same after the restart. `--size full` uses 2,000 partitions. It informs the form of the partition record, the cost of encryption and the cost of validating a file at load.

`bench/persist/aof_append.py --server BIN --size smoke|full|custom --fsync always|everysec|no --out FILE` sends a pipelined run of `SET` commands spread over the partitions to servers with the append-only file off and on, labels off, a scheme and owner mode, and the log plain or encrypted, and records the server's CPU time per write and the bytes the incremental file holds per write; the byte counts are exact, the times are for a quiet machine. It informs the size of the scope prefix of a record, aliasing of owner ids in the log and the cost of sealing it.

`bench/vectorset/graph_load.py --server BIN --size smoke|full|custom --dim D --quant Q8|NOQUANT|BIN --out FILE` builds a vector set, restores its `DUMP` payload, which carries the graph, several times and compares the server's own command time with the time of the insertions that built it, which is the work the load of a payload without a graph does; every restore must give the same cardinality and the same search replies. It then saves a snapshot, restarts from it and reads the load time from the log, with the digest and the replies checked after the restart. It informs whether load should copy link rows or decode each link, and whether partitions should be validated on compute workers.

`bench/vectorset/vsim_threads.py --server BIN --size smoke|full|custom --threads 0,1,2,4 --modes off,owners --variants threaded,inline --out FILE` starts a server at each compute thread count, loads a set, and has several clients send `VSIM` commands in the default form and with `NOTHREAD`, so inline and threaded runs of the same queries meet on one server. It records throughput, the median and 99th percentile round trip, the server's CPU time and the compute jobs submitted, and fails when the hash of the replies differs between thread counts and variants of a mode, printing on standard error which runs differ (the result's `problems` say the same). Every server starts with the same dataset seed (`--seed`, default 1, passed as the hidden `label-stream-seed` setting), because a server without one draws its own and builds its own graphs, whose approximate searches can answer differently once a set is large; the result records it as `dataset_seed`. In owner mode each client reads a shared set as its own user. It informs the threshold below which a search stays inline and whether replies should be built on the worker.

Eski is an independent project, not affiliated with, endorsed or certified by Redis Ltd. Redis is a registered trademark of Redis Ltd.; any rights therein are reserved to Redis Ltd.
