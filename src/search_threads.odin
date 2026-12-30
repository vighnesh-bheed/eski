package main

import "base:intrinsics"
import "base:runtime"
import cp "compute"
import dt "doctable"
import fi "ftindex"
import fq "ftquery"
import "retrieve"

SEARCH_JOB_AUDIT :: #config(SEARCH_JOB_AUDIT, false)
ESKI_SEARCH_GATE :: #config(ESKI_SEARCH_GATE, false)
SEARCH_GATED :: ODIN_TEST || ESKI_SEARCH_GATE

SEARCH_JOB_SLACK :: 64 * 1024

Search_Memo :: struct {
	ready:       bool,
	problem:     fi.Error,
	query_error: fq.Error,
	result:      fi.Result,
	vectors:     [dynamic]fi.Vector_Hit,
}

Search_Task :: struct {
	using base: Compute_Task,
	arena:      cp.Arena,
	plan:       Search_Walk_Plan,
	memos:      []Search_Memo,
	view:       fi.Execution_View,
	keys:       map[string]bool,
	dialects:   bit_set[1 ..= 4],
	timeout:    u64,
	deadline:   u64,
	checks:     u64,
	reading:    bool,
	expired:    bool,
	taken:      bool,
	missed:     bool,
}

Search_Job_Facts :: struct {
	view:       ^Search_Query_View,
	scorer:     fi.Scorer_Kind,
	parsed:     ^fq.Parsed,
	filter:     ^fq.Parsed,
	field:      int,
	timeout_ms: Maybe(i64),
}

Search_Job_Event :: enum u8 {
	Withdrawn,
	Waited,
	Answered,
	Missed,
}

#assert(offset_of(Search_Task, base) == 0)
#assert(intrinsics.type_struct_field_count(fi.Result) == 12)

search_commit_task: ^Search_Task
search_reading: int

Search_Gate :: struct {
	at:      int,
	seen:    int,
	entered: u32,
	release: u32,
}

search_gate: ^Search_Gate

when SEARCH_GATED {
	@(private = "file")
	search_gate_hold :: proc "contextless" (task: ^Search_Task) -> bool {
		gate := intrinsics.atomic_load_explicit(&search_gate, .Acquire)
		if gate == nil || intrinsics.atomic_add_explicit(&gate.seen, 1, .Acq_Rel) + 1 != intrinsics.atomic_load_explicit(&gate.at, .Acquire) {
			return false
		}
		intrinsics.atomic_add_explicit(&gate.entered, 1, .Release)
		for intrinsics.atomic_load_explicit(&gate.release, .Acquire) == 0 && !cp.cancelled(&task.job) {
			intrinsics.cpu_relax()
		}
		intrinsics.atomic_sub_explicit(&gate.entered, 1, .Release)
		return true
	}

	search_gate_open :: proc "contextless" () {
		if gate := intrinsics.atomic_load_explicit(&search_gate, .Acquire); gate != nil {
			intrinsics.atomic_store_explicit(&gate.release, 1, .Release)
		}
	}
}

when ESKI_SEARCH_GATE {
	@(private = "file")
	search_gate_shut: Search_Gate

	search_gate_debug :: proc(c: ^Conn, args: [][]u8) -> bool {
		gate := &search_gate_shut
		switch {
		case len(args) <= 2 && eq_nocase(args[0], "close"):
			at, ok := i64(1), true
			if len(args) == 2 {
				at, ok = parse_i64(args[1])
			}
			if !ok || at < 1 {
				reply_error(c, ERR_NOT_INT)
				return true
			}
			intrinsics.atomic_store_explicit(&gate.at, 0, .Release)
			intrinsics.atomic_store_explicit(&gate.release, 0, .Release)
			intrinsics.atomic_store_explicit(&gate.seen, 0, .Release)
			intrinsics.atomic_store_explicit(&gate.at, int(at), .Release)
			intrinsics.atomic_store_explicit(&search_gate, gate, .Release)
			reply_ok(c)
		case len(args) == 1 && eq_nocase(args[0], "open"):
			search_gate_open()
			reply_ok(c)
		case len(args) == 1 && eq_nocase(args[0], "held"):
			reply_int(c, i64(intrinsics.atomic_load_explicit(&gate.entered, .Acquire)))
		case:
			return false
		}
		return true
	}
}

