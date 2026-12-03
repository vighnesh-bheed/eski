# Persistence

Eski offers local RDB snapshots and append-only files (AOF). The default snapshot rules are 3,600 seconds with one change, 300 seconds with 100 changes, and 60 seconds with 10,000 changes. `appendonly` is off by default. Set `save ""` to disable scheduled snapshots. Choose a writable existing `dir`; the default snapshot name is `dump.rdb`. A matching persistence file can be loaded at startup even when no automatic snapshot schedule is configured.

## Snapshots

`SAVE` writes a synchronous snapshot and can block foreground work. `BGSAVE` uses a background child; `BGSAVE SCHEDULE` can schedule work when another persistence child is active. `LASTSAVE` and `INFO persistence` expose status. Set `save seconds changes` rules for scheduled snapshots. `stop-writes-on-bgsave-error` can reject writes after a configured snapshot failure, so monitor failures rather than treating the last client write reply as a successful backup.

```sh
mkdir -p /tmp/eski-data
./bin/eski --bind 127.0.0.1 --port 6399 --dir /tmp/eski-data --save 60 1000
```

From another terminal, write a value, request `BGSAVE`, wait for `INFO persistence` to show completion and then verify a controlled restart. Background work still has fork, copy-on-write, memory and I/O costs. Keep backups separately from a working directory that an operator can overwrite.

Snapshots and `DUMP` payloads store hashes with field deadlines as RDB types 24 and 25. Loading and `RESTORE` also accept types 22 and 23, the field-expiry encodings written by the 7.4 release candidates, because the released 7.4 server accepts them too; Eski never writes those two types. That acceptance, and the skipping of the slot-info opcode 244 in snapshot files, was confirmed against the reference server with `test/persistence/reference_probe.py`, whose recorded output is `test/persistence/reference_probe.txt`.

## Append-only files

`appendonly yes` enables an AOF in `appenddirname` (default `appendonlydir`) using `appendfilename` (default `appendonly.aof`) and its manifest/base/incremental files. `appendfsync always`, `everysec` or `no` selects synchronization policy; the default is `everysec`. A successful write reply is not necessarily an fsync acknowledgement with the latter policies. Preserve the whole AOF directory rather than selecting a single file from an active multi-file set.

```sh
./bin/eski --bind 127.0.0.1 --port 6399 --dir /tmp/eski-data \
  --appendonly yes --appendfsync everysec
```

`BGREWRITEAOF` compacts the log with a background rewrite; related rewrite thresholds and incremental-fsync options tune scheduling/I/O. Startup validates manifests and payloads and applies the configured truncated-tail policy. Inspect logs and `INFO persistence` when a load/rewrite fails. With `aof-use-rdb-preamble no` the base is written as commands and keeps everything the server holds when the rewrite starts: a hash field that has expired but is not yet removed is written with its deadline, so a hash whose fields have all expired is still a key after a reload, as it is on the running server, and a pending entry of a consumer group whose stream entry was deleted is kept by adding that entry back for the claim and deleting it again, after which `XSETID` puts the stream's counters back. `DEBUG LOADAOF` is refused with `ERR the append-only file has a failed write that is not resolved yet, so DEBUG LOADAOF is refused; check the server log` while a write or sync of the log has failed and not recovered, because a load at that moment would cut back the file the server still has bytes to append to; it works again once `aof_last_write_status` reads `ok`. `WAITAOF` can request local AOF synchronization, but reports zero replica acknowledgements; a local request fails if AOF is disabled. `WAIT` likewise reports no replicas. No network replication exists.

**Lengths in the log.** A bulk length that the rest of the file cannot hold is read as a tail torn inside its record before anything is read for it, so `aof-load-truncated` decides as for any torn tail, and a file that is not the last one is fatal; the read buffer grows only as far as the bytes the file actually holds. A bulk length above `proto-max-bulk-len` in a file that does hold it loads, as in Redis 7.4.12, because a rewrite without the snapshot preamble writes a whole value as one bulk and the limit may have been lowered since the file was written.

[Lua evaluation](scripting.md) records translated command effects, including successful writes before a later script error, rather than EVALSHA or cached source. Script effects form an AOF group and join an enclosing MULTI group; relative expiry keeps its absolute deadline on replay. The source cache is ephemeral and absent from RDB/AOF, so a restart can return NOSCRIPT even when the script's stored data was restored.

Function library definitions are saved in RDB snapshots and AOF base files. Their Lua closure/upvalue state is rebuilt from source on restart; application data that must survive restart belongs in stored values. Plain worker SET commands retain SET records. Worker hash commands retain canonical translated effects, including individual HDEL records for actual field expiry and absolute field deadlines. HINCRBYFLOAT journals the new value together with any retained field deadline. Other eligible worker commands can produce atomic RESTORE postimages with absolute expiry in AOF, which replay through the same public payload format. A key that is removed because it expired is written as `DEL` wherever the removal happens: on a read or a write that names it, in `SCAN`, in a `BY` or `GET` pattern of `SORT` and `SORT_RO`, in `RANDOMKEY`, and in active expiry. Replay runs with the deadlines in the records and never removes a key for its age, so without that record a later `SET ... NX` or `INCR` of the same name would replay against the old value. `HPERSIST` is written with only the fields it made persistent, and not at all when it changed none, so a field that had already expired stays expired after a restart.

## Search definitions and JSON values

Search index definitions and aliases for both `ON HASH` and `ON JSON` persist with the dataset. Eski rebuilds index contents from the loaded keys. Native snapshots and RDB-form AOF bases save definitions and aliases in module auxiliary records. Command-form bases write definitions before aliases and keys. These snapshot records require an Eski version that understands them. [Search](search.md)

JSON keys use the versioned Eski module type `EskiJSON_` in snapshots and in `DUMP` payloads. It preserves member order, signed and unsigned integers, exact double bits and FPHA array formats. Eski can transfer these payloads to another Eski instance with `RESTORE` or `MIGRATE` where access rules permit. Use JSON text to move documents between Eski and Redis. [JSON documents](json.md)

The incremental AOF records JSON writes using their original arguments when they change a document, including a partial change followed by a deterministic command error. JSON is supported in both base rewrite formats. In a command-form base, Eski uses root `JSON.SET` for values that replay exactly from text, and native `RESTORE` for stored representations that require it, including FPHA arrays. Key deadlines travel with either form.

## Payload transfer and shutdown

`DUMP` returns a serialized key payload without its key TTL. `RESTORE key ttl payload` validates that payload and accepts `REPLACE`, `ABSTTL`, `IDLETIME` and `FREQ` under their option checks. Use a binary-safe client. `MIGRATE` transfers keys to another endpoint using payload restore, with `COPY`, `REPLACE`, `AUTH`, `AUTH2` and multi-key `KEYS` forms. Transfer is an explicit client operation; it does not establish continuous replication or cluster failover.

`SHUTDOWN` supports save/no-save and related shutdown controls. A deliberate `NOSAVE` can discard changes not present in durable files. Never use shutdown or restore as an unreviewed probe against an existing instance.

Verify with `bash test/rdb/roundtrip.sh`, `bash test/aof/roundtrip.sh`, `bash test/run_packages.sh`, `bash test/smoke.sh` and `./test/conformance/run.sh --suite redis --units dump`. These include codec, ownership, restart and corruption cases. The [build/test guide](build-run-test.md) explains how smoke obtains corrupt-payload comparison fixtures.

Eski is an independent project, not affiliated with, endorsed or certified by Redis Ltd. Redis is a registered trademark of Redis Ltd.; any rights therein are reserved to Redis Ltd.
