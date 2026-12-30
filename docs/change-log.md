# Local change log

Eski can mirror the canonical effects written to its append-only file (AOF) into a segmented local stream. Set these startup options for an instance with AOF enabled.

```text
appendonly yes
change-log-dir /path/to/private/change-log
change-log-segment-bytes 67108864
change-log-retain-bytes 1073741824
```

Create a dedicated directory owned by the server's effective user with mode `0700`. Files use mode `0600`, and the `eski-change-` namespace belongs to the stream. Only one Eski writer may use the directory at a time. An empty `change-log-dir` disables the mirror. The log is plaintext, so Eski refuses to start with a mirror and any encryption setting (`change-log-dir is incompatible with encrypted persistence`). A [label scheme](labels.md) and [owner mode](owners.md) are carried in the scoped form described [below](#a-log-with-labels-or-owners). Decommission any existing plaintext export before adopting encrypted storage or assigning private scopes to its data.

A record contains a complete successful AOF write batch. The payload preserves AOF byte order and may contain multiple changes, expiration or eviction effects, replay metadata and `MULTI`/`EXEC` groups. Each record includes the selected database at the start of the batch. When it is `-1`, Eski had no previous selection for the AOF file and the payload supplies a `SELECT` before database-specific effects. The payload keeps AOF-only syntax, including metadata where applicable. It is intended for local consumers that understand the Eski AOF format. The stream starts with new effects after startup, so a consumer needs a matching initial state, which an [append-only base](#a-base-and-its-position) gives. The server neither sends the stream anywhere nor applies it to another server; a separate command keeps [a second copy that can be restored](#a-second-copy-that-can-be-restored).

The mirror writes and syncs records after the AOF write syscall succeeds. AOF sync policy and client replies retain their normal semantics. A mirror record can be durable before its corresponding AOF write is durable. An AOF write can also succeed before the mirror stores it. The files form two separate persistence paths. Readers use shared directory locks so a live read cannot observe a batch while the mirror appends, syncs or prunes it. Use a local filesystem supporting file and directory fsync and advisory flock. The writer syncs new segment contents before publishing their names and syncs the directory after publishing or pruning segments.

Ordinary AOF rewrite keeps the stream's epoch, and only a restart ends it. Eski refuses `DEBUG RELOAD`, `DEBUG LOADAOF`, and changes to `dir` and `appendonly` that would break the mirror while it is configured. A failed AOF write or mirror operation stops capture for the session. Readers can drain the available records and see `Offline` at the tail once the writer releases its lock. This also reports a normal server exit. Each startup validates the existing epoch, truncates an incomplete last frame if present, and publishes a fresh random epoch. The records of the epoch that ended stay readable to their end, where the reader answers `Ended`, until the next start removes them or retention needs their space. Two kinds of segment are not kept: those of a log in another mode, when labels or owners were switched on in the configuration in between, and those that can hold data an `OWNERS FORGET` removed. Complete corrupt records, invalid segment headers and holes between retained segments fail recovery. A consumer goes on after a restart with a base of the new epoch.

## A base and its position

With a mirror, every base the AOF rewrite writes names the first position of the log that it does not hold. Such a base and the records from that position on are a complete copy of the data: nothing is missing and nothing is applied twice, whatever was written while the rewrite ran. The base carries the epoch, the position and the modes and names of the scheme in the auxiliary field `eski-change-anchor`, and a server that loads the file ignores the field. Bases in command form (`aof-use-rdb-preamble no`), files written by `SAVE` and `BGSAVE`, and bases written without a mirror or after it stopped have no such field.

The base that a start loads belongs to an earlier epoch or to none, so each start with a mirror runs one rewrite in the background, as `BGREWRITEAOF` would, once the server serves clients. There is none when bases are in command form.

`CHANGELOG POSITION` writes the pending changes to the AOF and to the log and answers with the `epoch` and with `next`, the position of the next record: every write that was answered or sent on the same connection before the command lies before it. With labels or owners it needs a top label, and in owner mode a login with `owner-operator`. It is refused inside transactions and scripts, answers `ERR CHANGELOG POSITION needs change-log-dir` without a mirror and `ERR the change log is stopped; restart the server to begin a new epoch` once the mirror has stopped. `INFO persistence` shows the same callers four fields on a server with a mirror:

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

`End` (exit 3) means the writer was active and no record exists at the supplied next position yet. `Offline` (4) means the writer is gone. `Ended` (7) means that a restart ended the epoch and the cursor stands at its end, so every record of it has been read; the stream goes on in the current epoch. `Wrong_Epoch`, `Stale`, and `Ahead` (5) mean that the directory no longer holds the epoch, retention removed the requested history, or the cursor is beyond the stored tail. A separate `Incomplete` or `Corrupt` result (1) reports damaged or incomplete input. `Unsupported` (6) means that a later Eski wrote the files in a form this reader does not know, and `Claimed` (8) that another `ship` writes the copy. Poll again on `End`. When continuity is lost, obtain a new baseline before using a different cursor.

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

One `ship` at a time writes a copy; a second one ends with `Claimed` (exit 8). Give each primary a copy of its own. A log file in the copy grows in place, so an object store cannot take the directory's part. The names that begin with `eski-ship` belong to the tool, and it deletes base and log files that its manifest does not list. The copy is plaintext and holds the data of all labels and all users, so what is said about the log above holds for it too, and for every restored directory.

**Checking and repairing.** `status` prints what the copy holds: one line for each stretch of positions without a hole, with the lowest and the highest position that `restore` takes, then the totals and the number of forgets that the copy covers.

```text
epoch=0102030405060708090a0b0c0d0e0f10 state=open from=1 to=41
files=2 bytes=57213 forget=0
```

`verify` reads every listed file. It compares the size and the SHA-256, reads each record of a log file with its checksums and its position, and compares the position that a base names. It prints the name and the reason for each file that fails, such as `Missing` or `Corrupt`, then `files=N damaged=N`, and exits with 1 when there is one. Neither command takes a lock, so both can run beside `ship`.

To repair a copy, restart `ship`. It writes a damaged or missing log file again, byte for byte, while the source still holds the records, and says `wrote NAME again`. Otherwise, and for every damaged base, it says `dropped NAME, which is damaged or missing`. The log files that no base reaches any more go with it, and the tool goes on where the rest ends. It copies the current base of the primary again when one is due. When it waits for a base instead, run `BGREWRITEAOF`.

**Forgetting a user in the copy.** The step that lists the base covering an `OWNERS FORGET` also removes every file from before that forget, those of ended epochs included. Positions from before it can then no longer be restored. A tool that was killed in between finishes the removal when it starts again. Keep `ship` running after a forget until `status` shows a `forget` of at least the number that `OWNERS FORGET` answered; until then the copy can hold the user's id and data. The directories that `restore` made, copies and snapshots of the copy, and a copy that no `ship` writes any more are the operator's to delete.

**Restoring.** `restore` creates the directory it is given, which must not exist, with an `appendonlydir` that holds the newest base at or before the position, the records from there up to the position, and a manifest. It compares every file it reads with its SHA-256 first. A position means what `CHANGELOG POSITION` answered: the result holds every record below it. Without one, `restore` takes the end of the newest epoch. It prints the line and the settings that `anchor` prints, with the epoch and the position of the result. Start a server with these settings, `appendonly yes`, the new directory as `dir` and the default file names, and set yourself what the log does not hold, as for [replaying a log](#a-log-with-labels-or-owners). When the scheme was renamed or extended between the base and the position, the server applies that while it loads, so give its configuration the new names before the next start. With `--snapshot-only` the result is one file with the base alone, and the printed position is that of the base.

`Wrong_Epoch`, `Stale` and `Ahead` (exit 5) mean that the copy does not hold the epoch, that the position lies before the first base or in a hole, or that it lies beyond the end. A missing or damaged file is named (exit 1), and positions that do not need it can still be restored. `restore` takes no lock, so it can run beside `ship`. When `ship` removes a file that `restore` still needs, `restore` fails and leaves nothing behind; run it again.

## What is left after a failure

A write passes through three states.

| State | What holds it | How to check |
| --- | --- | --- |
| answered | the client's reply | the reply |
| stored by the primary | the AOF, synced as `appendfsync` says, and the log, synced with every record | `CHANGELOG POSITION` answers a later position |
| shipped | the copy, synced and read back | `status` shows a later position |

No reply waits for the copy. The copy is behind by what the primary has written since the tool last looked, and a primary that is lost with its disk takes those writes with it.

| Failure | What is left | What to do |
| --- | --- | --- |
| the primary's process dies | every answered write, in the AOF, in the log and, once `ship` has caught up, in the copy; with `appendfsync everysec` and a busy disk the last two seconds can be missing | start it again; the copy ends the old epoch and goes on with the new one |
| the primary's host loses power | with `everysec` or `no` the log and the copy can hold writes that the AOF lost | go on with the restarted primary, or restore the end of the old epoch from the copy; the two differ from then on |
| the primary's disk is lost | everything the copy lists | restore its end |
| `ship` dies | the copy as its manifest lists it | start it again |
| a file of the copy is damaged or missing | every position that does not need the file | `verify` names it; restart `ship` |
| the log dropped records before they were shipped | the positions before the hole, and those from the next base on | `BGREWRITEAOF`; raise `change-log-retain-bytes` when the tool has to be away that long |
| the mirror stops, and `change_log_status` says so | what the log held until then; the primary goes on answering | restart the primary |
| the copy's disk is lost | the primary with all its data | `ship` to a new directory, and `BGREWRITEAOF` when it waits for a base |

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

`python3 -I test/compatibility/change_log.py --server bin/eski` (package items `change-log-coordinator` and `change-log-workers`) writes and parses these files with its own encoder in `test/compatibility/change_log_files.py`, checks the reader against them, compares the log of a running server with its AOF byte for byte across a rewrite, replays an exported stream in a second server and takes a cursor through every reason it can stop. With labels, with owners and with both it builds the dataset of the [labelled log tests](persistence.md#the-append-only-file) and requires every reader's view, the digests, the quotas and the forget sequence of the replayed server to equal those of the first, also across a rewrite, a renamed and extended scheme, quota evictions and a restart, and it kills the server with `SIGKILL` at each write to a segment and checks that the log holds every acknowledged write and at most one torn record. For bases it writes without pause from a second connection while rewrites run, restores each base with the records from its position in a new server and requires the state of the first; it does the same with the bases and the ended epoch that remain after a `SIGKILL` at four points of a rewrite, and with the bases of a rename and of a shutdown. In owner mode it forgets users and searches the directories for their data after the rewrite, after a clean shutdown and after the restart that follows `SHUTDOWN NOSAVE`, a stopped mirror or a `SIGKILL` in the middle of ending or deleting a segment. The kills need `strace`, like the `kill-matrix` item. The [simulation](simulation.md) cuts the power of a virtual disk at a chosen write of a scoped workload and compares what every scope reads after the replay. `test/fuzz/fuzz.py --target changelog` feeds damaged files to the reader and to recovery, and damaged fields to the code that reads the position from a base.

`python3 -I test/compatibility/change_log_ship.py --server bin/eski` (package item `change-log-ship`) ships the log of a running server through two rewrites, and with labels through a rename, restores the end and three positions in between in new servers and requires the state the primary had at each of them. It restores the end a second time from the first base alone, follows a primary over a restart, and starts a second `ship` beside the first. A parser of its own checks every rule of the manifest, every SHA-256, that the copied frames equal those of the source and what `status` and `verify` print, and `restore` and `verify` are run against a copy that the test wrote itself, whole and with each file damaged or missing. `test/fuzz/fuzz.py --target ship` parses damaged manifests, and checks that adding a base, a forget and retention keep what they leave valid.

`python3 -I test/compatibility/change_log_faults.py --server bin/eski` (package item `change-log-faults`, which needs `strace`) kills `ship` at eight points: at the creation, a write and the sync of a log file, at the write of a manifest and at two of its renames, at the write of a base and at the removal of a file. Each time the copy must be whole before the restart, and a server restored from it afterwards must equal the primary. The driver damages and removes files of a copy and checks that `verify` names them and that a restart repairs or drops them, and it lets the log drop records that nobody shipped. It kills the primary under load and at four points of a rewrite, and compares the end of the old epoch in the copy with the answered writes and with the log. In owner mode it forgets a user while the tool runs, while it is away and with the tool killed in the middle of the removal, and searches the copy and the restored server for the user's data.