search_job_events: [Search_Job_Event]int
search_job_work: [cp.CAPACITY]Search_Walk_Work

@(private = "file")
search_job_note :: #force_inline proc "contextless" (event: Search_Job_Event) {
	when ODIN_TEST {
		search_job_events[event] += 1
	}
}

search_threads_install :: proc() {
	if compute_threads > 0 || ODIN_DEBUG {
		intrinsics.volatile_store(&fi.write_hook, search_write_hook)
	}
}

search_write_hook :: proc(ix: ^fi.Index) {
	if vset_role != .Coordinator {
		if refusal := search_foreign_refusal(); refusal != "" {
			store_fatal(refusal)
		}
		return
	}
	if search_reading == 0 {
		return
	}
	search_quiesce(ix)
}

search_foreign_refusal :: proc "contextless" () -> string {
	if vset_role == .Worker {
		return "a search index write ran on a compute worker"
	}
	if intrinsics.atomic_load_explicit(&search_reading, .Acquire) != 0 {
		return "a search index was changed off the coordinator while a search read one"
	}
	return ""
}

@(private = "file")
search_pin :: proc(task: ^Search_Task) {
	task.reading = true
	intrinsics.atomic_add_explicit(&search_reading, 1, .Release)
}

search_pin_intact :: proc(task: ^Search_Task) -> bool {
	when ODIN_DEBUG {
		if task.reading {
			for part in task.plan.parts {
				if part.data.serial != part.serial || part.data.version != part.version {
					return false
				}
			}
		}
	}
	return true
}

@(private = "file")
search_unpin :: proc(task: ^Search_Task) {
	if !search_pin_intact(task) {
		store_fatal("a search index changed while a search read it")
	}
	task.reading = false
	intrinsics.atomic_sub_explicit(&search_reading, 1, .Release)
}

@(private = "file")
search_halt :: proc(task: ^Search_Task) {
	if cp.withdraw(&compute_pool, &task.job) {
		search_job_note(.Withdrawn)
	} else if cp.reading(&task.job) {
		cp.cancel(&task.job)
	}
}

search_settle :: proc(task: ^Search_Task) {
	if !task.reading {
		return
	}
	start := mono_now()
	if cp.reading(&task.job) {
		search_halt(task)
		if cp.reading(&task.job) {
			search_job_note(.Waited)
			cp.wait_done(&compute_pool, &task.job)
		}
	}
	search_unpin(task)
	compute_settle_ticks += mono_now() - start
}

@(private = "file")
search_job_reads :: proc(base: ^Compute_Task, ix: ^fi.Index) -> ^Search_Task {
	if base == nil || base.kind != .Search {
		return nil
	}
	task := cast(^Search_Task)base
	return task if task.reading && fi.view_includes(task.view.indexes, ix) else nil
}

search_quiesce :: proc(ix: ^fi.Index) {
	for base in compute_tasks {
		if task := search_job_reads(base, ix); task != nil && cp.reading(&task.job) {
			search_halt(task)
		}
	}
	for base in compute_tasks {
		if task := search_job_reads(base, ix); task != nil {
			search_settle(task)
		}
	}
}

search_threaded :: proc(
	$P: typeid,
	c: ^Conn,
	argv: [][]u8,
	prepare: proc(c: ^Conn, argv: [][]u8, p: ^P, plan: ^Search_Walk_Plan) -> bool,
	facts: proc(p: ^P) -> Search_Job_Facts,
	finish: proc(c: ^Conn, p: ^P, walker: ^Search_Walker),
	close: proc(p: ^P),
) -> bool {
	if published := search_commit_take(c); published != nil {
		again: P
		defer close(&again)
		plan: Search_Walk_Plan
		if prepare(c, argv, &again, &plan) {
			walker := Search_Walker{task = published, same = search_walk_inputs_same(&published.plan, &plan)}
			finish(c, &again, &walker)
		}
		return true
	}
	task := search_job_open(c, argv)
	if task == nil {
		return false
	}
	p: P
	ready := false
	{
		context.temp_allocator = cp.arena_allocator(&task.arena)
		p.allocator = context.temp_allocator
		ready = prepare(c, task.argv[len(task.argv) - len(argv):], &p, &task.plan)
	}
	if ready {
		known := facts(&p)
		route := search_route_of(c, known.view, known.scorer, search_route_clauses(known.view.view.indexes[0], known.parsed, known.filter, known.field))
		if search_job_admit(c, task, known.view, known.timeout_ms, route) {
			return true
		}
		finish(c, &p, nil)
	}
	close(&p)
	search_job_abandon(task)
	return true
}

