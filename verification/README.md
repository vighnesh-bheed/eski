# Scheduling, lifecycle and pin verification

Areas 7 and 8 complement the [Lean model contracts](../proofs/README.md) with bounded exhaustive state exploration and targeted checks of actual Odin code. The pin models explore how compute workers read vector sets and index partitions that the coordinator may want to change; the code itself is checked by its unit tests and drivers.

| Area | Project | Main checks |
| --- | --- | --- |
| 7. Worker scheduling | [Scheduling](scheduling/README.md) | Conflicting record ownership, accepted order, publication, rollback/retry and writes after disconnect |
| 8. Fork and shutdown | [Lifecycle](lifecycle/README.md) | Reconciliation, park versus join, active callbacks, fork snapshots, child reset and logger teardown |
| Pins | [Pins](pins/README.md) | Changes beside readers, stopped and withdrawn jobs, recorded walks, lost clients, changed visibility and forks |

## Run

From the repository root, with the existing Odin/clang toolchain and prepared native dependencies:

```sh
python3 -I verification/verify.py --server /absolute/path/to/qualified/eski
```

Add `--tsan-server /absolute/path/to/qualified/eski-tsan` for the targeted server checks under ThreadSanitizer. The scheduling project always builds its small instrumented harness and requires its deliberate race control to demonstrate working instrumentation. Supplied server executables and runtime source must match the explicitly pinned qualified checkpoint; these checks stop on drift instead of silently testing another build. The release executable embeds the absolute paths of its source files, so its pinned hash reproduces only from a checkout at the path where it was built. Debug builds, the thread-sanitizer build among them, are not byte-reproducible with the pinned Odin release, so the pinned thread-sanitizer hash identifies one kept executable built from the pinned source.

The aggregate runs each area sequentially, validates complete exploration, invariant inventories, mutation witnesses, source/tool identities and, for areas 7 and 8, actual check outcomes, and writes a success receipt only after all selected areas pass. Use `--area scheduling`, `--area lifecycle` or `--area pins` for one area, `--list` to show the grouping and `--output /absolute/path` for a dedicated artifact directory. Default outputs stay under ignored `verification/.build/areas-seven-eight/`. Compiler and runtime probes share repository locks and use owned temporary data and processes.

The individual READMEs state exact bounds, source-to-model mappings and tested paths. Exhaustion covers every reachable state of those finite models, including their declared input scenarios. It does not prove the model is a formal refinement of the executable, cover arbitrary job counts, establish universal weak-memory safety or show that every operating-system call succeeds. Progress assumptions and environmental stuttering are explicit. Deliberately broken model rules must produce replayable counterexamples; exploration caps cannot count as success.

Performance analysis and benchmarking, area 10, remain a separate stage. These checks make no speed or memory-efficiency claim.
