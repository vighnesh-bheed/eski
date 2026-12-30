# Local change log

Eski can mirror the canonical effects written to its append-only file (AOF) into a segmented local stream. Set these startup options for an unlabelled instance with AOF enabled.

```text
appendonly yes
change-log-dir /path/to/private/change-log
change-log-segment-bytes 67108864
change-log-retain-bytes 1073741824
```

Create a dedicated directory owned by the server's effective user with mode `0700`. Files use mode `0600`, and the `eski-change-` namespace belongs to the stream. Only one Eski writer may use the directory at a time. An empty `change-log-dir` disables the mirror. Encryption, access labels and owners are incompatible with the plain format the server writes. Eski rejects those combinations at startup and refuses runtime activation of labels or owners with a mirror configured. The file format and the reader below also know a scoped form for labels and owners; no server writes it yet. Decommission any existing plaintext export before adopting encrypted storage or assigning private scopes to its data.

A record contains a complete successful AOF write batch. The payload preserves AOF byte order and may contain multiple changes, expiration or eviction effects, replay metadata and `MULTI`/`EXEC` groups. Each record includes the selected database at the start of the batch. When it is `-1`, Eski had no previous selection for the AOF file and the payload supplies a `SELECT` before database-specific effects. The payload keeps AOF-only syntax, including metadata where applicable. It is intended for local consumers that understand the Eski AOF format. The stream starts with new effects after startup, so a consumer needs its own matching initial state. Eski does not ship a replica or apply this stream to a server.

The mirror writes and syncs records after the AOF write syscall succeeds. AOF sync policy and client replies retain their normal semantics. A mirror record can be durable before its corresponding AOF write is durable. An AOF write can also succeed before the mirror stores it. The files form two separate persistence paths. Readers use shared directory locks so a live read cannot observe a batch while the mirror appends, syncs or prunes it. Use a local filesystem supporting file and directory fsync and advisory flock. The writer syncs new segment contents before publishing their names and syncs the directory after publishing or pruning segments.

Ordinary AOF rewrite keeps the stream's epoch. Eski refuses `DEBUG RELOAD`, `DEBUG LOADAOF`, and changes to `dir` and `appendonly` that would break the mirror while it is configured. A failed AOF write or mirror operation stops capture for the session. Readers can drain the available records and see `Offline` at the tail once the writer releases its lock. This also reports a normal server exit. Each startup validates the existing epoch, truncates an incomplete last frame if present, and publishes a fresh random epoch before retiring the previous one. Complete corrupt records, invalid segment headers and holes between retained segments fail recovery. A restart requires a fresh consumer baseline.

## Read a cursor

Build the local reader from the checkout.

```sh
odin build tools/change_log -out:/tmp/eski-change-log
/tmp/eski-change-log /path/to/private/change-log first
/tmp/eski-change-log /path/to/private/change-log read EPOCH POSITION
/tmp/eski-change-log /path/to/private/change-log scope EPOCH POSITION
/tmp/eski-change-log /path/to/private/change-log export EPOCH POSITION [COUNT]
/tmp/eski-change-log /path/to/private/change-log continue EPOCH POSITION [COUNT]
```

`first` prints the epoch in hexadecimal and the first retained position in decimal. Positions start at 1 and address the next record to consume. A successful `read` writes one binary AOF batch to stdout and `db=NUMBER next=POSITION` to stderr. Persist the next position with the same epoch after consuming the batch. The reader checks integrity as it scans from the selected segment's start.

`scope` prints the modes and names that hold for the record at the position, or for the next record when the position is the end of the log: one line `version=1 labelled=0 owners=0 forget=0` for a plain log, and for a scoped one its flags, its count of forgotten owners and the settings a server needs to read the record, one per line in the form of the configuration file (`label-levels`, `label-compartments`, `label-trust-levels` and `owners`).

`export` writes every record from the position on, or the first COUNT of them, as one stream that a fresh append-only file can hold: for a scoped log the marker record that opens such a file, then a `SELECT` of the database the first record starts in, unless that record brings its own, then the records' bytes. `continue` writes the same without the marker, to extend a stream exported earlier. Both end at the tail of the log and print `next=POSITION` to stderr, followed by `End`, `Offline` or `Incomplete` when the tail rather than COUNT ended them, and exit with 0. A server replays the stream when it has the configuration `scope` prints and the state the stream starts from, which is an empty server only at position 1 of a log that began on an empty server.

`End` (exit 3) means the writer was active and no record exists at the supplied next position yet. `Offline` (4) means the writer is gone. `Wrong_Epoch`, `Stale`, and `Ahead` (5) mean the epoch changed, retention removed the requested history, or the cursor is beyond the stored tail. A separate `Incomplete` or `Corrupt` result (1) reports damaged or incomplete input. `Unsupported` (6) means that a later Eski wrote the files in a form this reader does not know. Poll again on `End`. When continuity is lost, obtain a new baseline before using a different cursor.

Segments roll at the configured size before appending a record that would cross the target. A single record can exceed the segment target and is capped at 1 GiB. Retention removes whole oldest segments and always keeps the newest segment. A large record can therefore temporarily exceed the retention target.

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

`python3 -I test/compatibility/change_log.py --server bin/eski` (package items `change-log-coordinator` and `change-log-workers`) writes and parses these files with its own encoder in `test/compatibility/change_log_files.py`, checks the reader against them, compares the log of a running server with its AOF byte for byte across a rewrite, replays an exported stream in a second server and takes a cursor through every reason it can stop. `test/fuzz/fuzz.py --target changelog` feeds damaged files to the reader and to recovery.