search_job_open :: proc(c: ^Conn, argv: [][]u8) -> ^Search_Task {
	if c.compute != nil || c.kind != .Redis {
		return nil
	}
	reader := search_scope()
	index := search_find(string(argv[1]), reader)
	if index == nil || search_documents(index, reader) < SEARCH_THREAD_MIN_DOCUMENTS {
		return nil
	}
	original, recovered := argv, true
	if labels_on {
		original, recovered = vset_original_argv(argv)
	}
	if !recovered || !compute_admits(c) {
		return nil
	}
	total, sized := compute_pages(u128(size_of(Search_Task)) + vset_argv_bytes(original))
	if !sized {
		compute_fallbacks += 1
		return nil
	}
	block := mem_alloc(total)
	if block == nil {
		compute_fallbacks += 1
		return nil
	}
	region := block[:total]
	task := cast(^Search_Task)raw_data(region)
	task^ = Search_Task{}
	task.kind = .Search
	task.region = region
	task.dialects = index.dialects
	offset := size_of(Search_Task)
	task.argv = vset_copy_argv(region, &offset, original)
	return task
}

search_job_abandon :: proc(task: ^Search_Task) {
	cp.arena_destroy(&task.arena)
	region := task.region
	mem_free(raw_data(region))
}

@(private = "file")
search_job_vector :: proc "contextless" (walk: ^Search_Walk_Request) -> fi.Hybrid_Vector {
	vector := walk.vector
	vector.filter = walk.parsed
	return vector
}

@(private = "file")
search_job_options :: proc "contextless" (task: ^Search_Task, walk: ^Search_Walk_Request) -> (options: fi.Execute_Options, runs: bool) {
	options = walk.options
	options.view = &task.view
	if walk.optional {
		return options, false
	}
	if limit, limited := options.limit.?; limited && walk.screened {
		if limit > 0 && !options.ordered {
			return options, false
		}
		options.limit, options.ordered, options.order_ties = nil, false, false
	}
	return options, true
}

search_job_admit :: proc(c: ^Conn, task: ^Search_Task, view: ^Search_Query_View, timeout_ms: Maybe(i64), route: Search_Route) -> bool {
	if route != .Eligible {
		return false
	}
	task.memos = make([]Search_Memo, len(task.plan.walks), cp.arena_allocator(&task.arena))
	task.keys = view.state.keys
	task.view = {indexes = view.view.indexes, ctx = task, timed_out = search_job_sampled, timed_out_now = search_job_reached, screened = view.view.screened}
	if task.keys != nil {
		task.view.accept = search_job_accept
	}
	task.timeout = u64(timeout_ms.? or_else ft_config_numbers[.Timeout])
	task.plan.index.dialects = task.dialects
	bytes := u128(len(task.region)) + u128(task.arena.held) + SEARCH_JOB_SLACK
	most: u128
	for &walk in task.plan.walks {
		options, runs := search_job_options(task, &walk)
		if !runs {
			continue
		}
		data := task.plan.parts[walk.ordinal].data
		kept, working: u128
		if walk.kind == .Vector {
			vector := search_job_vector(&walk)
			kept, working = fi.vector_branch_bytes(data, &vector, &options)
		} else {
			search_walk_aim(&walk)
			kept, working = fi.execute_bytes(data, walk.parsed, &options)
		}
		bytes += kept
		most = max(most, working)
	}
	reserved, pooled := compute_route(bytes + most)
	compute_bind(c, task)
	if pooled {
		task.reserved = reserved
		task.arena.limit = reserved - len(task.region)
		task.job.procedure = search_worker
		task.job.data = task
		search_pin(task)
		if !task.arena.spent && cp.submit(&compute_pool, &task.job) {
			compute_admitted(c, task)
			return true
		}
		search_unpin(task)
		task.reserved = 0
		compute_fallbacks += 1
	}
	cp.arena_destroy(&task.arena)
	task.plan = {}
	task.memos = nil
	task.keys = nil
	task.view = {}
	compute_coordinate(c, task)
	return true
}

