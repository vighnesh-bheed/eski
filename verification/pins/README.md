# Pin protocol verification

Two bounded models check the protocols that let a compute worker read shared data while the coordinator keeps serving other clients. The first covers a vector similarity search, or the search half of a compare-and-swap insertion, over a vector set. The second covers `FT.SEARCH`, `FT.AGGREGATE` and `FT.HYBRID` over the partitions of an index. Each explores every reachable state of small scenarios and rejects deliberately broken variants of its protocol. Neither proves the executable.

Run from the repository root:

```sh
python3 -I verification/pins/verify.py --output /absolute/path/for/the/receipt
```

`--output` must be absolute and outside the verification sources. `--server` and `--tsan-server` are accepted for the same command form as the other areas and are not used: this area has no implementation probe of its own. The [combined runner](../README.md) includes it. These tests exercise the code: for vector sets the unit tests in `src/vset_threads_test.odin`, `src/compute/wait_test.odin` and `src/vsettype/threads_test.odin` and the driver `test/threading/vsim.py`, for index searches the unit tests in `src/search_threads_test.odin` and `src/search_scoped_test.odin` and the drivers `test/threading/search.py` and `test/threading/search_gate.py`.

`explorer.py` holds the exploration that both models share, `vectors.py` and `search.py` the two models.

## Why there are two protocols

Both pin what a worker reads, and in both a writer deals with every pin on what it is about to change before it changes it. They differ in what a reply shows. A vector search answers with the set as it was when the command arrived, so a writer first writes the reply of every search that it overtakes. An index search takes effect when it is published: the coordinator runs the command again and uses a recorded walk only while everything that walk read is unchanged. A writer therefore has no reply to write. It tells the searches on its partition to stop and waits for one stretch of a walk at most.

## Vector sets: what is modelled

| Source | Abstract step |
| --- | --- |
| `src/vset_threads.odin` `vset_vsim_submit`, `vset_cas_submit`, `vset_pin` | the coordinator pins the set and queues the job; a missing set is answered inline and pins nothing; when the pool cannot take the job (full queue, the memory budget, a stopped pool) the coordinator searches at once and keeps the job, pinned, for the next completion pass |
| `src/compute/pool.odin` `worker_main` | a worker takes the queue head; a cancelled job is completed without running its procedure; a search's completed state ends the reading but not the pin, which holds until the reply has been written from the set |
| `src/vset_threads.odin` `vset_write_hook`, `vset_quiesce`, `vset_settle`, `vset_quiesce_all` | a writer, a free, a lazy-free hand-off or a flush first settles every job that pins the set: a queued job is withdrawn and, unless cancelled, searched and its reply written at that point; a running job is waited for on the pool's condition; a finished job whose reply is not yet written has it written, unless cancelled; the coordinator runs nothing else meanwhile |
| `src/compute_integration.odin` `compute_tick`, `compute_handle`, `compute_ready_run`, `compute_release` | a completed, withdrawn or coordinator-searched job is published unless it was cancelled, its reply written from the set if a writer has not already done so, then released |
| `src/compute_integration.odin` `compute_conn_closed`, `src/owner_commands.odin` `owners_close` | closing a client, or forgetting the owner whose connection holds the job, cancels it |
| `src/compute_integration.odin` `compute_before_fork` | a fork stops and joins the pool, which drains the queue, before the snapshot |

One or two workers, one to three jobs over two sets owned by two owners, five writer programs (a change, a free, a change and a free of different sets, a flush of every set, two changes) and six event programs (none, a client close, a forget, a fork, close and forget, close and fork): 180 scenarios with 404,008 states and 950,617 steps between them. Each state is checked for: no change or free of a set while a job that pinned it reads; a job reads the set as it was when it was admitted (so a threaded reply equals the inline reply at the same point of the command order); no job reads a freed set; a withdrawn job never runs; cancelled or forgotten work publishes nothing; a fork snapshot has no reading job; every pin is released when the work is done; every reply is written from the set as it was when its job was admitted, whether at publication or by a writer's settle.

| Mutant | Found as |
| --- | --- |
| `writer_skips_quiesce`: a writer changes the set without settling its pins | a change while a pinning job reads |
| `pin_released_by_procedure`: the pin is released by the job's procedure, which a cancelled job never runs | a writer that can never proceed |
| `pin_not_counted`: submission does not record the pin | a change while a pinning job reads |
| `publish_cancelled`: a cancelled job is published | cancelled work publishes |
| `fork_without_join`: the snapshot is taken without joining the pool | a fork snapshot with a reading job |
| `pin_released_at_completion`: the worker's completion ends the pin, as before replies were written on the coordinator | a reply written from a set that changed after the search |
| `coordinated_without_pin`: a search the coordinator ran because the pool was full keeps no pin | a reply written from a set that changed after the search |

## Index searches: what is modelled

A partition is an identity and a version. A change raises the version, a free leaves nothing, and a partition that is made or rebuilt has a new identity. A reader sees a fixed list of partitions, some of which may not exist yet.

