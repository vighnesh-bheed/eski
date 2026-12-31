# Roadmap

Eski gives AI applications private memory and shared knowledge in one database: one program on one machine that holds user memory, documents, vectors and shared entries, and enforces which of them a request can retrieve. This page says what is built, what is being prepared and what is not planned. It promises no dates.

## What is built

| Part | What it adds | Evidence and what is open |
| --- | --- | --- |
| Command surface | The single-node commands of the data types, transactions, pub/sub, Lua, ACLs and persistence | The groups below and the [conformance record](docs/conformance.md), with skipped tests listed |
| Vector sets | The vector set type with quantisation, filters and threaded queries | [Guide](docs/vector-sets.md), native comparison and the reference's own tests |
| JSON and search | JSON documents, and full-text, vector and hybrid search over JSON and hashes | [Search](docs/search.md) and [JSON](docs/json.md) guides with their recorded differences |
| Access labels | Levels, compartments and trust on every entry, so one server can hold data for readers with different clearances. Hidden data is treated as missing in every reply. | [Guide](docs/labels.md) with the recorded differences and what stays observable. Covers persistence, search and the keyspace workers. |
| Owners | A private copy of the key space for every user next to shared data, quotas, contexts, signed tokens and forgetting a user | [Guide](docs/owners.md) with the limits of the guarantee: timing, eviction and refusals when the whole server runs out of memory, the shared disk, and copies made before a user was forgotten |
| Change log | An optional mirror of the append-only log, and a tool that ships it to a second copy, which can be restored to a position, sealed with a key and followed by a read-only standby | [Guide](docs/change-log.md); off by default, set up separately, and switching to the standby is manual |
| Simulation | Seeded runs over models of disk and network, and native restart checks | [Guide](docs/simulation.md); long runs remain open |
| Clients and MCP server | Python, TypeScript, Go and Rust clients and a server for agents that carry the user with every request | [Clients](docs/clients.md) and [MCP](docs/mcp.md); not in a public registry yet |

## What comes next

In this order:

| Step | Done when |
| --- | --- |
| 1. Benchmarks of the current engine | A complete run on a dedicated machine is recorded with its method, its raw data, its losses and its exclusions, and replaces the comparison of November 2026. |
| 2. Website | Visitors can follow the [memory example](examples/memory/README.md) with its recorded replies and read the measurements. |
| 3. Deployment templates | A server can be set up on a rented machine from a tested description, with logins, TLS and backups. |
| 4. First public release | Every check passes on the version to be released, and packages, image and archive are published as [Releasing](docs/releasing.md) describes. |

A built-in embedding model is an idea and not a plan. Embeddings come from the application.

## Delivered command groups

Eski implements a single-node command surface and verifies it through package tests, differential harnesses, smoke comparisons and an upstream-suite baseline gate. The generated [conformance report](docs/conformance.md) records the expanded suite and the preserved historical baseline. An implemented group remains subject to that evidence; it does not imply that every selected upstream test passes.