search_worker :: proc "contextless" (job: ^cp.Job) {
	context = runtime.default_context()
	task := cast(^Search_Task)job.data
	context.allocator = cp.arena_allocator(&task.arena)
	context.temp_allocator = context.allocator
	when ODIN_TEST {
		search_walk_work_take()
	}
	if task.timeout > 0 {
		start := mono_posix_ns()
		task.deadline = start + min(task.timeout, (max(u64) - start) / 1_000_000) * 1_000_000
	}
	for &walk, at in task.plan.walks {
		if task.arena.spent || cp.cancelled(job) {
			break
		}
		options, runs := search_job_options(task, &walk)
		if !runs {
			continue
		}
		memo := &task.memos[at]
		search_job_walk(task, &walk, &options, memo)
		if memo.problem != .None {
			break
		}
	}
	when ODIN_TEST {
		search_job_work[task.slot] = search_walk_work_take()
	}
}

@(private = "file")
search_job_walk :: proc(task: ^Search_Task, walk: ^Search_Walk_Request, options: ^fi.Execute_Options, memo: ^Search_Memo) {
	data := task.plan.parts[walk.ordinal].data
	if walk.kind == .Vector {
		vector := search_job_vector(walk)
		memo.vectors = make([dynamic]fi.Vector_Hit, context.allocator)
		memo.problem, memo.query_error = fi.vector_branch(data, &vector, options, &memo.vectors)
	} else {
		search_walk_aim(walk)
		memo.result, memo.problem, memo.query_error = fi.execute(data, walk.parsed, options^)
		if memo.problem == .None {
			fi.result_settle(&memo.result)
		}
	}
	if memo.problem == .None && task.deadline != 0 && mono_posix_ns() >= task.deadline {
		memo.problem = .Timeout
	}
	memo.ready = memo.problem != .Out_Of_Memory && !task.arena.spent && !cp.cancelled(&task.job)
}

search_job_accept :: proc(ctx: rawptr, data: ^fi.Index, id: u32, key: string) -> bool {
	task := cast(^Search_Task)ctx
	return task.keys[key]
}

search_job_reached :: proc(ctx: rawptr) -> bool {
	task := cast(^Search_Task)ctx
	if task.expired || task.arena.spent || cp.cancelled(&task.job) {
		task.expired = true
		return true
	}
	if task.deadline == 0 {
		return false
	}
	search_work_note(.Clock_Reads)
	task.expired = mono_posix_ns() >= task.deadline
	return task.expired
}

search_job_sampled :: proc(ctx: rawptr) -> bool {
	task := cast(^Search_Task)ctx
	if task.deadline != 0 {
		search_work_note(.Deadline_Checks)
	}
	when SEARCH_GATED {
		if search_gate_hold(task) {
			return search_job_reached(ctx)
		}
	}
	if task.expired || task.arena.spent {
		return true
	}
	due := task.checks % SEARCH_DEADLINE_STRIDE == 0
	task.checks += 1
	if due || search_order_whole() {
		return search_job_reached(ctx)
	}
	return false
}

@(private = "file")
search_job_credit :: proc "contextless" (task: ^Search_Task) -> u64 {
	return task.own + compute_worker_ticks(task)
}

search_job_ns :: proc "contextless" (walker: ^Search_Walker) -> u64 {
	if walker == nil || walker.task == nil || !walker.task.taken {
		return 0
	}
	return u64(u128(search_job_credit(walker.task)) * 1000 / u128(mono_ticks_per_us))
}

