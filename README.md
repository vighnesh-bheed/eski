<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/img/wordmark-dark.svg">
    <img src="docs/img/wordmark.svg" alt="Eski: single-node, RESP-compatible, written in Odin" width="560">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/vighnesh-bheed/eski/actions/workflows/checks.yml?query=branch%3Adev"><img src="https://github.com/vighnesh-bheed/eski/actions/workflows/checks.yml/badge.svg?branch=dev&amp;event=push" alt="Checks on dev"></a>
  <a href="docs/conformance.md"><img src="docs/img/conformance.svg" alt="Conformance baseline"></a>
</p>

<p align="center"><b>Private memory and shared knowledge for AI applications.</b></p>

Eski is an open-source, Redis-compatible database that keeps private user memory, shared knowledge, JSON documents, vectors and hybrid search in one process. Your application binds the signed-in user to each request, and Eski enforces which data that request can retrieve.

One binary. Four official SDKs. A native MCP server. Apache-2.0.

## Alice and Bob

Alice has a private refund ticket. The support team has published a refund policy for everybody. Bob has 1,000 private tickets that match a search for "refund lamp" better than anything Alice can see. All of it lies under one search index, and both users come in through one login:

| Who asks | What the search finds |
| --- | --- |
| Alice, before Bob stores anything | 2 entries: her ticket and the policy |
| Alice, after Bob stored 1,000 tickets | the same 2 entries, in the same order, with the same scores |
| Alice, limited to vetted entries | 1 entry: the policy |
| Bob | 1,001 entries: his tickets and the policy |
| A request that names nobody | nothing; it is refused |
| Alice, after the operator removed her data and the server restarted | 1 entry: the policy |

A shared index usually needs the right filter in every query, and one forgotten filter shows one user the data of another. Here the user belongs to the request and not to the query, so there is no filter to forget.

This is a [recorded demonstration](examples/memory/README.md): a program runs the story against a real server and fails when a reply differs from the [recorded one](examples/memory/verified.json). The Python, TypeScript, Go and Rust clients and the MCP server run it as well.

## What it holds

- **Private and shared data in one search.** Each entry belongs to one owner or to everybody.
- **Trust as a property of the data.** An agent can be limited to approved entries, and what it writes itself never counts as approved.
- **Text, vectors and JSON together.** Full-text, vector and hybrid search over JSON documents and hashes, and vector sets.
- **Ordinary Redis commands as well.** Strings, hashes, lists, sets, sorted sets, streams, pub/sub, transactions, Lua scripts, ACLs and persistence.
- **Checked in public.** Conformance results, models and measurements are in this repository with the commands that reproduce them.

Eski is version 0.1.0. No package and no image has been published yet, so everything below starts from a clone and builds on your machine.

## Quickstart

With Docker, this builds the server, creates random passwords and starts it on this machine only:

```sh
git clone https://github.com/vighnesh-bheed/eski.git && cd eski
docker build -t eski:local .
bash docker/prepare.sh --scoped
docker compose -f docker/compose.yaml -f docker/compose.scoped.yaml up --wait
```

Then store something for two users through one login. The client needs Python 3.11 or newer; Debian and Ubuntu keep `venv` in the package `python3-venv`:

```sh
python3 -m venv .venv && . .venv/bin/activate
pip install ./sdk/python
```

```python
from pathlib import Path
from eski import Eski, scope

password = Path("docker/private/app.password").read_text().strip()
db = Eski("127.0.0.1", 6399, username="app", password=password, decode_responses=True)

with scope(label="INTERNAL", owner="alice"):
    db.set("note", "refund the lamp")

with scope(label="INTERNAL", owner="bob"):
    print(db.get("note"))
```

It prints `None`: Bob does not see the note, and a request without a scope is refused. `alice` and `bob` stand for the user your application has signed in.

To use Eski as a plain Redis-compatible server, leave out `--scoped` and the second compose file and connect with any client as the user `app`. To build without Docker you need Linux on x86-64, the Odin release pinned in the [Dockerfile](Dockerfile), clang, OpenSSL 3 and libunwind; `./build.sh` leaves the program in `bin/eski`. [Build, run and test](docs/build-run-test.md) has the details.

## Private memory, shared knowledge

