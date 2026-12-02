# JSON documents

JSON values are native keys. They support [key lifecycle operations](keyspace.md), [labels](labels.md) and [owners](owners.md). A document has one key, one expiry and one access scope. `TYPE` reports `ReJSON-RL` for a JSON key. Use [search over JSON](search.md#create-and-query-an-index) to index typed values selected from documents.

```sh
redis-cli -p 6399 JSON.SET item:one '$' '{"body":{"title":"Memory stores","count":1},"tags":["db"]}'
redis-cli -p 6399 JSON.GET item:one '$.body.title'
redis-cli -p 6399 JSON.NUMINCRBY item:one '$.body.count' 1
redis-cli -p 6399 JSON.ARRAPPEND item:one '$.tags' '"search"'
redis-cli -p 6399 JSON.GET item:one .body.title
```

Use `$` for JSONPath and `.` for the legacy root. JSONPath reads such as `JSON.GET item:one '$.body.title'` return a JSON array of matches. The legacy read in the example returns the selected JSON string. Use single quotes in a shell to preserve path characters and JSON string quoting. JSONPath supports field and array selection, wildcards, recursive descent, unions, slices and supported filter expressions. Where a mutation selects several matches, some commands can apply earlier changes before reporting a later error.

| Operation | Commands |
| --- | --- |
| Read and inspect | `JSON.GET`, `JSON.MGET`, `JSON.TYPE`, `JSON.RESP`, `JSON.DEBUG MEMORY`, `JSON.DEBUG HELP` |
| Write and remove | `JSON.SET` with `NX` or `XX`, `JSON.MSET`, `JSON.MERGE`, `JSON.DEL`, `JSON.FORGET`, `JSON.CLEAR` |
| Edit scalars | `JSON.NUMINCRBY`, `JSON.NUMMULTBY`, `JSON.NUMPOWBY`, `JSON.TOGGLE`, `JSON.STRAPPEND`, `JSON.STRLEN` |
| Work with arrays | `JSON.ARRAPPEND`, `JSON.ARRINDEX`, `JSON.ARRINSERT`, `JSON.ARRLEN`, `JSON.ARRPOP`, `JSON.ARRTRIM` |
| Inspect objects | `JSON.OBJKEYS`, `JSON.OBJLEN` |

`JSON.MSET` takes successive key, path and value triples. `JSON.MGET` takes one path after all keys and reports each key to `COMMAND GETKEYS`, enabling ACL checks on every read. The [command inventory](commands.md#module) lists argument metadata and the available spellings.

## Format and limits

The parser accepts UTF-8 JSON text, signed and unsigned integers and finite floating-point values. JSON text input and output are bounded at 512 MiB. The parser and document operations cap depth at 127 containers and bound nodes, entries and result rows at 16,777,216. Paths are limited to 1 MiB, 1,024 selectors or expression operations, with their own nesting and evaluation bounds. The filter implementation covers a subset of the Redis extensions. Regex supports anchors, case-insensitive matching, character classes, wildcards and simple repetition. Grouping, alternation and counted repetitions are outside that subset. Binary BSON input is rejected. `JSON.SET` accepts FP16, BF16, FP32 and FP64 via `FPHA` for supported numeric arrays. The full interaction of narrowing and subsequent edits is outside the reference comparisons. Without `FPHA`, Eski prints every number in the shortest form that reads back as the stored value. Redis stores some arrays whose numbers are all exact in half precision in a compact form and prints them with fewer digits, for example `[-0.2451,0.5]` for `[-0.2451171875,0.5]`. A single element and `JSON.RESP` still show the full value there.

With no path, `JSON.DEBUG MEMORY key` reports the bytes held by the complete value in its arena. Specifying a path preserves the established estimate for that subtree, including an explicitly supplied root path. In the estimate, each array item has a 24-byte value record, each array has a pointer slot per reserved item, and each object has a 24-byte slot per reserved member. A string of up to 8 bytes lives in its value. The estimate rounds small blocks up to 8 bytes and includes the allocation header and alignment of larger blocks.

A small document is held as one record without an arena: an object of at most 32 values in at most 8 objects of at most 16 members each, with names and strings of at most 255 bytes and compact arrays of at most 504 bytes, all within 2,048 bytes. For a record, every form of `JSON.DEBUG MEMORY` reports record bytes. The form without a path and the root path give the whole record. Any other path gives the bytes each matched value takes in the record together with its children, and an item of a compact array gives its item width. A member's name counts toward the object that holds it, so the members of an object and the object's own bytes add up to the object's figure. `MEMORY USAGE` counts the record, the 40-byte header, the entry and its key. A write through a path opens the record into the editable representation described here. A whole-document write packs at once. Background maintenance packs a document that fits again once about four seconds have passed without a write command for it, at most 640 documents a second, and not while a snapshot or rewrite child runs, so these figures can fall a few seconds after the last write. A document that went through this starts again with exact capacities when it is next written.

A compact array of up to 4,096 numbers, short strings, booleans or nulls holds an 8-byte header and 1, 2, 4, 8 or 9 bytes per item, depending on the items. Compact object member slots use 16 bytes. Structural edits use the editable representation so reserved capacities follow the same growth and compaction rules as earlier releases. A whole-document write, copy or compaction can pack eligible arrays again. Snapshot loading uses compact storage and restores the original editable allocation order when a loaded document first needs a structural edit.

`MEMORY USAGE` includes the document arena, its 40-byte header, chunk headers, the entry and its key. After edits it includes unused arena capacity. When released space and spare chunk capacity reach 128 bytes and exceed half the live footprint, the document is rebuilt. `used_memory` also includes allocator rounding and heap headers. Below top clearance, or when acting for an owner, the caller receives the existing content-based memory charge. Scope quotas use that same charge. Global `maxmemory` counts actual allocations.

Snapshots and `DUMP` use Eski's native JSON payload. `RESTORE` and `MIGRATE` can move it between Eski instances where the access mode permits. Use JSON text to move documents between engines. Append-only rewrite preserves deadlines and uses `JSON.SET` for lossless text round trips or native `RESTORE` when text would change a stored value, including FPHA arrays. [Persistence](persistence.md#search-definitions-and-json-values)