search_commit :: proc(c: ^Conn, base: ^Compute_Task) {
	task := cast(^Search_Task)base
	search_settle(task)
	saved := search_commit_task
	search_commit_task = task
	compute_rerun(c, base)
	search_commit_task = saved
	if task.taken {
		compute_settle_ticks += search_job_credit(task)
	}
	if task.missed {
		compute_redone += 1
	}
}

search_commit_take :: proc(c: ^Conn) -> ^Search_Task {
	task := search_commit_task
	if task == nil || task.client_id != c.id {
		return nil
	}
	search_commit_task = nil
	if labels_on && access_resume_capture() != task.scope {
		task.missed = len(task.memos) > 0
		task.memos = nil
		return task
	}
	task.taken = true
	compute_settle_ticks -= search_job_credit(task)
	return task
}

search_task_release :: proc(base: ^Compute_Task) {
	task := cast(^Search_Task)base
	search_settle(task)
	cp.arena_destroy(&task.arena)
}

search_walker_spend :: proc "contextless" (walker: ^Search_Walker) {
	if !labels_on || walker == nil || walker.task == nil {
		return
	}
	walker.next = len(walker.task.memos)
	walker.task.missed = walker.task.missed || walker.next > 0
}

search_memo_find :: proc(walker: ^Search_Walker, walk: ^Search_Walk_Request) -> ^Search_Memo {
	task := walker.task
	if walk.kind == .Highlight || walker.next >= len(task.memos) {
		return nil
	}
	planned := &task.plan.walks[walker.next]
	memo := &task.memos[walker.next]
	walker.next += 1
	if _, runs := search_job_options(task, planned); !runs {
		return nil
	}
	search_walk_aim(planned)
	if !memo.ready || !walker.same || !search_walk_same(planned, walk) || !search_walk_same_parsed(planned.parsed, walk.parsed) {
		task.missed = true
		search_job_note(.Missed)
		return nil
	}
	memo.ready = false
	search_job_note(.Answered)
	when ODIN_TEST {
		search_walk_work_carry(search_job_work[task.slot])
		search_job_work[task.slot] = {}
	}
	return memo
}

@(private = "file")
search_memo_screen :: proc(hits: ^[dynamic]$T, data: ^fi.Index, options: ^fi.Execute_Options, problem: fi.Error) -> fi.Error {
	all := hits[:]
	kept := 0
	defer resize(hits, kept)
	if problem != .None {
		return problem
	}
	for hit in all {
		if fi.execution_timed_out(options) {
			kept = 0
			return .Timeout
		}
		if fi.execution_accepts(data, options, hit.doc, dt.get(&data.docs, hit.doc)) {
			all[kept] = hit
			kept += 1
		}
	}
	return .None
}

search_memo_take :: proc(memo: ^Search_Memo, data: ^fi.Index, parsed: ^fq.Parsed, options: fi.Execute_Options) -> (fi.Result, fi.Error, fq.Error) {
	memo.result.arena = {}
	if options.view.screened {
		opts := options
		memo.problem = search_memo_screen(&memo.result.hits, data, &opts, memo.problem)
		memo.result.total = len(memo.result.hits)
		if limit, limited := opts.limit.?; limited && limit == 0 {
			clear(&memo.result.hits)
		} else if memo.problem == .None {
			memo.problem = fi.order_hits(data, parsed, &opts, &memo.result, context.temp_allocator)
		}
	}
	when SEARCH_JOB_AUDIT {
		again: Search_Memo
		again.result, again.problem, again.query_error = fi.execute(data, parsed, options)
		search_memo_audit(memo, &again, options.view.screened)
		fi.result_destroy(&again.result)
	}
	return memo.result, memo.problem, memo.query_error
}

search_memo_take_vector :: proc(memo: ^Search_Memo, data: ^fi.Index, vector: ^fi.Hybrid_Vector, options: ^fi.Execute_Options, out: ^[dynamic]fi.Vector_Hit) -> (fi.Error, fq.Error) {
	if options.view.screened {
		memo.problem = search_memo_screen(&memo.vectors, data, options, memo.problem)
	}
	when SEARCH_JOB_AUDIT {
		again: Search_Memo
		again.vectors = make([dynamic]fi.Vector_Hit, context.temp_allocator)
		again.problem, again.query_error = fi.vector_branch(data, vector, options, &again.vectors)
		search_memo_audit(memo, &again, options.view.screened)
	}
	if _, err := append(out, ..memo.vectors[:]); err != nil {
		return .Out_Of_Memory, {}
	}
	return memo.problem, memo.query_error
}

