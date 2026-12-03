# Formal verification projects

The first phase groups correctness work for areas 1–6 and 9. Each project pairs an executable Lean model with mathematical specifications, kernel-checked theorems, an axiom audit and comparisons against actual Odin code. The individual project documentation defines the covered contracts, assumptions and remaining obligations.

| Group | Areas | Project |
| --- | --- | --- |
| Storage | 1. Hash-table resizing; 6. Memory accounting | [Storage](storage/README.md) |
| Command state | 2. Worker rollback; 3. Expiry and persistence | [Effects](effects/README.md) |
| Encoding | 4. Request parsing; 5. Packed data codecs | [Encoding](encoding/README.md) |
| Arithmetic | 9. Bit and integer operations | [Bitfields](bitfield/README.md) |

Areas 7 and 8, worker scheduling and fork/shutdown, have separate [bounded concurrency and lifecycle checks](../verification/README.md). Area 10 covers performance analysis and measurement; benchmarks remain deferred.

The vector packages have their own project, [Vectors](vector/README.md), which the aggregate runner includes after the first phase. It covers the Hadamard projection, int8 quantisation, binary encoding, scores and the arena free list in `src/vmath`, the candidate heaps, the visited set, the graph links, the link encoding and the twin chains in `src/hnsw`, compiled filter programs in `src/vfilter`, and the labelled vector set of `src/vsettype`: the exact merge of partition results, name resolution and the reader's view, the independence of each label's partition from what the reader cannot see, the agreement of the labels-off and labelled paths on a plain set, the move of an element between labels and the labelled vector set commands as the server dispatches them, and the version 2 vector set payload with the graph restore of `src/hnsw`: a round trip that gives every well-formed state back, a loader check of ten necessary clauses with link symmetry, and the order of copies rebuilt from their saved ranks. Its receipt names its areas instead of numbering them.

The access labels have their own project, [Labels](label/README.md), which the aggregate runner includes after the vector project. It covers the label lattice with its trust ordering, the marking parser and formatter, the label table and its persistence encoding, the visibility bitsets, the accept adapters with a transcription of the filtered search of `src/hnsw`, the read and write rules and the label-partitioned counters in `src/label`, and in its `owners` area the owner order of `src/owner` and the arrival of a command's owner, with the key areas carried to principals of a label and an owner and a `forget` area for `OWNERS FORGET`. Its receipt also names its areas.

The retrieval leaves have three projects, which the aggregate runner includes after the label project. [Postings](postings/README.md) covers the Stream VByte codec, the sorted-array kernels, the Roaring bitmaps and their serialization, the cursor algebra and phrase windows of `src/postings` and `src/retrieve`, the label-partitioned term statistics and the BM25STD and RRF formulas. [Text](text/README.md) covers the byte classes, the document tokenizer, the Unicode 17.0.0 lower-casing and fold, the stop-word tables and the analysis position and stem rules in `src/text`. [Query](query/README.md) covers a fragment of the `src/ftquery` lexer and parser in dialects 1 and 2 and compares it with recorded reference output. Their receipts name their areas. `src/prefix` is not yet modelled.

## Recorded coverage

The first phase contains 278 named contract theorems. The complete kernel inventory additionally checks generated declarations. The comparison counts below use different units and should be read by row.

| Area | Named theorems | Actual Odin comparison evidence |
| --- | --- | --- |
| 1. Hash-table resizing | 141 | 22,227 table operations and 3,714 SCAN rounds, including non-power-of-two capacities, growth and shrink rules, the production resize start and `db_make_room` in both partition roles, heap-role tables crossing 1,024 slots in both directions, the compact owner form's short tables through the whole ladder and compaction, timed keys, partial migration, collisions, deletions and swaps |
| 2. Worker rollback | 18 | Five internal-failure, success and ordinary command-error fixtures |
| 3. Expiry and persistence | 27 | 7,958 hash-operation steps, ten ordinary-key translation fixtures and two exact-deadline fixtures |
| 4. Request parsing | 16 | 1,629 arithmetic guards and 4,042 fragmented-input prefix checks |
| 5. Packed codecs | 26 | 11,376 codec, decode, validation and traversal rows |
| 6. Memory accounting | 40 | 1,527 pool accounting operations and rollback/ownership checks, plus role, table-byte, mapped-byte, timed-key and key-cell counters on each of the 22,227 table rows, and 1,174 heap-role string-value rows compared for the Odin bridge only |
| 9. Bit and integer operations | 35 | 49,629 programs containing 100,155 operations |

These checks passed in a fresh aggregate rebuild over the source tree of development commit 21ca928 on 7 November 2026 with Lean 4.35.0 and the repository's Odin toolchain. Each project records its own source, artifact and corpus identities. Validation/traversal rows, whole-parser fast/slow comparisons, ordinary-key translator fixtures and actual Odin correspondence remain tests where the individual documentation says so; their presence does not extend the formal proof claims.

## Run the first phase

Use the pinned Lean 4.35.0 toolchain, Odin and Python 3.11 or newer. The [bitfield instructions](bitfield/README.md#run) describe obtaining the official compiler without a global installation. The effects project also needs the existing release Lua and diagnostics native archives prepared by the [normal dependency build](../docs/build-run-test.md#build); its verifier reads those inputs without rebuilding them. These projects use Lean core and Std; they do not add a server build or runtime dependency.

From the repository root:

```sh
LEAN_BIN_DIR=/absolute/path/lean-4.35.0-linux/bin python3 -I proofs/verify.py
```

The aggregate runner verifies projects sequentially. Use `--clean` for a fresh rebuild, `--project storage` to select one project, `--list` to show the grouping and `--output /absolute/path` to select an artifact directory. Default artifacts remain under ignored `proofs/.build/phase-one/`, with a separate project log and receipt plus an aggregate receipt. The aggregate receipt is produced only after every selected project succeeds and its theorem assumptions, source fingerprints, per-area evidence and executable identities pass validation.

## Audit coverage

The shared [audit runner](kernel_audit.py) uses [Lean's loaded environment](KernelAudit.lean) to inspect declarations by their source module. It recursively builds and imports every project Lean module, including `Main`, and checks the dependency closure of every project-origin declaration against `propext`, `Classical.choice` and `Quot.sound`. Project axioms, admitted proofs and native-evaluation proof axioms are rejected, including declarations outside the usual namespace or absent from the printed contract manifest. Private and generated declarations are included. A module that cannot be inventoried stops verification.

The printed contract manifest names the mathematical results used in each area's evidence. Receipts distinguish those named theorems from the larger kernel theorem inventory, which also includes generated results. `kernel-inventory.json` records module, source, compiled-artifact and audit-tool identities; the aggregate runner checks that inventory and its agreement with the named manifest. Source text layout is not used to decide which declarations require dependency checks.

Formal proofs apply to the Lean definitions. Actual Odin comparisons provide finite evidence of correspondence. The project documents distinguish proved properties from tested behavior and do not establish a verified translation of the Odin executable. Memory accounting concerns charged, reserved or requested bytes, with the pool ledger, table bytes and key cells described by the storage project; it does not measure process RSS or bytes per stored key. Performance benefits require separate implementation changes and measurements.
