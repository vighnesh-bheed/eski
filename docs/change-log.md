# Local change log

Eski can mirror the canonical effects written to its append-only file (AOF) into a segmented local stream. Set these startup options for an instance with AOF enabled.

```text
appendonly yes
change-log-dir /path/to/private/change-log
change-log-segment-bytes 67108864
change-log-retain-bytes 1073741824
```

Create a dedicated directory owned by the server's effective user with mode `0700`. Files use mode `0600`, and the `eski-change-` namespace belongs to the stream. Only one Eski writer may use the directory at a time. An empty `change-log-dir` disables the mirror. The log is plaintext, so Eski refuses to start with a mirror and any encryption setting (`change-log-dir is incompatible with encrypted persistence`). A [label scheme](labels.md) and [owner mode](owners.md) are carried in the scoped form described [below](#a-log-with-labels-or-owners). Decommission any existing plaintext export before adopting encrypted storage or assigning private scopes to its data.

A record contains a complete successful AOF write batch. The payload preserves AOF byte order and may contain multiple changes, expiration or eviction effects, replay metadata and `MULTI`/`EXEC` groups. Each record includes the selected database at the start of the batch. When it is `-1`, Eski had no previous selection for the AOF file and the payload supplies a `SELECT` before database-specific effects. The payload keeps AOF-only syntax, including metadata where applicable. It is intended for local consumers that understand the Eski AOF format. The stream starts with new effects after startup, so a consumer needs a matching initial state, which an [append-only base](#a-base-and-its-position) gives. The server does not send the stream anywhere. A separate command keeps [a second copy that can be restored](#a-second-copy-that-can-be-restored), and a server that is started as a [read-only standby](#a-read-only-standby) applies the records it is given.

The mirror writes and syncs records after the AOF write syscall succeeds. AOF sync policy and client replies retain their normal semantics. A mirror record can be durable before its corresponding AOF write is durable. An AOF write can also succeed before the mirror stores it. The files form two separate persistence paths. Readers use shared directory locks so a live read cannot observe a batch while the mirror appends, syncs or prunes it. Use a local filesystem supporting file and directory fsync and advisory flock. The writer syncs new segment contents before publishing their names and syncs the directory after publishing or pruning segments.

Ordinary AOF rewrite keeps the stream's epoch, and only a restart ends it. Eski refuses `DEBUG RELOAD`, `DEBUG LOADAOF`, and changes to `dir` and `appendonly` that would break the mirror while it is configured. A failed AOF write or mirror operation stops capture for the session. Readers can drain the available records and see `Offline` at the tail once the writer releases its lock. This also reports a normal server exit. Each startup validates the existing epoch, truncates an incomplete last frame if present, and publishes a fresh random epoch. The records of the epoch that ended stay readable to their end, where the reader answers `Ended`, until the next start removes them or retention needs their space. Two kinds of segment are not kept: those of a log in another mode, when labels or owners were switched on in the configuration in between, and those that can hold data an `OWNERS FORGET` removed. Complete corrupt records, invalid segment headers and holes between retained segments fail recovery. A consumer goes on after a restart with a base of the new epoch.

## A base and its position

With a mirror, every base the AOF rewrite writes names the first position of the log that it does not hold. Such a base and the records from that position on are a complete copy of the data: nothing is missing and nothing is applied twice, whatever was written while the rewrite ran. The base carries the epoch, the position and the modes and names of the scheme in the auxiliary field `eski-change-anchor`, and a server that loads the file ignores the field. Bases in command form (`aof-use-rdb-preamble no`), files written by `SAVE` and `BGSAVE` on any server but a [standby](#a-read-only-standby), and bases written without a mirror or after it stopped have no such field.

The base that a start loads belongs to an earlier epoch or to none, so each start with a mirror runs one rewrite in the background, as `BGREWRITEAOF` would, once the server serves clients. There is none when bases are in command form.

`CHANGELOG POSITION` writes the pending changes to the AOF and to the log and answers with the `epoch` and with `next`, the position of the next record: every write that was answered or sent on the same connection before the command lies before it. With labels or owners it needs a top label, and in owner mode a login with `owner-operator`. It is refused inside transactions and scripts, answers `ERR CHANGELOG POSITION needs change-log-dir` without a mirror, unless the server is a standby, and `ERR the change log is stopped; restart the server to begin a new epoch` once the mirror has stopped. `INFO persistence` shows the same callers four fields on a server with a mirror:

| Field | Value |
| --- | --- |
| `change_log_status` | `ok`, or `stopped` after a failure |
| `change_log_epoch` | the epoch in hexadecimal |
| `change_log_next_position` | the position of the next record; pending changes are not counted |
| `change_log_anchor_position` | the position named by the current base, 0 while that base names none in this epoch |

## A log with labels or owners

A server with a label scheme or owner mode writes every scope of its data into one log. Each record names the label it was written at, and in owner mode the user or the shared data it belongs to, in the form the [labelled AOF](persistence.md#the-append-only-file) uses, and every segment starts with the names of the scheme that hold for its records. The access the log gives is therefore access to all labels and all users: it is an operator's file like the AOF directory, it must never be shared with tenants or applications, and the reader has to run as the server's user, because it accepts only a directory with mode `0700` that this user owns.

The mode of a log is fixed when the server starts. With a mirror configured, `CONFIG SET` refuses to turn a label scheme or owner mode on, with `a label scheme or owner mode cannot be turned on while change-log-dir is configured; set it in the configuration and restart`, and changes nothing. Renaming or extending a running scheme works. The record of the change is the last one of its segment, and the next segment starts with the new names, so the names for a record are always those at the head of its segment. A mirror that fails stops alone, and no client gets an error because of it. How long its writes take is timing, which the guarantees of labels leave out, as they do for the AOF.

**Forgetting a user.** The record of an `OWNERS FORGET` is the last one of its segment, and the next segment counts the forget at its head. The segments before it can hold the user's id and data, together with records of others, so Eski deletes them, oldest first, once a finished rewrite of the AOF covers the forget. It starts that rewrite itself `owners-forget-aof-delay` seconds after the forget ([Owners](owners.md#persistence-and-forgetting)) and deletes at most eight segments at a time between client requests; a clean shutdown deletes the rest before it exits. A forget has left the log when `owners_forget_in_change_log`, a field of `INFO persistence` at operator top on a server with a mirror, is at least its number. A consumer that has not read that far by then gets `Stale` and needs a new baseline. Every forget starts a segment, so many forgets leave many small segments until the next rewrite. While the mirror is stopped, and after `SHUTDOWN NOSAVE`, the directory keeps what it holds. The field then stays at its last value, and a warning with the directory and the number is logged when the mirror stops, at every later forget and at shutdown. The next start with the same `change-log-dir` removes every segment from before the last forget. A directory that is no longer configured, and every copy or export, is the operator's to delete.

**Replaying a log.** The records are the AOF's own, and the AOF loader replays them with all of its checks. Take the epoch from `first` and the settings from `scope` at the position you start from. Give a second server those settings, `appendonly yes` and an empty `dir`, start it once and stop it, replace its newest incremental file with the output of `export`, and start it again. Later records follow in the same way: stop it, append the output of `continue` to that file and start it. Set the partition limits, `owner-quota-default`, `maxmemory`, the ACL rules and the audit file yourself, as they are not in the log; a server with a lower `label-partitions-max` or `owner-partitions-max` refuses a log that needs more partitions. The result has the same keys, values, labels, owners, deadlines, copy ages, quota limits and forget sequence. Memory figures and the random streams of each label follow the rules for a restart rather than the first server's history. A server of another mode or with other names refuses the stream as a whole.

To start from a base instead, take the epoch, the position and the settings from `anchor`, put the base, the output of `export` from that position and a manifest that names both into an empty log directory (`appendonlydir` in the server's `dir`), and start the server:

```text
file appendonly.aof.1.base.rdb seq 1 type b
file appendonly.aof.1.incr.aof seq 1 type i
```

## Read a cursor

Build the local reader from the checkout.

```sh
odin build tools/change_log -out:/tmp/eski-change-log
/tmp/eski-change-log /path/to/private/change-log first
/tmp/eski-change-log /path/to/private/change-log read EPOCH POSITION
/tmp/eski-change-log /path/to/private/change-log scope EPOCH POSITION
/tmp/eski-change-log /path/to/private/change-log export EPOCH POSITION [COUNT]
/tmp/eski-change-log /path/to/private/change-log continue EPOCH POSITION [COUNT]
/tmp/eski-change-log /path/to/appendonlydir/appendonly.aof.2.base.rdb anchor
```

`first` prints the epoch in hexadecimal and the first retained position in decimal. Positions start at 1 and address the next record to consume. A successful `read` writes one binary AOF batch to stdout and `db=NUMBER next=POSITION` to stderr. Persist the next position with the same epoch after consuming the batch. The reader checks integrity as it scans from the selected segment's start.

`scope` prints the modes and names that hold for the record at the position, or for the next record when the position is the end of the log: one line `version=1 labelled=0 owners=0 forget=0` for a plain log, and for a scoped one its flags, its count of forgotten owners and the settings a server needs to read the record, one per line in the form of the configuration file (`label-levels`, `label-compartments`, `label-trust-levels` and `owners`).

`export` writes every record from the position on, or the first COUNT of them, as one stream that a fresh append-only file can hold: for a scoped log the marker record that opens such a file, then a `SELECT` of the database the first record starts in, unless that record brings its own, then the records' bytes. `continue` writes the same without the marker, to extend a stream exported earlier. Both end at the tail of the log and print `next=POSITION` to stderr, followed by `End`, `Offline`, `Incomplete` or `Ended` when the tail rather than COUNT ended them, and exit with 0. A server replays the stream when it has the configuration `scope` prints and the state the stream starts from, which is an empty server only at position 1 of a log that began on an empty server.

`anchor` takes a base or a copy of one in place of the directory and prints the line and the settings that `scope` prints, with ` epoch=EPOCH position=POSITION` at the end of the line. A file without the field answers `No_Anchor`, a file that is no snapshot or whose field is damaged `Corrupt`; both exit with 1.

`End` (exit 3) means the writer was active and no record exists at the supplied next position yet. `Offline` (4) means the writer is gone. `Ended` (7) means that a restart ended the epoch and the cursor stands at its end, so every record of it has been read; the stream goes on in the current epoch. `Wrong_Epoch`, `Stale`, and `Ahead` (5) mean that the directory no longer holds the epoch, retention removed the requested history, or the cursor is beyond the stored tail. A separate `Incomplete` or `Corrupt` result (1) reports damaged or incomplete input. `Unsupported` (6) means that a later Eski wrote the files in a form this reader does not know, and `Claimed` (8) that another `ship` writes the copy. `replay` ends with 9 when its standby needs a new base. Poll again on `End`. When continuity is lost, obtain a new baseline before using a different cursor.

Segments roll at the configured size before appending a record that would cross the target. A single record can exceed the segment target and is capped at 1 GiB. Retention removes whole oldest segments, those of an ended epoch first, and always keeps the newest segment. A large record can therefore temporarily exceed the retention target.

## A second copy that can be restored

The `ship` command of the local reader copies the log, and the bases that go with it, to a second directory while the primary runs. `restore` builds the data directory of a new server from that copy, at any position it holds. Both run as the server's user. The server does not know about them.

```sh
/tmp/eski-change-log /path/to/private/change-log ship /path/to/private/copy --aof-dir /path/to/appendonlydir
/tmp/eski-change-log /path/to/private/copy status
/tmp/eski-change-log /path/to/private/copy verify
/tmp/eski-change-log /path/to/private/copy restore /path/to/new
/tmp/eski-change-log /path/to/private/copy restore /path/to/new --epoch EPOCH --position POSITION
```

**Shipping.** Create the directory for the copy as you did for the log: owned by the user who runs the tool, mode `0700`, on a file system with working file and directory fsync and flock. Start the primary first, because `ship` ends with `Missing` when there is no log yet, and leave `aof-use-rdb-preamble` at `yes`, because only a base in snapshot form names its position. `--aof-name` gives the name of the AOF files when `appendfilename` is not `appendonly.aof`. The tool then runs until `SIGINT` or `SIGTERM`, looks for new records every `--poll-ms` milliseconds (100) and exits with 0. It copies a record once the primary has stored it, syncs the copy, reads the new bytes back, and only then lists them in the manifest, which it replaces as a whole. What the manifest lists is therefore complete and in order. After a stop or a crash the next start goes on behind the last listed record. Each start first compares every file of the copy with its SHA-256, which takes as long as reading the copy; a signal during that time ends the tool at once and does no harm. The server cannot append while the tool reads one record, or looks for its place in a segment after a start, but it never waits for the copy. Do not suspend the tool, with Ctrl-Z for example: when that happens while it holds the lock of the log, the server answers nobody until the tool goes on or ends. What the primary has written and the tool has not listed yet is lost with the primary's disk.

An epoch starts with a base in the copy. Later bases follow when more than `--snapshot-after-bytes` (1 GiB) of log came after the newest one, so that a restore has less to replay. A base that covers an `OWNERS FORGET` is copied at once. When the copy is larger than `--retain-bytes` (8 GiB), the oldest base goes, with the records that only it could start from. The newest base and everything after it always stay, so the copy can be larger than the limit. When the primary restarts, the tool copies the ended epoch to its end and goes on with the base of the new one.

When the log no longer holds the next record, because the tool was away for longer than `change-log-retain-bytes` covers, or when that record is damaged, the tool says so, waits for a base from behind the hole and goes on there. `BGREWRITEAOF` makes the primary write one. The positions in the hole cannot be restored. The same happens when 4,998 log files follow the newest base, because a copy lists at most 5,000 files.

One `ship` at a time writes a copy; a second one ends with `Claimed` (exit 8). Give each primary a copy of its own. A log file in the copy grows in place, so an object store cannot take the directory's part. The names that begin with `eski-ship` belong to the tool, and it deletes base and log files that its manifest does not list. The copy holds the data of all labels and all users, and it is plaintext unless it is [sealed](#a-sealed-copy), so what is said about the log above holds for it too, and for every restored directory.

**Checking and repairing.** `status` prints what the copy holds: one line for each stretch of positions without a hole, with the lowest and the highest position that `restore` takes, then the totals and the number of forgets that the copy covers.

```text
epoch=0102030405060708090a0b0c0d0e0f10 state=open from=1 to=41
files=2 bytes=57213 forget=0
```

`verify` reads every listed file. It compares the size and the SHA-256, reads each record of a log file with its checksums and its position, and compares the position that a base names. It prints the name and the reason for each file that fails, such as `Missing` or `Corrupt`, then `files=N damaged=N`, and exits with 1 when there is one. Neither command takes a lock, so both can run beside `ship`.

To repair a copy, restart `ship`. It writes a damaged or missing log file again, in a plain copy byte for byte, while the source still holds the records, and says `wrote NAME again`. Otherwise, and for every damaged base, it says `dropped NAME, which is damaged or missing`. The log files that no base reaches any more go with it, and the tool goes on where the rest ends. It copies the current base of the primary again when one is due. When it waits for a base instead, run `BGREWRITEAOF`.

**Forgetting a user in the copy.** The step that lists the base covering an `OWNERS FORGET` also removes every file from before that forget, those of ended epochs included. Positions from before it can then no longer be restored. A tool that was killed in between finishes the removal when it starts again. Keep `ship` running after a forget until `status` shows a `forget` of at least the number that `OWNERS FORGET` answered; until then the copy can hold the user's id and data. The directories that `restore` made, copies and snapshots of the copy, and a copy that no `ship` writes any more are the operator's to delete.

**Restoring.** `restore` creates the directory it is given, which must not exist, with an `appendonlydir` that holds the newest base at or before the position, the records from there up to the position, and a manifest. It compares every file it reads with its SHA-256 first. A position means what `CHANGELOG POSITION` answered: the result holds every record below it. Without one, `restore` takes the end of the newest epoch. It prints the line and the settings that `anchor` prints, with the epoch and the position of the result. Start a server with these settings, `appendonly yes`, the new directory as `dir` and the default file names, and set yourself what the log does not hold, as for [replaying a log](#a-log-with-labels-or-owners). When the scheme was renamed or extended between the base and the position, the server applies that while it loads, so give its configuration the new names before the next start. With `--snapshot-only` the result is one file with the base alone, and the printed position is that of the base.

`Wrong_Epoch`, `Stale` and `Ahead` (exit 5) mean that the copy does not hold the epoch, that the position lies before the first base or in a hole, or that it lies beyond the end. A missing or damaged file is named (exit 1), and positions that do not need it can still be restored. `restore` takes no lock, so it can run beside `ship`. When `ship` removes a file that `restore` still needs, `restore` fails and leaves nothing behind; run it again.

## A sealed copy

`--seal-key-file FILE` makes `ship` encrypt and authenticate everything it writes, so that the disk under the copy does not have to be trusted with the data. Every command that reads such a copy needs the same option.

```sh
openssl rand -hex 32 > /path/to/copy.key && chmod 400 /path/to/copy.key
/tmp/eski-change-log /path/to/private/change-log ship /path/to/private/copy --aof-dir /path/to/appendonlydir --seal-key-file /path/to/copy.key
/tmp/eski-change-log /path/to/private/copy status --seal-key-file /path/to/copy.key
/tmp/eski-change-log /path/to/private/copy restore /path/to/new --seal-key-file /path/to/copy.key
```

The key file follows the rules of the server's [key file](persistence.md#encryption-of-the-data-files), and the tool keeps the key in memory that is left out of core dumps. Keep the key away from the copy, and keep a second one of it: without it nothing in the copy can be read.

The first start of `ship` in an empty directory decides. A copy is sealed with one key or plain for as long as it lives, and every command refuses the other case with a line that says `is sealed; name its key file with --seal-key-file`, `is sealed with another key` or `is not sealed, so it takes no --seal-key-file` (exit 1). To change the key or to seal a plain copy, start `ship` with a new directory, run `BGREWRITEAOF` when it waits for a base, and delete the old copy once the new one reaches back far enough.

What is written from a sealed copy is not sealed by it. `restore` writes plain files, and `replay` sends the records over its connection as before. A server with an `encryption-key-file` therefore needs `encryption-adopt-plain yes` for its first start from a restored directory. It can also load the base itself: a shipped base has the form of an encrypted snapshot, so a server whose `encryption-key-file` is the key of the copy takes `eski-ship-snapshot-EPOCH-POSITION.rdb` as its `dump.rdb`, a standby included. The primary cannot encrypt its own log, because `change-log-dir` and `encryption-key-file` exclude each other, so its disk holds the data in plaintext all the same.

Sealing hides the data, the names of keys, users and labels, and the number of forgets. It does not hide the names of the files, which carry epochs and positions, nor their number, sizes and times, from which the size and the pace of the writes can be read. A changed, shortened, exchanged or missing file is found by the manifest, and a changed manifest by its own check. An older state of the whole directory that someone puts back is not, so compare the end that `status` shows with the primary's position.

The sizes that `status` prints and those that `--snapshot-after-bytes` and `--retain-bytes` count are those of the sealed files, which need 58 bytes each and 20 more for every 64 KiB and every step that lists new records. When `ship` repairs a sealed log file it writes other bytes than before, because each file gets a key of its own, and lists their new SHA-256.

## A read-only standby

A second server can hold the primary's data in memory and follow its log. It answers reads, and each record it applies shows that the log can be used. It is an ordinary Eski started with `change-log-standby yes`, a setting that only a start can change. It is no Redis replica: it opens no connection of its own, `INFO replication` goes on saying `role:master`, and clients cannot discover it.

**Starting one.** Take a base from the copy under the name that `dbfilename` has in the standby's `dir`, give the standby the settings that the command prints, and start it.

```sh
/tmp/eski-change-log /path/to/private/copy restore /path/to/standby/dump.rdb --snapshot-only
./bin/eski --dir /path/to/standby --appendonly no --change-log-standby yes
/tmp/eski-change-log /path/to/private/copy replay 127.0.0.1 6379 --user replay --password-file /path/to/password
```

The start is refused when the snapshot is missing, when it names no position, a damaged one or one of a log in another mode (`change-log-standby needs a snapshot anchored to a change-log position; write one with eski-change-log restore --snapshot-only`), and together with `appendonly yes`, a `change-log-dir` or a `memcached-port`. What the log does not hold has to be configured as on the primary: users and passwords, ACL rules, the partition limits and `owner-quota-default`. A standby never evicts, so give it at least the primary's `maxmemory`, or none. A record is as large as the write batch it holds, up to 1 GiB. With the default `proto-max-bulk-len` of 512 MB a larger one is refused and closes the connection, so set that to `1gb` on a standby and `client-query-buffer-limit` to `1100mb`.

**Following the copy.** `replay` sends the standby the records of the copy, in order, as soon as `ship` has listed them. A standby is therefore never ahead of the copy. The tool looks for new records every `--poll-ms` milliseconds (100) and compares the listed bytes of a log file with their SHA-256 before it sends a record from them. It asks the standby for its position first and keeps no state of its own, so any signal may end it, and the next start goes on where the standby is. When the connection is lost, or the standby is loading, busy or out of connections, it tries again after 100 ms, then after longer waits of up to five seconds. HOST is an address or a name.

It exits with 9 when the copy cannot go on from the standby's position: `Ended` after the last record of an epoch that is over, `Stale` when the copy dropped the record for its size or for a forget, or never had it, and `Wrong_Epoch` when it does not hold the epoch. The standby then needs a new base, as described under taking over below. It exits with 1 when a file of the copy is damaged or missing, which it names, when the standby refuses the login or a record, and when the connection breaks three times at the same record.

The connection is not encrypted and carries the data of all labels and all users. Run the tool on the standby's host, or lead the connection through a tunnel. Give it a login that can do nothing else, in the standby's configuration or ACL file, so that it is there as soon as the server answers:

```text
user replay on >PASSWORD resetkeys +changelog|position +changelog|apply
```

Add `clearance:*` with a label scheme and `owner-operator` in owner mode. The tool then never has to know the names of the scheme. The password file holds the password and at most one newline after it, and follows the rules of the [key file](persistence.md#encryption-of-the-data-files): a regular file that belongs to the user who runs the tool or to root and that nobody else can read. Without `--user` the login is `default`, and without `--password-file` the tool does not log in.

**Applying records.** `CHANGELOG APPLY epoch position db checksum payload` applies one record. The epoch, the position, the database and the payload are those that `read` gives, and the checksum is the CRC32C of the payload as a decimal number. The reply is the position of the next record. Nothing is applied when the epoch is not the one of the snapshot (`ERR this standby follows another change-log epoch`), when the position is not the next one (`ERR this standby expects position N`) or when the checksum differs (`ERR the record does not match its checksum`). A sender that lost its connection therefore asks `CHANGELOG POSITION` where to go on, as `replay` does, and two senders cannot apply a record twice or leave one out. `INFO persistence` shows the same two values as `change_log_standby_epoch` and `change_log_standby_next_position`. With labels or owners all of this needs a top label, and in owner mode a login with `owner-operator`. The ACL categories of `APPLY` are `@admin`, `@dangerous` and `@slow`, not `@write`. It is refused inside transactions and scripts, `CLIENT PAUSE` holds it like a write, and `MONITOR` and the slow log leave it out.

A record that cannot be applied stops the standby with exit code 1, because half of its batch may be in place. The server log names the position and the reason, which is usually a limit below the primary's, such as `label-partitions-max`. A record with a command that no log holds, such as `ACL SETUSER`, `SHUTDOWN` or a script, stops it too, so the login above can change the data but cannot run administrative commands. After the next start the standby is where its snapshot was and takes the records from there again.

**Snapshots of a standby.** `SAVE`, `BGSAVE`, the save points and a clean shutdown write the position the standby expects into the snapshot, so a restart goes on from there. Without any of them it starts from the same snapshot as before, and the older that is, the more records have to be sent again. `encryption-key-file` works as on any server, so a plain base needs `encryption-adopt-plain yes` for the first start. When a record renames or extends the label scheme, the standby follows at once and saves a snapshot in the background. Run `CONFIG REWRITE` or change its configuration before the next start, because that snapshot needs the new names.

**What clients see.** Every write is refused with `READONLY You can't write against a read only standby.`, for every login. The refusal looks at the command and its arguments alone, so it tells nothing about data the caller cannot see. It covers commands that can write even when they are used to read; use `SORT_RO`, `BITFIELD_RO`, `GEORADIUS_RO` and `XREAD` in place of `SORT`, `BITFIELD`, `GEORADIUS` and `XREADGROUP`. It also covers `GETEX`, the blocking pops, every form of `XGROUP`, changes to function libraries, `LABEL DECLASSIFY`, `OWNERS FORGET`, setting a quota, and `DEBUG POPULATE`, `RELOAD` and `LOADAOF`. A script that declares flags without `no-writes` is refused before it runs, and any other at its first write. A transaction with a refused command ends in `EXECABORT`. `CONFIG SET` refuses the label scheme, `owners` and `appendonly yes`, with `a standby takes its data and label scheme from the change log it applies`. What belongs to the server rather than to the data stays allowed and does not follow the primary: `ACL`, all other settings, `FT.CONFIG SET`, the script cache and `PUBLISH`, whose messages are not in the log.

A record is applied as a whole, so a reader sees the primary's data as it was after one of its write batches. `WATCH`, client tracking, keyspace notifications and `XREAD BLOCK` follow the records. A key that expired or was evicted on the primary arrives as a deletion, so its event is `del`, and a standby publishes no `expired` or `evicted`. A primary with keyspace workers records some writes, `XADD` among them, as the new value of the key, and their event on the standby is `restore`. Once the deadline of a key or of a hash field has passed on the standby's own clock it reads as missing, but it stays in memory and in `DBSIZE` until the primary's deletion arrives; keep the clocks of the two hosts in step. With [keyspace workers](threading.md) a standby answers no faster, because every command waits for those before it. Compute workers serve it as they serve any server: a record that changes an index while a search reads it stops that search, whose reply then shows the applied data.

With labels or owners each login reads on the standby what it would read on the primary at that position, provided the ACL rules are the same. An applied `OWNERS FORGET` removes the user's data and closes the user's connections as it did on the primary, but writes no audit record. The standby replaces its own snapshot `owners-forget-snapshot-delay` seconds later, and `owners_forget_in_snapshot` shows when that is done. Copies of a standby's directory are the operator's to delete, and so are append-only files in it, from `BGREWRITEAOF` or an earlier use; the server log asks for that at each forget while there are any.

**Taking over.** A standby stays read-only as long as it runs, and no command changes that. To replace a lost primary, restore the end of the copy into a new directory and start an ordinary server from it, as described under [restoring](#a-second-copy-that-can-be-restored). If the copy is lost too, run `SAVE` on the standby, stop it and start it without the setting. Leave `appendonly no` for that start, because a start with `appendonly yes` reads only the append-only file, and turn the file on afterwards with `CONFIG SET appendonly yes`.

A standby follows one epoch. When the primary restarts, its records belong to a new epoch. `replay` applies the old one to its end and exits with 9, and the standby stays there and goes on answering reads. To follow again, stop it, move its snapshot away, take a new base from the copy with `restore --snapshot-only`, start it and start `replay`.

## What is left after a failure

A write passes through four states, the last one only where a standby follows.

| State | What holds it | How to check |
| --- | --- | --- |
| answered | the client's reply | the reply |
| stored by the primary | the AOF, synced as `appendfsync` says, and the log, synced with every record | `CHANGELOG POSITION` answers a later position |
| shipped | the copy, synced and read back | `status` shows a later position |
| applied | the memory of the standby and, after a save, its snapshot | `CHANGELOG POSITION` on the standby answers a later position |

No reply waits for the copy or for a standby. The copy is behind by what the primary has written since the tool last looked, and a primary that is lost with its disk takes those writes with it.

| Failure | What is left | What to do |
| --- | --- | --- |
| the primary's process dies | every answered write, in the AOF, in the log and, once `ship` has caught up, in the copy; with `appendfsync everysec` and a busy disk the last two seconds can be missing | start it again; the copy ends the old epoch and goes on with the new one |
| the primary's host loses power | with `everysec` or `no` the log and the copy can hold writes that the AOF lost | go on with the restarted primary, or restore the end of the old epoch from the copy; the two differ from then on |
| the primary's disk is lost | everything the copy lists | restore its end |
| `ship` dies | the copy as its manifest lists it | start it again |
| a file of the copy is damaged or missing | every position that does not need the file; a standby stops before it | `verify` and `replay` name it; restart `ship`, then `replay` |
| the log dropped records before they were shipped | the positions before the hole, and those from the next base on | `BGREWRITEAOF`; raise `change-log-retain-bytes` when the tool has to be away that long |
| the mirror stops, and `change_log_status` says so | what the log held until then; the primary goes on answering | restart the primary |
| the copy's disk is lost | the primary with all its data | `ship` to a new directory, and `BGREWRITEAOF` when it waits for a base |
| the standby dies, or stops at a record it cannot apply | the primary and the copy; the standby's last snapshot | remove the reason that the log names and start it again; `replay` goes on from its position, and is started again when it has ended |
| `replay` dies | the standby at the position it reached | start it again |
| the primary restarts | the standby at the end of the old epoch | start the standby from a base of the new epoch, then `replay` |

Nothing here happens by itself. Before clients use a restored server, make sure that the old primary cannot come back beside it, because Eski does not keep two servers from taking writes for the same data. The restored server starts a history of its own, so give it its own `change-log-dir` and a new directory for its copy.

## File format

The epoch marker contains the eight-byte ASCII magic `ESKICE01`, a 16-byte epoch, and a four-byte CRC32C. A segment starts with `ESKICS01`, the 16-byte epoch, the first eight-byte position, and a four-byte CRC32C. The segment filename also carries the epoch and first position. A frame begins with the bytes `CLF1`, a four-byte payload length, an eight-byte position, a signed four-byte selected database, a four-byte payload CRC32C and a four-byte header CRC32C. Each checksum covers the preceding header bytes or the specified payload. Numeric fields are little-endian. Position 2^64 - 1 never holds a record.

A log whose data carries labels or owners uses version 2 of the epoch marker and of the segment header. Frames keep their form. The version 2 epoch marker is `ESKICE02`, the epoch, one byte of mode flags (1 for labels, 2 for owners, 3 for both), three zero bytes and a CRC32C, 32 bytes in all. A version 2 segment starts with `ESKICS02`, the epoch, the first position, the four-byte length of its scope record and a CRC32C of those 36 bytes, followed by the scope record and its own CRC32C. The flags hold for a whole epoch. A changed scope record ends a segment, so every record of a segment was written under the scope at its head.

| Bytes of a scope record | Field |
| --- | --- |
| 0 | record version, 1 |
| 1 | mode flags, equal to those of the epoch |
| 2 to 3 | zero |
| 4 to 11 | how many `OWNERS FORGET` the records before this segment can include; 0 without owners and never lower than in an earlier segment |
| 12 to 17 | three two-byte counts: levels in ascending order, compartments, trust levels |
| 18 to 19 | zero |
| from 20 | the names in that order, each one length byte and 1 to 64 bytes in the canonical spelling |

A record holds at least one level and at most 256 names of each kind. The payload of a version 2 frame is the batch as the AOF holds it, except that the marker record that opens a scoped AOF is left out, because the scope record says the same. Versions never mix within a log: a reader reports `Corrupt` for a segment of the other version and for a scope record of another mode, and `Unsupported` for a version it does not know. An Eski from before version 2 reports `Corrupt` for a version 2 log and leaves the files as they are, so a downgrade needs an empty directory.

The auxiliary field of a base is a string that holds one record.

| Bytes of an anchor | Field |
| --- | --- |
| 0 | record version, 1 |
| 1 | version of the log, 1 for a plain and 2 for a scoped one |
| 2 | mode flags, 0 for a plain log |
| 3 | zero |
| 4 to 19 | epoch |
| 20 to 27 | the first position the base does not hold |
| 28 to 31 | length of the scope record, 0 for a plain log |
| from 32 | the scope record that holds for the data of the base, then a CRC32C of everything before it |

A copy made by `ship` holds the manifest `eski-ship-manifest`, the files it lists and a lock file. `eski-ship-snapshot-EPOCH-POSITION.rdb` is a base as the AOF rewrite wrote it. `eski-ship-log-EPOCH-POSITION.log` is a log segment in the form above, with the frames of the source byte for byte. A new one starts where a segment of the source starts, behind each base that was listed, and at each start of the tool. The manifest is ASCII text with one space between words and numbers without leading zeros.

```text
eski-ship 1
epoch 0102030405060708090a0b0c0d0e0f10 version 2 flags 3 state open
snapshot 1 size 48213 sha256 6e34...90c1 forget 0
log 1 40 size 9000 sha256 b7d1...02fe forget 0
end 41c7...77aa
```

| Line | Content |
| --- | --- |
| `eski-ship 1` | the version of the form |
| `epoch` | an epoch, with the version and the mode flags of its log. `open` is the epoch the tool follows, and only the last one can be open; `ended` was copied to its end, and `lost` was gone from the log before that |
| `snapshot` | a base: the first position it does not hold, its bytes, their SHA-256 and the number of forgets it covers |
| `log` | the first and the last record of a log file, its bytes, their SHA-256 and the number of forgets at the head of its segment |
| `end` | the SHA-256 of all lines before it |

The files of an epoch stand in the order of their first positions, a base before the log file that starts at the same one, and log files never overlap. Every stretch of positions without a hole begins with a base or with the log file that holds the position of its first base. The number of forgets never falls from line to line, and all bases have the same one. A file may be longer than its line says after a crash; the rest does not count, and the next start of `ship` cuts it off. There are at most 5,000 files and 1,024 epochs. A manifest that breaks a rule is `Corrupt`, and one of a later version `Unsupported`.

The files of a sealed copy keep their names. Each one is the plain file in the [encrypted form](persistence.md#encryption-of-the-data-files) of the data files, with the kind byte 1 for a base, 5 for a log file and 6 for the manifest, and the texts `eski snapshot v1`, `eski ship log v1` and `eski ship manifest v1` for the key of the file. A base is cut into segments of 64 KiB and ends with a closing segment. The manifest is one closing segment. A log file has no closing segment, because it grows: each step that lists new records adds segments of at most 64 KiB, and where they are cut says nothing about the records. Its end is authenticated by the manifest, whose sizes and SHA-256 are those of the sealed files.

`python3 -I test/compatibility/change_log.py --server bin/eski` (package items `change-log-coordinator` and `change-log-workers`) writes and parses these files with its own encoder in `test/compatibility/change_log_files.py`, checks the reader against them, compares the log of a running server with its AOF byte for byte across a rewrite, replays an exported stream in a second server and takes a cursor through every reason it can stop. With labels, with owners and with both it builds the dataset of the [labelled log tests](persistence.md#the-append-only-file) and requires every reader's view, the digests, the quotas and the forget sequence of the replayed server to equal those of the first, also across a rewrite, a renamed and extended scheme, quota evictions and a restart, and it kills the server with `SIGKILL` at each write to a segment and checks that the log holds every acknowledged write and at most one torn record. For bases it writes without pause from a second connection while rewrites run, restores each base with the records from its position in a new server and requires the state of the first; it does the same with the bases and the ended epoch that remain after a `SIGKILL` at four points of a rewrite, and with the bases of a rename and of a shutdown. In owner mode it forgets users and searches the directories for their data after the rewrite, after a clean shutdown and after the restart that follows `SHUTDOWN NOSAVE`, a stopped mirror or a `SIGKILL` in the middle of ending or deleting a segment. The kills need `strace`, like the `kill-matrix` item. The [simulation](simulation.md) cuts the power of a virtual disk at a chosen write of a scoped workload and compares what every scope reads after the replay. `test/fuzz/fuzz.py --target changelog` feeds damaged files to the reader and to recovery, and damaged fields to the code that reads the position from a base.

`python3 -I test/compatibility/change_log_ship.py --server bin/eski` (package item `change-log-ship`) ships the log of a running server through two rewrites, and with labels through a rename, restores the end and three positions in between in new servers and requires the state the primary had at each of them. It restores the end a second time from the first base alone, follows a primary over a restart, and starts a second `ship` beside the first. A parser of its own checks every rule of the manifest, every SHA-256, that the copied frames equal those of the source and what `status` and `verify` print, and `restore` and `verify` are run against a copy that the test wrote itself, whole and with each file damaged or missing. `test/fuzz/fuzz.py --target ship` parses damaged manifests, and checks that adding a base, a forget and retention keep what they leave valid.

With `--sealed` this driver and the two that follow run every test on a copy with a key (package items `change-log-ship-sealed`, `change-log-faults-sealed` and `change-log-replay-sealed`). They open its files with the implementation of the form in `test/compatibility/sealed_files.py`, which shares no code with Eski, and hand the tool copies that this implementation sealed. In both modes they check that the wrong key, no key and a key for a plain copy are refused, that a changed manifest is found, and that a standby starts from the sealed base itself.

`python3 -I test/compatibility/change_log_faults.py --server bin/eski` (package item `change-log-faults`, which needs `strace`) kills `ship` at eight points: at the creation, a write and the sync of a log file, at the write of a manifest and at two of its renames, at the write of a base and at the removal of a file. Each time the copy must be whole before the restart, and a server restored from it afterwards must equal the primary. The driver damages and removes files of a copy and checks that `verify` names them and that a restart repairs or drops them, and it lets the log drop records that nobody shipped. It kills the primary under load and at four points of a rewrite, and compares the end of the old epoch in the copy with the answered writes and with the log. In owner mode it forgets a user while the tool runs, while it is away and with the tool killed in the middle of the removal, and searches the copy and the restored server for the user's data.

`python3 -I test/compatibility/change_log_standby.py --server bin/eski` (package items `change-log-standby` and, with keyspace workers, `change-log-standby-workers`) reads the log of a running server with the parser of its own and sends the records to a standby. In each mode it compares the two servers after a workload, after a rewrite of the primary and after the standby was killed and started from its own snapshot, and with labels it does so across a rename. It sends every command that `COMMAND` marks as a write to a standby and requires the one refusal and an unchanged digest, reads expired data before and after the primary's deletion arrives, and checks which events, invalidations, watches and waiting readers a record reaches. It also lets several clients search a standby with compute workers while records arrive, where each reply must be the primary's from before or after the record. Two standbys that follow primaries with different hidden data must look the same to every reader. It sends records with a wrong epoch, position, database or checksum and records that fail in the middle of a batch, starts standbys with every configuration that is refused, and forgets a user and searches the standby's directory for the data.

`python3 -I test/compatibility/change_log_replay.py --server bin/eski` (package item `change-log-replay`, which needs `strace`) runs a primary, `ship`, a standby started from the copy and `replay` together. In each mode the standby must reach the state of the primary across a rewrite, a rename and a stop of the tool. The driver kills the standby in the middle of the stream and the tool before it sends and before it reads the answers, restarts the primary, lets the copy drop records that the standby still needs and starts again from a new base each time, and forgets a user and searches the copy and the standby's directory. It feeds one standby with two tools, damages a file of the copy, sends a record above the standby's limits, and tries logins and password files that must be refused. A scripted server in place of the standby compares every byte that the tool sends, over IPv4 and IPv6, and gives it answers in pieces, late, wrong or not at all.