@(private = "file")
search_memo_audit :: proc(memo, again: ^Search_Memo, screened: bool) {
	if memo.problem != .Timeout && again.problem != .Timeout && !search_memo_same(memo, again, screened) {
		store_fatal("search job audit: a worker and the coordinator disagree about a walk")
	}
}

search_memo_same :: proc(a, b: ^Search_Memo, screened := false) -> bool {
	if a.problem != b.problem || a.query_error != b.query_error || !search_memo_same_vectors(a.vectors[:], b.vectors[:]) {
		return false
	}
	x, y := &a.result, &b.result
	if x.total != y.total || x.truncated != y.truncated || x.ordered != y.ordered || len(x.hits) != len(y.hits) {
		return false
	}
	if screened {
		return len(x.hits) == 0 || search_memo_same_shown(x, y)
	}
	if x.knn != y.knn || x.knn_field != y.knn_field || x.knn_alias != y.knn_alias {
		return false
	}
	if len(x.yields) != len(y.yields) || len(x.matches) != len(y.matches) || len(x.explanations) != len(y.explanations) {
		return false
	}
	for hit, i in x.hits {
		other := y.hits[i]
		if hit.doc != other.doc || transmute(u64)hit.score != transmute(u64)other.score || transmute(u64)hit.distance != transmute(u64)other.distance {
			return false
		}
	}
	for yield, i in x.yields {
		other := y.yields[i]
		if yield.alias != other.alias || yield.field != other.field || !search_memo_same_vectors(yield.hits, other.hits) {
			return false
		}
	}
	for id, words in x.matches {
		others, found := y.matches[id]
		if !found || !search_memo_same_words(words, others) {
			return false
		}
	}
	for id, explanation in x.explanations {
		other, found := y.explanations[id]
		if !found || !search_memo_same_explanation(explanation, other) {
			return false
		}
	}
	return true
}

@(private = "file")
search_memo_same_shown :: proc(x, y: ^fi.Result) -> bool {
	if x.knn != y.knn || x.knn_field != y.knn_field || x.knn_alias != y.knn_alias || len(x.yields) != len(y.yields) {
		return false
	}
	for hit, i in x.hits {
		other := y.hits[i]
		if hit.doc != other.doc || transmute(u64)hit.score != transmute(u64)other.score || transmute(u64)hit.distance != transmute(u64)other.distance {
			return false
		}
		for yield, k in x.yields {
			value, known := search_yield_value(yield.hits, hit.doc)
			again, found := search_yield_value(y.yields[k].hits, hit.doc)
			if yield.alias != y.yields[k].alias || known != found || transmute(u64)value != transmute(u64)again {
				return false
			}
		}
		if !search_memo_same_words(x.matches[hit.doc], y.matches[hit.doc]) || !search_memo_same_explanation(x.explanations[hit.doc], y.explanations[hit.doc]) {
			return false
		}
	}
	return true
}

@(private = "file")
search_memo_same_words :: proc "contextless" (a, b: []string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for word, i in a {
		if word != b[i] {
			return false
		}
	}
	return true
}

@(private = "file")
search_memo_same_vectors :: proc "contextless" (a, b: []fi.Vector_Hit) -> bool {
	if len(a) != len(b) {
		return false
	}
	for hit, i in a {
		if hit.doc != b[i].doc || transmute(u64)hit.distance != transmute(u64)b[i].distance {
			return false
		}
	}
	return true
}

@(private = "file")
search_memo_same_explanation :: proc(a, b: retrieve.Explanation) -> bool {
	if a.text != b.text || len(a.children) != len(b.children) {
		return false
	}
	for child, i in a.children {
		if !search_memo_same_explanation(child, b.children[i]) {
			return false
		}
	}
	return true
}