| Idea | What it does | Guide |
| --- | --- | --- |
| Owner | gives every user a private copy of the key space; data without an owner is shared | [Owners](docs/owners.md) |
| Label | a level such as `INTERNAL`; a reader sees its own level and those below | [Labels](docs/labels.md) |
| Trust | says how far a text was checked, such as `VETTED`; a reader can refuse everything below a level | [Labels](docs/labels.md) |
| Context | a handle or signed token that carries owner, label and trust, for a session or an agent | [Owners](docs/owners.md#contexts-and-signed-tokens) |
| Forget | removes one user's own data, on the order of the operator | [Owners](docs/owners.md#forget) |

The rule behind them is that hidden means missing: counts, orders, scores and statistics of a reply are the same as if the hidden data did not exist.

**Where the rule ends.** Users share one machine. How long a request takes can depend on what others store. When the whole server reaches `maxmemory`, eviction can remove keys of any user and a write of any user can be refused; quotas for every user are the way to keep them apart. The disk is shared too, and a failed save can stop the writes of everybody. The [full list](docs/owners.md#what-stays-observable) is part of the guide.

**Who the user is.** Eski checks logins of applications, not of people. Your application signs the user in and sets the owner from that session, never from user input or from the output of a model. A login that serves many owners is trusted to name the right one, so a mistake or a break-in there reaches all of them. Where that is too much trust, give a process a [login tied to one owner](docs/clients.md#three-ways-to-log-in) or a [signed token](docs/owners.md#contexts-and-signed-tokens).

**What forgetting covers.** `OWNERS FORGET` removes the user's keys, documents, vectors and index entries from the live server at once. Eski then rewrites its own snapshot and append-only log, and [`INFO persistence`](docs/owners.md#persistence-and-forgetting) shows when both no longer hold the user. Backups, copies outside the server, what your application kept elsewhere and what the user published as shared data are not covered and need their own handling.

## Search

An index is defined once, by a login that may do so, for everybody:

```python
from eski import Field

secret = Path("docker/private/curator.password").read_text().strip()
curator = Eski("127.0.0.1", 6399, username="curator", password=secret, decode_responses=True)

with scope(label="PUBLIC", trust="VETTED"):
    curator.index("memories").create("mem:", [
        Field(name="text", type="text"),
        Field(name="embedding", type="vector", dimensions=2),
    ])

with scope(label="INTERNAL", owner="alice"):
    db.documents.put("mem:1", {"text": "refund ticket for a lamp", "embedding": [1.0, 0.0]})
    found = db.index("memories").hybrid("refund lamp", "embedding", [1.0, 0.0], count=5)
    print([hit.key for hit in found.hits])
```

An index covers JSON documents or hashes and holds text, tags, numbers and vectors. Hybrid search ranks words and vectors together. Embeddings come from your application; Eski contains no model. See [search](docs/search.md), [JSON documents](docs/json.md) and [vector sets](docs/vector-sets.md). RedisVL and LangChain run on the Python client.

## Clients

All four clients are thin layers over an established Redis client. The user comes from a scope that your code sets, never from the arguments of a call, so neither a forgotten parameter nor a language model can choose another one.

Python, with redis-py:

```python
with scope(label="INTERNAL", owner="alice"):
    db.set("note", "refund the lamp")
```

TypeScript, with node-redis:

```ts
await runInScope({ label: "INTERNAL", owner: "alice" }, () => db.set("note", "refund the lamp"));
```

Go, with go-redis:

```go
alice, err := eski.WithScope(ctx, eski.Scope{Label: "INTERNAL", Owner: "alice"})
db.Set(alice, "note", "refund the lamp", 0)
```

Rust, with the redis crate:

```rust
let mut alice = client.scope(Scope::owner("alice").label("INTERNAL"))?;
let () = alice.set("note", "refund the lamp").await?;
```

One set of cases runs through all of them against a real server. See [client libraries](docs/clients.md).

## Agents

The [MCP server](docs/mcp.md) gives an agent private memory, private documents and approved knowledge over standard input and output. The operator sets the user and the trust level outside the model's reach, no tool has an argument for either, and forgetting a user is not a tool. It needs no paid service. It lowers the risk of a planted instruction by marking what was approved; it does not remove that risk.

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/img/architecture-dark.svg">
    <img src="docs/img/architecture.svg" alt="Request path: connections, parser, dispatch, keyspace, reply writer, with effects, workers, Lua engines and persistence beside it" width="960">
  </picture>
</p>

One thread owns the data. It reads complete requests from the network, runs them in order and writes the replies, so a command never sees another one half done. The label and owner of a request are settled before its handler runs. Data of different owners lives in separate partitions, and an index keeps the statistics of each reader's view apart, which is why a score does not shift when somebody else writes.

Optional worker threads can take over large searches and eligible commands; they are off by default. Lua scripts run inside the same rules as the command that called them. The engine is written in Odin with an embedded Lua 5.1.5 runtime. See [architecture](docs/architecture.md) and [threading](docs/threading.md).

## Persistence and recovery

Snapshots and an append-only log work as Redis users expect, and both carry owners and labels. Both compose setups turn the append-only log on and keep it in a volume.

The [change log](docs/change-log.md) is a separate option that neither compose setup turns on. It mirrors the append-only log into checksummed files. A companion tool, started on its own, ships them to a second directory that can be restored to a position, sealed with a key and followed by a read-only standby. The standby is a copy to switch to by hand; there is no automatic failover. See [persistence](docs/persistence.md).

## What is checked

The reference server's own test suite runs against Eski with a protected baseline, and a skipped test is listed instead of counted.

<!-- BEGIN GENERATED CONFORMANCE -->

The recorded gate preserves **1504 / 1504 baseline passes** across 28 compared units, with **0 regressions**. The expanded recorded run has **2082 passes, 0 failures and 137 skips** across 43 units, with **0 unit errors**. The observed run records **1528 passes in the 28 compared units**, including **24 additional passes** beyond the protected baseline. No test failures or unit errors were recorded; skipped tests do not establish coverage. See the [conformance record](docs/conformance.md).

| Unit | Passed | Failed | Skipped | Unit errors |
| --- | ---: | ---: | ---: | ---: |
| acl | 87 | 0 | 7 | 0 |
| acl-v2 | 36 | 0 | 1 | 0 |
| auth | 8 | 0 | 1 | 0 |
| bitfield | 18 | 0 | 1 | 0 |
| bitops | 49 | 0 | 2 | 0 |
| dump | 13 | 0 | 15 | 0 |
| expire | 62 | 0 | 8 | 0 |
| geo | 64 | 0 | 0 | 0 |
| hyperloglog | 27 | 0 | 1 | 0 |
| info | 24 | 0 | 2 | 0 |
| info-command | 3 | 0 | 0 | 0 |
| introspection | 36 | 0 | 16 | 0 |
| introspection-2 | 46 | 0 | 1 | 0 |
| keyspace | 59 | 0 | 0 | 0 |
| latency-monitor | 16 | 0 | 0 | 0 |
| lazyfree | 9 | 0 | 1 | 0 |
| limits | 0 | 0 | 1 | 0 |
| maxmemory | 27 | 0 | 5 | 0 |
| memefficiency | 5 | 0 | 2 | 0 |
| multi | 46 | 0 | 17 | 0 |
| networking | 0 | 0 | 4 | 0 |
| other | 24 | 0 | 6 | 0 |
| pause | 18 | 0 | 1 | 0 |
| protocol | 25 | 0 | 0 | 0 |
| pubsub | 47 | 0 | 0 | 0 |
| pubsubshard | 0 | 0 | 2 | 0 |
| querybuf | 3 | 0 | 0 | 0 |
| quit | 3 | 0 | 0 | 0 |
| scan | 25 | 0 | 1 | 0 |
| slowlog | 16 | 0 | 2 | 0 |
| sort | 54 | 0 | 1 | 0 |
| tracking | 58 | 0 | 0 | 0 |
| type/hash | 75 | 0 | 0 | 0 |
| type/hash-field-expire | 112 | 0 | 14 | 0 |
| type/incr | 33 | 0 | 0 | 0 |
| type/list | 281 | 0 | 14 | 0 |
| type/list-2 | 2 | 0 | 0 | 0 |
| type/list-3 | 11 | 0 | 0 | 0 |
| type/set | 117 | 0 | 3 | 0 |
| type/stream | 82 | 0 | 0 | 0 |
| type/stream-cgroups | 62 | 0 | 4 | 0 |
| type/string | 79 | 0 | 2 | 0 |
| type/zset | 320 | 0 | 2 | 0 |
| **Total** | **2082** | **0** | **137** | **0** |

<!-- END GENERATED CONFORMANCE -->

Nine projects in [Lean](proofs/README.md) model parts of the engine, among them visibility, table resizing, parsers, persistence and ranking, and compare the models with the compiled code. They cover the parts they name and not the whole server. Package tests run in debug, release and sanitizer builds, a crash test kills the server at 127 points and checks what comes back, and twin servers that differ only in hidden data have to answer the same.

```sh
bash test/run_packages.sh
./test/conformance/run.sh --suite redis --baseline test/conformance/baseline-redis.json
bash test/smoke.sh
python3 -I proofs/verify.py
```

## Recorded measurements

These are historical numbers. They were recorded on 5 November 2026 for commit [3ed9bd3](https://github.com/vighnesh-bheed/eski/commit/3ed9bd32dd3595187f9f307e4ce248cbb459488b), engine binary SHA-256 `29483534cbdaa189c1fccc2194c3c4dfcb23aaad5fdf95911deb9b8e3aabde09`, against the [servers of that time](docs/benchmarks.md#engine-identities), with one server core, persistence off and no owners or labels. Owners, labels, JSON, search and the clients did not exist in that build. The engine has changed a great deal since then and no newer comparison has been published, so nothing here describes the version in this repository. A new comparison is the next step on the [roadmap](ROADMAP.md).

<!-- BEGIN GENERATED BENCHMARKS -->

These results come from the committed [cloud-v2 dataset](bench/testbed/runs/cloud-v2/dataset.json). Every engine uses the same server CPU assignment and memory caps, separate client cores, a fresh dataset and a warmup before timing. The run records power, temperature, CPU-idle and load-generator limits. Invalid repetitions retain their reason, and client-limited measurements remain annotated. These measurements describe the recorded machine and workload; they establish no multicore scaling or universal throughput claim.

<picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/img/throughput-ratio-dark.svg">
<img alt="Eski median throughput relative to the Redis median per workload on Intel(R) Xeon(R) E-2288G CPU @ 3.70GHz: GET 64 B, pipeline 1 1.08x; SET 64 B, pipeline 1 1.12x; SET and GET 1:1, 64 B, pipeline 1 1.12x; SET and GET 1:1, 64 B, pipeline 16 1.77x; GET 1024 B, pipeline 1 1.11x; HGET, 16 fields of 64 B, pipeline 1 1.07x; SISMEMBER, 16 members, pipeline 1 1.05x; ZSCORE, 16 members, pipeline 1 1.06x." src="docs/img/throughput-ratio.svg" width="960">
</picture>

Recorded medians from `bench/testbed/runs/cloud-v2`, using valid repetitions only. These are measurements from one machine, not a claim about every workload or deployment.

| Workload | Eski ops/s | Redis ops/s | Valkey ops/s | Dragonfly ops/s |
| --- | ---: | ---: | ---: | ---: |
| GET 64 B, pipeline 1 | 285,885 | 263,891 | 259,754 | 146,333 |
| SET 64 B, pipeline 1 | 287,436 | 255,839 | 250,447 | 139,667 |
| SET and GET 1:1, 64 B, pipeline 1 | 286,969 | 257,182 | 253,437 | 140,526 |
| SET and GET 1:1, 64 B, pipeline 16 | 2,619,156 | 1,482,209 | 1,461,018 | 811,474 |
| GET 1024 B, pipeline 1 | 265,856 | 239,516 | 238,146 | 134,335 |
| HGET, 16 fields of 64 B, pipeline 1 | 258,774 | 241,966 | 240,959 | 141,464 |
| SISMEMBER, 16 members, pipeline 1 | 267,274 | 255,664 | 254,425 | 155,152 |
| ZSCORE, 16 members, pipeline 1 | 268,848 | 253,793 | 251,743 | 148,986 |

No included repetition was client limited. The observed GET 64 B pipeline 1 median throughput ratio is **1.08x Eski / Redis**. Excluded repetitions receive no inferred score. [Method, ranges, images and exclusions](docs/benchmarks.md).

Read the [benchmark method and tables](docs/benchmarks.md), the [self-contained report](bench/testbed/runs/cloud-v2/report.html) and the [recorded charts](bench/testbed/runs/cloud-v2/charts/throughput.svg).

<!-- END GENERATED BENCHMARKS -->

`python3 -I test/readme_tables.py --check` confirms that the tables match the recorded files.

## Compatibility and limits

- One node. Replication in the Redis protocol, Sentinel, Cluster and loadable modules are not part of Eski.
- Linux on x86-64. The program needs glibc 2.38 or newer, OpenSSL 3, libunwind 8 and liblzma 5.
- Owners and labels are set when the server starts. Without them Eski is a plain Redis-compatible server.
- All data has to fit in memory.
- The [conformance page](docs/conformance.md) lists the differences and the skipped tests.

<details>
<summary>All commands</summary>

<!-- BEGIN GENERATED COMMANDS -->

The running executable registers **297 top-level commands** and **424 commands including subcommands**. Compatibility stubs remain subject to the exclusions above. [Arguments and metadata summaries](docs/commands.md) come from `COMMAND DOCS`; every name below is cross-checked against `COMMAND LIST`.

| Group | Registered commands and subcommands |
| --- | --- |
| bitmap | `BITCOUNT`, `BITFIELD`, `BITFIELD_RO`, `BITOP`, `BITPOS`, `GETBIT`, `SETBIT` |
| connection | `AUTH`, `CLIENT`, `CLIENT CACHING`, `CLIENT GETNAME`, `CLIENT GETREDIR`, `CLIENT HELP`, `CLIENT ID`, `CLIENT INFO`, `CLIENT KILL`, `CLIENT LIST`, `CLIENT NO-EVICT`, `CLIENT NO-TOUCH`, `CLIENT PAUSE`, `CLIENT REPLY`, `CLIENT SETINFO`, `CLIENT SETNAME`, `CLIENT TRACKING`, `CLIENT TRACKINGINFO`, `CLIENT UNBLOCK`, `CLIENT UNPAUSE`, `CONTEXT`, `CONTEXT CREATE`, `CONTEXT DROP`, `CONTEXT HELP`, `CONTEXT INFO`, `ECHO`, `HELLO`, `LABEL`, `LABEL AS`, `LABEL COPIES`, `LABEL DECLASSIFY`, `LABEL HELP`, `LABEL OF`, `LABEL QUOTA`, `LABEL SESSION`, `LABEL WHOAMI`, `PING`, `QUIT`, `RESET`, `SELECT` |
| generic | `COPY`, `DEL`, `DUMP`, `EXISTS`, `EXPIRE`, `EXPIREAT`, `EXPIRETIME`, `KEYS`, `MIGRATE`, `MOVE`, `OBJECT`, `OBJECT ENCODING`, `OBJECT FREQ`, `OBJECT HELP`, `OBJECT IDLETIME`, `OBJECT REFCOUNT`, `PERSIST`, `PEXPIRE`, `PEXPIREAT`, `PEXPIRETIME`, `PTTL`, `RANDOMKEY`, `RENAME`, `RENAMENX`, `RESTORE`, `SCAN`, `SORT`, `SORT_RO`, `TOUCH`, `TTL`, `TYPE`, `UNLINK`, `WAIT`, `WAITAOF` |
| geo | `GEOADD`, `GEODIST`, `GEOHASH`, `GEOPOS`, `GEORADIUS`, `GEORADIUS_RO`, `GEORADIUSBYMEMBER`, `GEORADIUSBYMEMBER_RO`, `GEOSEARCH`, `GEOSEARCHSTORE` |
| hash | `HDEL`, `HEXISTS`, `HEXPIRE`, `HEXPIREAT`, `HEXPIRETIME`, `HGET`, `HGETALL`, `HINCRBY`, `HINCRBYFLOAT`, `HKEYS`, `HLEN`, `HMGET`, `HMSET`, `HPERSIST`, `HPEXPIRE`, `HPEXPIREAT`, `HPEXPIRETIME`, `HPTTL`, `HRANDFIELD`, `HSCAN`, `HSET`, `HSETNX`, `HSTRLEN`, `HTTL`, `HVALS` |
| hyperloglog | `PFADD`, `PFCOUNT`, `PFDEBUG`, `PFMERGE`, `PFSELFTEST` |
| list | `BLMOVE`, `BLMPOP`, `BLPOP`, `BRPOP`, `BRPOPLPUSH`, `LINDEX`, `LINSERT`, `LLEN`, `LMOVE`, `LMPOP`, `LPOP`, `LPOS`, `LPUSH`, `LPUSHX`, `LRANGE`, `LREM`, `LSET`, `LTRIM`, `RPOP`, `RPOPLPUSH`, `RPUSH`, `RPUSHX` |
| module | `FT._LIST`, `FT.AGGREGATE`, `FT.ALIASADD`, `FT.ALIASDEL`, `FT.ALIASUPDATE`, `FT.ALTER`, `FT.CONFIG`, `FT.CONFIG GET`, `FT.CONFIG HELP`, `FT.CONFIG SET`, `FT.CREATE`, `FT.CURSOR`, `FT.CURSOR DEL`, `FT.CURSOR GC`, `FT.CURSOR READ`, `FT.DROPINDEX`, `FT.EXPLAIN`, `FT.EXPLAINCLI`, `FT.HYBRID`, `FT.INFO`, `FT.PROFILE`, `FT.SEARCH`, `FT.TAGVALS`, `JSON.ARRAPPEND`, `JSON.ARRINDEX`, `JSON.ARRINSERT`, `JSON.ARRLEN`, `JSON.ARRPOP`, `JSON.ARRTRIM`, `JSON.CLEAR`, `JSON.DEBUG`, `JSON.DEL`, `JSON.FORGET`, `JSON.GET`, `JSON.MERGE`, `JSON.MGET`, `JSON.MSET`, `JSON.NUMINCRBY`, `JSON.NUMMULTBY`, `JSON.NUMPOWBY`, `JSON.OBJKEYS`, `JSON.OBJLEN`, `JSON.RESP`, `JSON.SET`, `JSON.STRAPPEND`, `JSON.STRLEN`, `JSON.TOGGLE`, `JSON.TYPE`, `VADD`, `VCARD`, `VDIM`, `VEMB`, `VGETATTR`, `VINFO`, `VISMEMBER`, `VLINKS`, `VRANDMEMBER`, `VRANGE`, `VREM`, `VSETATTR`, `VSIM` |
| pubsub | `PSUBSCRIBE`, `PUBLISH`, `PUBSUB`, `PUBSUB CHANNELS`, `PUBSUB HELP`, `PUBSUB NUMPAT`, `PUBSUB NUMSUB`, `PUBSUB SHARDCHANNELS`, `PUBSUB SHARDNUMSUB`, `PUNSUBSCRIBE`, `SPUBLISH`, `SSUBSCRIBE`, `SUBSCRIBE`, `SUNSUBSCRIBE`, `UNSUBSCRIBE` |
| scripting | `EVAL`, `EVAL_RO`, `EVALSHA`, `EVALSHA_RO`, `FCALL`, `FCALL_RO`, `FUNCTION`, `FUNCTION DELETE`, `FUNCTION DUMP`, `FUNCTION FLUSH`, `FUNCTION HELP`, `FUNCTION KILL`, `FUNCTION LIST`, `FUNCTION LOAD`, `FUNCTION RESTORE`, `FUNCTION STATS`, `SCRIPT`, `SCRIPT DEBUG`, `SCRIPT EXISTS`, `SCRIPT FLUSH`, `SCRIPT HELP`, `SCRIPT KILL`, `SCRIPT LOAD` |
| server | `ACL`, `ACL CAT`, `ACL DELUSER`, `ACL DRYRUN`, `ACL GENPASS`, `ACL GETUSER`, `ACL HELP`, `ACL LIST`, `ACL LOAD`, `ACL LOG`, `ACL SAVE`, `ACL SETUSER`, `ACL USERS`, `ACL WHOAMI`, `BGREWRITEAOF`, `BGSAVE`, `CHANGELOG`, `CHANGELOG APPLY`, `CHANGELOG HELP`, `CHANGELOG POSITION`, `COMMAND`, `COMMAND COUNT`, `COMMAND DOCS`, `COMMAND GETKEYS`, `COMMAND GETKEYSANDFLAGS`, `COMMAND HELP`, `COMMAND INFO`, `COMMAND LIST`, `CONFIG`, `CONFIG GET`, `CONFIG HELP`, `CONFIG RESETSTAT`, `CONFIG REWRITE`, `CONFIG SET`, `DBSIZE`, `DEBUG`, `FLUSHALL`, `FLUSHDB`, `INFO`, `LASTSAVE`, `LATENCY`, `LATENCY DOCTOR`, `LATENCY GRAPH`, `LATENCY HELP`, `LATENCY HISTOGRAM`, `LATENCY HISTORY`, `LATENCY LATEST`, `LATENCY RESET`, `LOLWUT`, `MEMORY`, `MEMORY DOCTOR`, `MEMORY HELP`, `MEMORY MALLOC-STATS`, `MEMORY PURGE`, `MEMORY STATS`, `MEMORY USAGE`, `MODULE`, `MODULE HELP`, `MODULE LIST`, `MODULE LOAD`, `MODULE LOADEX`, `MODULE UNLOAD`, `MONITOR`, `OWNERS`, `OWNERS FORGET`, `OWNERS HELP`, `OWNERS INFO`, `OWNERS LIST`, `OWNERS QUOTA`, `SAVE`, `SHUTDOWN`, `SLOWLOG`, `SLOWLOG GET`, `SLOWLOG HELP`, `SLOWLOG LEN`, `SLOWLOG RESET`, `SWAPDB`, `TIME` |
| set | `SADD`, `SCARD`, `SDIFF`, `SDIFFSTORE`, `SINTER`, `SINTERCARD`, `SINTERSTORE`, `SISMEMBER`, `SMEMBERS`, `SMISMEMBER`, `SMOVE`, `SPOP`, `SRANDMEMBER`, `SREM`, `SSCAN`, `SUNION`, `SUNIONSTORE` |
| sorted-set | `BZMPOP`, `BZPOPMAX`, `BZPOPMIN`, `ZADD`, `ZCARD`, `ZCOUNT`, `ZDIFF`, `ZDIFFSTORE`, `ZINCRBY`, `ZINTER`, `ZINTERCARD`, `ZINTERSTORE`, `ZLEXCOUNT`, `ZMPOP`, `ZMSCORE`, `ZPOPMAX`, `ZPOPMIN`, `ZRANDMEMBER`, `ZRANGE`, `ZRANGEBYLEX`, `ZRANGEBYSCORE`, `ZRANGESTORE`, `ZRANK`, `ZREM`, `ZREMRANGEBYLEX`, `ZREMRANGEBYRANK`, `ZREMRANGEBYSCORE`, `ZREVRANGE`, `ZREVRANGEBYLEX`, `ZREVRANGEBYSCORE`, `ZREVRANK`, `ZSCAN`, `ZSCORE`, `ZUNION`, `ZUNIONSTORE` |
| stream | `XACK`, `XADD`, `XAUTOCLAIM`, `XCLAIM`, `XDEL`, `XGROUP`, `XGROUP CREATE`, `XGROUP CREATECONSUMER`, `XGROUP DELCONSUMER`, `XGROUP DESTROY`, `XGROUP HELP`, `XGROUP SETID`, `XINFO`, `XINFO CONSUMERS`, `XINFO GROUPS`, `XINFO HELP`, `XINFO STREAM`, `XLEN`, `XPENDING`, `XRANGE`, `XREAD`, `XREADGROUP`, `XREVRANGE`, `XSETID`, `XTRIM` |
| string | `APPEND`, `DECR`, `DECRBY`, `GET`, `GETDEL`, `GETEX`, `GETRANGE`, `GETSET`, `INCR`, `INCRBY`, `INCRBYFLOAT`, `LCS`, `MGET`, `MSET`, `MSETNX`, `PSETEX`, `SET`, `SETEX`, `SETNX`, `SETRANGE`, `STRLEN`, `SUBSTR` |
| transactions | `DISCARD`, `EXEC`, `MULTI`, `UNWATCH`, `WATCH` |

<!-- END GENERATED COMMANDS -->

</details>

## Deployment and security

A server started without configuration has no password, so keep it on 127.0.0.1 until logins exist. The compose files do that: they create random passwords, publish the port to this machine only, run without root rights on a read-only file system and count as ready after an authenticated check. For a network, add TLS and give each application its own login with the [ACL](docs/acl.md) rights it needs. Keep the operator's login out of applications and agents.

Report a vulnerability in private, as [SECURITY.md](SECURITY.md) describes.

## Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) explains how to build, test and propose a change. The [roadmap](ROADMAP.md) says what comes next, and the [documentation index](docs/README.md) leads to everything else.

## Licence

Eski is licensed under [Apache-2.0](LICENSE). Third-party components keep their own terms, recorded in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Eski is an independent project, not affiliated with, endorsed or certified by Redis Ltd. Redis is a registered trademark of Redis Ltd.; any rights therein are reserved to Redis Ltd.