| Group | Delivered scope and verification condition |
| --- | --- |
| Strings and keys | String writes, reads, ranges, numeric operations and lifecycle commands are implemented; completion requires the `type/string`, `type/incr` and `keyspace` units, the string tests and smoke comparisons to agree on the supported behaviour. See [strings](docs/strings-and-keys.md) and [keyspace](docs/keyspace.md). |
| Hashes | Field operations, scans, sampling and field expiry are implemented; completion requires `type/hash` and `type/hash-field-expire`, package tests and the native hash comparison to preserve replies and stored data. See [hashes](docs/hashes.md). |
| Lists | Mutation, movement and blocking pops are implemented; completion requires `type/list`, `type/list-2`, `type/list-3`, blocking tests and native comparison, including the mutation-counter cases recorded by the historical suite. See [lists](docs/lists.md). |
| Sets | Membership, sampling, algebra and codecs are implemented; completion requires `type/set`, package/storage tests and native comparisons over each representation. See [sets](docs/sets.md). |
| Sorted sets | Ranked/score/lexical ranges, algebra, sampling and blocking pops are implemented; completion requires `type/zset`, numerical/storage tests and native comparisons. See [sorted sets](docs/sorted-sets-and-geo.md). |
| Bitmaps and HyperLogLog | Bit operations, fields and probabilistic cardinality are implemented; completion requires `bitops`, `bitfield`, `hyperloglog` and the corresponding native/model checks. See [bitmaps and HLL](docs/bitmaps-and-hyperloglog.md). |
| Geospatial operations | Coordinate storage, distance and radius/shape searches are implemented; completion requires `geo` and the native coordinate/search comparison. See [geo](docs/sorted-sets-and-geo.md#geospatial-operations). |
| Streams | Record storage, trimming, reads and consumer groups are implemented; completion requires `type/stream`, `type/stream-cgroups`, storage/group tests and the stream comparison. See [streams](docs/streams.md). |
| Pub/sub, notifications and tracking | Subscription delivery and local invalidations are implemented; completion requires `pubsub`, `pubsubshard`, `tracking` and channel/output-buffer comparisons for the supported single-node behaviour. See [delivery and tracking](docs/pubsub-notifications-tracking.md). |
| Transactions and blocking | Queuing, watches and wait registries are implemented; completion requires `multi`, the blocking package tests and the supported blocking cases in list, sorted-set and stream checks. See [transactions](docs/transactions.md). |
| Lua scripts and Functions | Lua 5.1.5 EVAL/EVALSHA, read-only variants, source caching, executable Function libraries and interactive debugging are implemented. Dedicated lifecycle, ABI, sanitizer, persistence, ACL, cancellation and observer tests supplement managed upstream checks, with the resource boundary recorded in the scripting guide. See [scripting](docs/scripting.md). |
| Persistence | RDB, append-only files and payload transfer are implemented; completion requires `dump`, persistence/codec tests, restart/corruption checks and the smoke persistence round trips. See [persistence](docs/persistence.md). |
| Server and client management | Configuration, protocol negotiation, introspection and ACL are implemented; completion requires the protocol/auth/ACL/info/introspection units and documented accounting differences to be resolved or scoped explicitly. See [server](docs/server.md), [connections](docs/connections-and-protocol.md) and [ACL](docs/acl.md). |
| Memory limits and eviction | Server/client limits, eviction policies and lazy release are implemented; completion requires `maxmemory`, `memefficiency`, `lazyfree`, ownership tests and bounded-maintenance checks. See [memory management](docs/server.md#memory-and-eviction). |
| Memcached text | A separate text endpoint sharing string values is implemented; completion requires its differential text checks, cross-protocol checks and persistence smoke cases. See [memcached](docs/memcached.md). |

The current implementation resolves the earlier expanded-suite differences in list mutation counters, query-buffer resizing/accounting, pause/expiry interactions and introspection. The [verification record](docs/build-run-test.md#verification) describes the executed gates and remaining exclusions. Changes must retain supported reply and persistence behaviour and preserve the existing baseline pass set.

## Efficiency work

Optional workers run eligible commands and large searches beside the main thread; the [threading guide](docs/threading.md) states their limits and checks. Improvements start from a profile of a recorded workload, are compared with a clean run of the version before them on the same machine, and are reported with their negative results. There is no universal performance target.

## Scope boundary

Eski remains a single-node engine. Lua 5.1 scripts, executable Function libraries and interactive debugging are included through an embedded C runtime. The vector set, search and JSON command groups are implemented natively in the engine; the module loading interface, network replication, Sentinel and Cluster remain excluded. WAIT-related replies do not create replica durability. Local transactions, blocking operations and persistence remain part of the engine.

Distributed placement, routing, failover and managed operation belong to a separate coordination layer. That layer is an idea and has not been started; the change log in Eski's own format is the node-side base it will build on. Keeping this boundary explicit lets the engine's tests and measurements describe one node's actual guarantees.