| Source | Abstract step |
| --- | --- |
| `src/search_threads.odin` `search_job_open`, `search_job_admit`, `src/search_walk.odin` `search_walk_plan_begin` | the coordinator notes identity and version of every partition the reader sees, pins them and queues the job; a search the pool cannot take keeps no plan and no pin and is left to its publication; a view without a partition is answered at once |
| `src/compute/pool.odin` `worker_main`, `src/search_threads.odin` `search_worker` | a worker takes the queue head; a job already told to stop is completed without a walk; otherwise it reads the partitions and either records its walks or ends without them, because it was told to stop or because it outgrew its reservation. A job that is told to stop may still have finished its walks |
| `src/search_threads.odin` `search_write_hook`, `search_quiesce`, `src/ftindex/ftindex.odin` `write_fence` | before a partition changes or is freed, every search that pins it and has not finished is told to stop, a queued one by taking it back; the writer waits for those that run, releases the pins and only then goes on. Searches that do not read the partition are left alone. A command with several partitions, such as a flush, does this for one after the other |
| `src/search_hashes.odin` `search_index_partition`, `search_part_compact` | a first document adds a partition, which stops nobody; a rebuild frees the old partition behind the fence |
| `src/search_threads.odin` `search_commit`, `search_commit_take`, `search_memo_find`, `search_memo_take`, `src/search_walk.odin` `search_walk_inputs_same` | the publication runs the command again. It uses the recorded walks only if the partitions the reader sees now are the noted ones with the noted versions, asks for each match whether this reader may see it at that moment, and otherwise walks the partitions itself |
| a key that hides a copy of the same name in a lower partition | what a reader may see in a partition changes while the partition does not |
| `src/compute_integration.odin` `compute_conn_closed`, `compute_handle`, `src/acl.odin` `acl_evict_conn`, `acl_close_doomed` | a killed client's search is told to stop and dropped. A client whose login is deleted stays open until the end of the event loop pass, and a search that is published in between is dropped too |
| `src/keyspace_owners_forget.odin` `keyspace_owner_forget`, `src/owner_commands.odin` `owners_close` | a forget frees the owner's partitions, each behind the fence, and then closes the owner's clients |
| an ACL change that takes a partition out of a reader's sight | the view shrinks while a job is pending |
| `src/compute_integration.odin` `compute_before_fork` | a fork stops and joins the pool, which drains the queue, before the snapshot |

One or two workers, one to three searches over two or three partitions, of which one belongs to an owner whose clients send the first and the third search. Nine writer programs: a change, a free, a rebuild, a copy hidden without a change, a flush, a forget, a change and a free of different partitions by two commands, a first document that adds the third partition, and that beside a flush of all three. Six event programs: none, a killed client, a deleted login, a view that shrinks, a fork, and a fork with a killed client. That makes 324 scenarios with 922,651 states and 2,429,222 steps between them. Each state is checked for:

- no partition changes or is freed while a search reads it, a worker reads every partition as it was when its search was admitted, and none reads a freed one;
- a reply shows every partition as it is when the reply is published, and nothing its reader may not see then;
- a killed or evicted client is sent nothing, and a client that stays connected is answered, also when a writer stopped its search;
- a write stops only the searches that read its partition, and it waits only for searches that it has told to stop;
- a fork snapshot has no reading search, and every pin is released when the work is done.

| Mutant | Found as |
| --- | --- |
| `writer_skips_the_fence`: a writer changes a partition without dealing with its pins | a change while a search reads |
| `pin_released_at_submission`: the pin ends once the job is queued | a change while a search reads |
| `versions_not_compared`: the publication compares identities only | a reply that shows old data |
| `only_own_partition_compared`: a walk is used if its own partition is unchanged, though its scores rest on the statistics of all | a reply that shows old data |
| `added_partition_not_compared`: the publication does not notice a partition that has been added | a reply that shows old data |
| `copies_judged_on_the_worker`: which copies the reader may see is decided during the walk | a reply that shows a hidden copy |
| `admitted_view_is_answered`: the publication answers for the view the search was admitted with | a reply that shows a partition out of the reader's sight |
| `killed_client_is_answered`, `evicted_client_is_answered`: the publication misses that the client is lost | a reply to a lost client |
| `stopped_search_is_dropped`: a search that a writer stopped is dropped like one whose client is gone | a client that waits for ever |
| `fence_stops_every_search`: a write stops searches that do not read its partition | a search disturbed by data its reader cannot see |
| `fence_only_waits`: a writer waits for running searches without telling them to stop | a wait for a whole search |
| `fork_without_join`: the snapshot is taken without joining the pool | a fork snapshot with a reading search |
| `dropped_search_keeps_its_pin`: a dropped search is released without its pins | a pin that stays |

## What holds for both

Every reachable state has a completion path and the progress graph is acyclic, so both protocols terminate under fair worker steps. Each counterexample is replayed step by step against its model before it counts.

In both a fork waits until the pool has worked off its queue. Taking queued searches back instead would shorten that wait only to spend more time afterwards: the coordinator would have to do one after the other what the workers do side by side.

## What the models do not express

They have no connections and no reply order, so they cannot state that a client's observations are the same whether a job ran on a worker or on the coordinator because the pool was full; the `Twins` cases of both drivers check that. They do not model memory: that every byte a job holds is reserved is checked by unit tests and the drivers. They do not model durations, so the rule that the time a writer spends settling other jobs is not billed to it is checked by the drivers. They have no documents that expire, no shutdown and no change of the configuration while a job is pending; the drivers and the [lifecycle check](../lifecycle/README.md) cover those.

The vector model leaves out the commit of `VADD ... CAS` as a write that must itself settle other pins, the table of commits held by a client pause, and connection identity by descriptor, id and token.

In the index model all walks of a search are one step, so it does not show a job that has recorded some of its walks and not the others. It compares partitions only: that the publication also compares the query, its options, the index and the configuration, and that a recorded walk is used once, is checked by the unit tests, and a build with `-define:SEARCH_JOB_AUDIT=true` repeats every walk it uses.
