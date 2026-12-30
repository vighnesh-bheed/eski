package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import "core:thread"
import cp "compute"
import fi "ftindex"
import fq "ftquery"
import ow "owner"

@(private = "file")
JOB_DOCUMENTS :: SEARCH_THREAD_MIN_DOCUMENTS + 32

@(private = "file")
JOB_GATE_SAMPLE :: 20

@(private = "file")
job_words := [?]string{"alpha", "alpha beta", "beta gamma", "gamma alpha delta"}

@(private = "file")
job_query := [?]string{"FT.SEARCH", "job", "alpha", "WITHSCORES", "LIMIT", "0", "10", "TIMEOUT", "0"}

@(private = "file")
Job_Side :: enum {
	Asker,
	Holder,
	Other,
}

@(private = "file")
Job_Stage :: enum {
	Queued,
	Running,
	Finished,
}

@(private = "file")
Job_Change :: enum {
	Write,
	Removal,
	Flush,
	Drop,
	Recreation,
	Schema,
	Expiry,
	Configuration,
	Alias,
}

@(private = "file")
Job_Counts :: struct {
	submitted: i64,
	completed: i64,
	cancelled: i64,
	redone:    i64,
	fallbacks: i64,
	withdrawn: i64,
	waited:    i64,
	answered:  i64,
	missed:    i64,
	calls:     i64,
}

@(private = "file")
Job_Kept :: struct {
	conns:     [dynamic]^Conn,
	count:     int,
	now:       i64,
	threads:   i64,
	memory:    i64,
	role:      Vset_Role,
	hook:      fi.Write_Hook,
	stats:     ^Cmd_Hot,
	histogram: bool,
}

@(private = "file")
Job_Test :: struct {
	conns:  [Job_Side]^Conn,
	peers:  [Job_Side]linux.Fd,
	gate:   Search_Gate,
	hot:    Cmd_Hot,
	counts: Job_Counts,
	kept:   Job_Kept,
}

@(private = "file")
Job_Trace :: struct {
	want:      string,
	got:       string,
	direct:    Search_Walk_Work,
	worker:    Search_Walk_Work,
	published: Search_Walk_Work,
}

@(private = "file")
Job_Probe :: struct {
	job:      cp.Job,
	used:     uint,
	capacity: uint,
}

search_test_publish :: proc(c: ^Conn) -> string {
	task := c.compute
	for queued, i in compute_ready {
		if queued == task {
			ordered_remove(&compute_ready, i)
			break
		}
	}
	slot := lookup_entry(task.argv[0])
	kept_stats, kept_histogram, kept_current := slot.stats, cfg.latency_tracking, stat_cur
	hot: Cmd_Hot
	hot.name = "ft.search"
	hot.flags = {.Skip_Slowlog}
	slot.stats = &hot
	cfg.latency_tracking = false
	c.compute = nil
	c.wlen, c.wpos = 0, 0
	search_commit(c, task)
	compute_release(task)
	slot.stats, cfg.latency_tracking, stat_cur = kept_stats, kept_histogram, kept_current
	return strings.clone(string(c.wbuf[:c.wlen]), context.temp_allocator)
}

@(private = "file")
job_vector :: proc(i: int) -> string {
	v := [4]f32{f32(i % 7) / 7, f32(i % 5) / 5, f32(i % 3) / 3, f32(i % 11) / 11}
	return strings.clone(string(([^]u8)(&v)[:16]), context.temp_allocator)
}

@(private = "file")
job_run :: proc(j: ^Job_Test, args: ..string) -> string {
	c := j.conns[.Other]
	cmd := lookup_command(transmute([]u8)args[0])
	if cmd == nil {
		return "-no such command\r\n"
	}
	db_cur = c.db
	return strings.clone(set_test_call(c, cmd.handler, args), context.temp_allocator)
}

@(private = "file")
job_inline :: proc(j: ^Job_Test, args: []string) -> string {
	threads := compute_threads
	compute_threads = 0
	j.conns[.Other].resp = j.conns[.Asker].resp
	reply := job_run(j, ..args)
	j.conns[.Other].resp = 2
	compute_threads = threads
	return reply
}

@(private = "file")
job_connect :: proc(j: ^Job_Test, side: Job_Side) -> bool {
	pair: [2]linux.Fd
	if linux.pipe2(&pair, {.NONBLOCK, .CLOEXEC}) != .NONE {
		return false
	}
	c := conn_allocate(pair[1], .Redis)
	c.authed, c.ever_authed = true, true
	c.mbulk_max = MBULK_MAX
	if int(c.fd) >= len(srv.conns) {
		resize(&srv.conns, int(c.fd) + 1)
	}
	srv.conns[c.fd] = c
	srv.nconns += 1
	j.conns[side], j.peers[side] = c, pair[0]
	return true
}

@(private = "file")
job_create :: proc(t: ^testing.T, j: ^Job_Test) {
	testing.expect_value(t, job_run(j, "FT.CREATE", "job", "PREFIX", "1", "job:", "SCHEMA", "t", "TEXT", "g", "TAG", "n", "NUMERIC", "SORTABLE", "flat", "VECTOR", "FLAT", "6", "TYPE", "FLOAT32", "DIM", "4", "DISTANCE_METRIC", "L2", "graph", "VECTOR", "HNSW", "6", "TYPE", "FLOAT32", "DIM", "4", "DISTANCE_METRIC", "L2"), "+OK\r\n")
}

@(private = "file")
job_counts :: proc(j: ^Job_Test) -> Job_Counts {
	return {
		submitted = compute_submitted,
		completed = compute_completed,
		cancelled = compute_cancelled,
		redone    = compute_redone,
		fallbacks = compute_fallbacks,
		withdrawn = i64(search_job_events[.Withdrawn]),
		waited    = i64(search_job_events[.Waited]),
		answered  = i64(search_job_events[.Answered]),
		missed    = i64(search_job_events[.Missed]),
		calls     = j.hot.calls,
	}
}

@(private = "file")
job_open :: proc(t: ^testing.T, j: ^Job_Test, documents := JOB_DOCUMENTS) -> bool {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	slot := lookup_entry(transmute([]u8)string("FT.SEARCH"))
	j.kept = {srv.conns, srv.nconns, srv.now_ms, compute_threads, compute_max_memory, vset_role, fi.write_hook, slot.stats, cfg.latency_tracking}
	srv.conns = make([dynamic]^Conn, 64)
	srv.nconns = 0
	srv.now_ms = 1_800_000_000_000
	compute_threads = 1
	vset_role = .Coordinator
	fi.write_hook = search_write_hook
	cfg.latency_tracking = false
	j.hot.name = "ft.search"
	j.hot.flags = {.Skip_Slowlog}
	slot.stats = &j.hot
	for side in Job_Side {
		if !testing.expect(t, job_connect(j, side), "no pipe for a connection") {
			return false
		}
	}
	job_create(t, j)
	testing.expect_value(t, job_run(j, "FT.CREATE", "hold", "PREFIX", "1", "hold:", "SCHEMA", "t", "TEXT"), "+OK\r\n")
	for i in 0 ..< documents {
		blob := job_vector(i)
		job_run(j, "HSET", fmt.tprintf("job:%d", i), "t", job_words[i % len(job_words)], "g", fmt.tprintf("t%d", i % 4), "n", fmt.tprintf("%d", i % 50), "extra", "alpha" if i % 16 == 2 else "none", "flat", blob, "graph", blob)
	}
	for i in 0 ..< SEARCH_THREAD_MIN_DOCUMENTS {
		job_run(j, "HSET", fmt.tprintf("hold:%d", i), "t", job_words[i % len(job_words)])
	}
	j.counts = job_counts(j)
	return testing.expect(t, cp.init(&compute_pool, 1, vset_worker_enter, vset_worker_leave), "the pool did not start")
}

@(private = "file")
job_close :: proc(j: ^Job_Test) {
	job_release(j)
	compute_threads = 1
	compute_shutdown()
	intrinsics.atomic_store_explicit(&search_gate, nil, .Release)
	compute_pool = {}
	if j.conns[.Other] != nil {
		job_run(j, "FT.DROPINDEX", "job")
		job_run(j, "FT.DROPINDEX", "hold")
	}
	ft_cursor_shutdown()
	db_cur = &dbs[0]
	db_flush_all()
	for side in Job_Side {
		if j.conns[side] != nil {
			conn_close(j.conns[side])
			linux.close(j.peers[side])
		}
	}
	delete(srv.conns)
	slot := lookup_entry(transmute([]u8)string("FT.SEARCH"))
	slot.stats = j.kept.stats
	stat_cur = nil
	srv.conns, srv.nconns, srv.now_ms = j.kept.conns, j.kept.count, j.kept.now
	compute_threads, compute_max_memory = j.kept.threads, j.kept.memory
	vset_role, fi.write_hook, cfg.latency_tracking = j.kept.role, j.kept.hook, j.kept.histogram
	stats_reset()
}

@(private = "file")
job_send :: proc(j: ^Job_Test, side: Job_Side, args: []string) {
	pass: cp.Arena
	defer cp.arena_destroy(&pass)
	context.temp_allocator = cp.arena_allocator(&pass)
	argv := make([][]u8, len(args), context.temp_allocator)
	for arg, i in args {
		argv[i] = transmute([]u8)strings.clone(arg, context.temp_allocator)
	}
	execute_guarded(j.conns[side], argv)
	for arg in argv {
		for &b in arg {
			b = 0xAA
		}
	}
}

@(private = "file")
job_task :: proc(j: ^Job_Test, side := Job_Side.Asker) -> ^Search_Task {
	return cast(^Search_Task)j.conns[side].compute
}

@(private = "file")
job_state :: proc(task: ^Search_Task) -> cp.Job_State {
	return intrinsics.atomic_load_explicit(&task.job.state, .Acquire)
}

@(private = "file")
job_gate :: proc(j: ^Job_Test, at: int) {
	j.gate = {at = at}
	intrinsics.atomic_store_explicit(&search_gate, &j.gate, .Release)
}

@(private = "file")
job_release :: proc(j: ^Job_Test) {
	intrinsics.atomic_store_explicit(&j.gate.release, 1, .Release)
}

@(private = "file")
job_held :: proc(j: ^Job_Test, task: ^Search_Task) -> bool {
	if task == nil {
		return false
	}
	for intrinsics.atomic_load_explicit(&j.gate.entered, .Acquire) == 0 && cp.reading(&task.job) {
		thread.yield()
	}
	return intrinsics.atomic_load_explicit(&j.gate.entered, .Acquire) == 1 && intrinsics.atomic_load_explicit(&j.gate.release, .Acquire) == 0 && job_state(task) == .Running
}

@(private = "file")
job_heard :: proc(peer: linux.Fd) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	buffer: [4096]u8
	for {
		n, problem := linux.read(peer, buffer[:])
		if problem == .EINTR {
			continue
		}
		if problem != .NONE || n <= 0 {
			break
		}
		append(&out, ..buffer[:n])
	}
	return string(out[:])
}

@(private = "file")
job_answer :: proc(j: ^Job_Test, side := Job_Side.Asker) -> string {
	c := j.conns[side]
	for c.compute != nil {
		compute_tick()
		thread.yield()
	}
	conn_flush(c)
	return job_heard(j.peers[side])
}

@(private = "file")
job_waited :: proc(j: ^Job_Test) -> i64 {
	return clamp(job_counts(j).waited - j.counts.waited, 0, 1)
}

job_expect :: proc(t: ^testing.T, j: ^Job_Test, name: string, want: Job_Counts, loc := #caller_location) {
	now := job_counts(j)
	moved := transmute(Job_Counts)(transmute([10]i64)now - transmute([10]i64)j.counts)
	testing.expectf(t, moved == want, "%s: the counters moved by %v, expected %v", name, moved, want, loc = loc)
	testing.expectf(t, compute_pending == 0 && compute_reserved == 0 && compute_estimated == 0 && compute_coordinated == 0 && compute_coordinated_bytes == 0 && len(compute_ready) == 0, "%s: a job was left behind", name, loc = loc)
	testing.expectf(t, search_reading == 0 && search_commit_task == nil, "%s: %d pins were left behind", name, search_reading, loc = loc)
	j.counts = now
}

@(private = "file")
job_start :: proc(t: ^testing.T, j: ^Job_Test, stage: Job_Stage, args: []string) -> ^Search_Task {
	if stage == .Queued {
		job_gate(j, 1)
		job_send(j, .Holder, {"FT.SEARCH", "hold", "alpha", "LIMIT", "0", "3", "TIMEOUT", "0"})
		testing.expect(t, job_held(j, job_task(j, .Holder)), "the worker did not stop in the other query")
	}
	if stage == .Running {
		job_gate(j, JOB_GATE_SAMPLE)
	}
	job_send(j, .Asker, args)
	task := job_task(j)
	if task == nil || task.coordinated {
		testing.expectf(t, false, "%v did not reach the pool", args)
		return nil
	}
	switch stage {
	case .Queued:
		testing.expect(t, job_state(task) == .Queued, "the query is not waiting behind the other one")
	case .Running:
		testing.expect(t, job_held(j, task), "the worker did not stop in the middle of the query")
	case .Finished:
		cp.wait_done(&compute_pool, &task.job)
	}
	return task
}

@(private = "file")
job_change :: proc(t: ^testing.T, j: ^Job_Test, change: Job_Change) {
	switch change {
	case .Write:
		testing.expect_value(t, job_run(j, "HSET", "job:2", "t", "alpha alpha alpha"), ":0\r\n")
	case .Removal:
		testing.expect_value(t, job_run(j, "DEL", "job:1"), ":1\r\n")
	case .Flush:
		db_flush_all()
	case .Drop:
		testing.expect_value(t, job_run(j, "FT.DROPINDEX", "job"), "+OK\r\n")
	case .Recreation:
		testing.expect_value(t, job_run(j, "FT.DROPINDEX", "job"), "+OK\r\n")
		job_create(t, j)
	case .Schema:
		testing.expect_value(t, job_run(j, "FT.ALTER", "job", "SCHEMA", "ADD", "extra", "TEXT"), "+OK\r\n")
	case .Expiry:
		srv.now_ms += 6000
	case .Configuration:
		testing.expect_value(t, job_run(j, "FT.CONFIG", "SET", "TIMEOUT", fmt.tprintf("%d", ft_config_numbers[.Timeout])), "+OK\r\n")
	case .Alias:
		testing.expect_value(t, job_run(j, "FT.ALIASUPDATE", "al", "hold"), "+OK\r\n")
	}
}

@(private = "file")
job_follow_one :: proc(t: ^testing.T, j: ^Job_Test, stage: Job_Stage, change: Job_Change) {
	name := fmt.tprintf("%v while %v", change, stage)
	query := job_query
	if change == .Alias {
		query[1] = "al"
	}
	testing.expect_value(t, job_run(j, "FT.ALIASADD", "al", "job"), "+OK\r\n")
	testing.expect_value(t, job_run(j, "PEXPIRE", "job:5", "5000"), ":1\r\n")
	before := job_inline(j, query[:])
	task := job_start(t, j, stage, query[:])
	if task == nil {
		return
	}
	job_change(t, j, change)
	touched := change != .Expiry && change != .Configuration && change != .Alias
	testing.expectf(t, task.reading == !touched, "%s: the job reads its partition: %v", name, task.reading)
	testing.expectf(t, !touched || !cp.reading(&task.job), "%s: the change did not wait for the worker", name)
	if stage == .Queued && touched {
		testing.expectf(t, task.checks == 0 && !task.expired, "%s: a withdrawn query ran", name)
		compute_tick()
		testing.expectf(t, j.conns[.Asker].compute == nil && job_held(j, job_task(j, .Holder)), "%s: the withdrawn query waited for the other one", name)
	}
	want := job_inline(j, query[:])
	if change != .Recreation && change != .Configuration {
		testing.expectf(t, want != before, "%s: the change does not show in the reply", name)
	}
	job_release(j)
	got := job_answer(j)
	testing.expectf(t, got == want, "%s\ninline: %q\npublished: %q", name, want, got)
	expected := Job_Counts{submitted = 1, completed = 1, calls = 1}
	if change != .Drop {
		expected.missed, expected.redone = 1, 1
	}
	if touched && stage == .Queued {
		expected.withdrawn = 1
	}
	if touched && stage == .Running {
		expected.waited = job_waited(j)
	}
	if stage == .Queued {
		job_answer(j, .Holder)
		expected.submitted, expected.completed, expected.calls = 2, 2, 2
		if change == .Configuration {
			expected.missed, expected.redone = 2, 2
		} else {
			expected.answered = 1
		}
	}
	job_expect(t, j, name, expected)
}

@(private = "file")
job_follow :: proc(t: ^testing.T, stages: bit_set[Job_Stage], changes: bit_set[Job_Change]) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for stage in stages {
		for change in changes {
			j: Job_Test
			if job_open(t, &j) {
				job_follow_one(t, &j, stage, change)
			}
			job_close(&j)
		}
	}
}

@(private = "file")
job_data :: proc() -> ^fi.Index {
	index := search_find("job", ow.SHARED_BOTTOM)
	part := index.partitions[ow.SHARED_BOTTOM]
	return &part.data
}

@(private = "file")
job_forms :: proc() -> [][]string {
	q := job_vector(3)
	forms := [][]string{
		{"FT.SEARCH", "job", "alpha", "WITHSCORES"},
		{"FT.SEARCH", "job", "@g:{t1}", "SORTBY", "n", "DESC", "LIMIT", "2", "5"},
		{"FT.SEARCH", "job", "@n:[10 30]", "SORTBY", "n", "ASC", "WITHSORTKEYS", "NOCONTENT", "LIMIT", "0", "20"},
		{"FT.SEARCH", "job", "*", "LIMIT", "0", "0"},
		{"FT.SEARCH", "job", "al* | %betta%", "NOCONTENT", "LIMIT", "0", "40"},
		{"FT.SEARCH", "job", "alpha -delta", "WITHSCORES", "EXPLAINSCORE", "LIMIT", "0", "4"},
		{"FT.SEARCH", "job", "beta", "INKEYS", "3", "job:1", "job:2", "job:5"},
		{"FT.SEARCH", "job", "gamma", "HIGHLIGHT", "FIELDS", "1", "t", "DIALECT", "4", "LIMIT", "0", "3"},
		{"FT.SEARCH", "job", "*=>[KNN 3 @flat $q AS d]", "PARAMS", "2", "q", q, "SORTBY", "d", "DIALECT", "2"},
		{"FT.SEARCH", "job", "(@g:{t2})=>[KNN 4 @graph $q AS d]", "PARAMS", "2", "q", q, "SORTBY", "d", "DIALECT", "2"},
		{"FT.SEARCH", "job", "@flat:[VECTOR_RANGE 0.5 $q]=>{$YIELD_DISTANCE_AS: r}", "PARAMS", "2", "q", q, "SORTBY", "r", "DIALECT", "2"},
		{"FT.SEARCH", "job", "@graph:[VECTOR_RANGE 0.5 $q]", "PARAMS", "2", "q", q, "NOCONTENT", "DIALECT", "2"},
	}
	out := make([][]string, len(forms), context.temp_allocator)
	for form, i in forms {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, ..form)
		append(&args, "TIMEOUT", "100000")
		out[i] = args[:]
	}
	return out
}

@(private = "file")
job_trace :: proc(t: ^testing.T, j: ^Job_Test, form: []string) -> (trace: Job_Trace) {
	search_walk_work_take()
	trace.want = job_inline(j, form)
	trace.direct = search_walk_work_take()
	task := job_start(t, j, .Finished, form)
	admitted := search_walk_work_take()
	testing.expectf(t, admitted.walk == fi.Walk_Work{}, "%v walked an index at admission: %v", form, admitted.walk)
	if task != nil {
		trace.worker = search_job_work[task.slot]
	}
	trace.got = job_answer(j)
	trace.published = search_walk_work_take()
	return
}

@(private = "file")
job_owns :: proc(task: ^Search_Task, memory: rawptr) -> bool {
	at := uintptr(memory)
	for block := task.arena.blocks; block != nil; block = block.next {
		if at >= uintptr(block.base) && at < uintptr(block.base) + uintptr(block.size) {
			return true
		}
	}
	return memory == nil
}

@(private = "file")
job_probe_work :: proc "contextless" (job: ^cp.Job) {
	probe := (^Job_Probe)(job.data)
	probe.used = runtime.global_default_temp_allocator_data.arena.total_used
	probe.capacity = runtime.global_default_temp_allocator_data.arena.total_capacity
}

@(private = "file")
job_probe :: proc(t: ^testing.T) -> (used, capacity: uint) {
	probe: Job_Probe
	probe.job = {procedure = job_probe_work, data = &probe}
	testing.expect(t, cp.submit(&compute_pool, &probe.job))
	cp.wait_done(&compute_pool, &probe.job)
	testing.expect(t, cp.poll(&compute_pool) == &probe.job)
	return probe.used, probe.capacity
}

@(test)
a_get_completes_while_a_worker_is_held_mid_query :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j, 512) {
		return
	}
	want := job_inline(&j, job_query[:])
	task := job_start(t, &j, .Running, job_query[:])
	if task == nil {
		return
	}
	testing.expect(t, compute_pending == 1 && compute_reserved == task.reserved && task.reserved > 0 && search_reading == 1)
	testing.expect_value(t, job_run(&j, "SET", "apart", "value"), "+OK\r\n")
	testing.expect_value(t, job_run(&j, "GET", "apart"), "$5\r\nvalue\r\n")
	testing.expect_value(t, job_run(&j, "HSET", "hold:1", "t", "gamma"), ":0\r\n")
	compute_tick()
	testing.expect(t, job_held(&j, task) && job_task(&j) == task, "the worker left the query before it was released")
	testing.expect(t, j.conns[.Asker].wlen == 0 && len(job_heard(j.peers[.Asker])) == 0, "a query was answered before its walk ended")
	testing.expect_value(t, j.hot.calls, 0)
	job_release(&j)
	testing.expect_value(t, job_answer(&j), want)
	job_expect(t, &j, "held", {submitted = 1, completed = 1, answered = 1, calls = 1})
}

@(test)
a_writer_cancels_a_running_query_and_publication_recomputes :: proc(t: ^testing.T) {
	job_follow(t, {.Running}, {.Write, .Removal, .Flush})
}

@(test)
a_writer_withdraws_a_queued_query_without_running_it :: proc(t: ^testing.T) {
	job_follow(t, {.Queued}, {.Write, .Removal})
}

@(test)
a_finished_query_whose_partition_changed_is_recomputed :: proc(t: ^testing.T) {
	job_follow(t, {.Finished}, {.Write, .Removal, .Flush})
}

@(test)
a_dropped_index_answers_at_publication_like_an_inline_request :: proc(t: ^testing.T) {
	job_follow(t, {.Queued, .Running, .Finished}, {.Drop, .Recreation})
}

@(test)
an_altered_schema_is_recomputed :: proc(t: ^testing.T) {
	job_follow(t, {.Queued, .Running, .Finished}, {.Schema})
}

@(test)
a_change_outside_the_partition_cancels_nothing_and_is_recomputed :: proc(t: ^testing.T) {
	job_follow(t, {.Queued, .Running, .Finished}, {.Expiry, .Configuration, .Alias})
}

@(test)
an_unchanged_query_is_published_without_walking_again :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	for resp in ([]u8{2, 3}) {
		j.conns[.Asker].resp = resp
		for form in job_forms() {
			trace := job_trace(t, &j, form)
			testing.expectf(t, len(trace.got) > 0 && trace.got[0] != '-' && trace.got == trace.want, "RESP%d %v\ninline: %q\npublished: %q", resp, form, trace.want, trace.got)
			testing.expectf(t, form[3] == "HIGHLIGHT" || trace.published.walk == trace.worker.walk, "RESP%d %v walked again at publication: %v against %v", resp, form, trace.published.walk, trace.worker.walk)
			job_expect(t, &j, fmt.tprintf("RESP%d %v", resp, form), {submitted = 1, completed = 1, answered = 1, calls = 1})
		}
	}
}

@(test)
worker_and_inline_walks_do_the_same_work :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	for form in job_forms() {
		trace := job_trace(t, &j, form)
		testing.expectf(t, trace.published.walk == trace.direct.walk, "%v: the worker did %v, the inline walk %v", form, trace.published.walk, trace.direct.walk)
		threaded, direct := trace.published.search[.Deadline_Checks], trace.direct.search[.Deadline_Checks]
		testing.expectf(t, threaded == direct && trace.worker.search[.Deadline_Checks] > 0, "%v: %d deadline checks with a worker, %d inline", form, threaded, direct)
	}
}

@(test)
every_worker_allocation_comes_from_the_reserved_arena :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	used, capacity := job_probe(t)
	for form in job_forms() {
		charged := search_memory.bytes
		task := job_start(t, &j, .Finished, form)
		if task == nil {
			return
		}
		testing.expectf(t, search_memory.bytes == charged, "%v charged an index for a walk", form)
		testing.expectf(t, task.reserved == compute_reserved && task.arena.limit == task.reserved - len(task.region), "%v reserved %d bytes for an arena of %d", form, task.reserved, task.arena.limit)
		testing.expectf(t, !task.arena.spent && task.arena.held <= task.arena.limit, "%v held %d bytes of %d", form, task.arena.held, task.arena.limit)
		testing.expectf(t, job_owns(task, raw_data(task.memos)) && job_owns(task, raw_data(task.plan.walks)) && job_owns(task, raw_data(task.view.indexes)), "%v: the plan is not the job's own memory", form)
		for memo, i in task.memos {
			testing.expectf(t, memo.ready && job_owns(task, task.plan.walks[i].parsed), "%v: walk %d has no answer", form, i)
			testing.expectf(t, job_owns(task, raw_data(memo.result.hits)) && job_owns(task, raw_data(memo.result.yields)), "%v: a result is not the job's own memory", form)
		}
		job_answer(&j)
	}
	used_after, capacity_after := job_probe(t)
	testing.expectf(t, used_after == used && capacity_after == capacity, "a walk left %d bytes in the worker's own temporary memory", used_after - used)
}

@(test)
an_exhausted_arena_falls_back_to_the_inline_walk :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	want := job_inline(&j, job_query[:])
	task := job_start(t, &j, .Queued, job_query[:])
	if task == nil {
		return
	}
	task.arena.limit = 1
	job_release(&j)
	cp.wait_done(&compute_pool, &task.job)
	testing.expect(t, task.arena.spent && !task.memos[0].ready, "a walk over its reservation kept its result")
	testing.expect_value(t, job_answer(&j), want)
	job_answer(&j, .Holder)
	job_expect(t, &j, "exhausted", {submitted = 2, completed = 2, answered = 1, missed = 1, redone = 1, calls = 2})
}

@(test)
a_closed_connection_leaves_no_reply_no_pin_and_no_reservation :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for stage in Job_Stage {
		j: Job_Test
		if job_open(t, &j) && job_start(t, &j, stage, job_query[:]) != nil {
			peer := j.peers[.Asker]
			conn_close(j.conns[.Asker])
			j.conns[.Asker] = nil
			testing.expect(t, job_connect(&j, .Asker), "no pipe for the next connection")
			job_release(&j)
			for compute_pending > 0 {
				compute_tick()
				thread.yield()
			}
			testing.expectf(t, len(job_heard(peer)) == 0 && len(job_heard(j.peers[.Asker])) == 0 && j.conns[.Asker].wlen == 0, "%v: a closed connection was answered", stage)
			linux.close(peer)
			expected := Job_Counts{submitted = 1, cancelled = 1}
			if stage == .Queued {
				expected = {submitted = 2, cancelled = 1, completed = 1, answered = 1, calls = 1}
			}
			job_expect(t, &j, fmt.tprintf("closed while %v", stage), expected)
		}
		job_close(&j)
	}
}

@(test)
a_query_the_pool_cannot_take_is_answered_at_the_tick :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	want := job_inline(&j, job_query[:])
	kept_loading := pst.loading
	defer pst.loading = kept_loading
	for reason in ([]string{"a full pool", "a small budget", "a loading server", "a stopped pool"}) {
		switch reason {
		case "a full pool":
			compute_pending = cp.CAPACITY
		case "a small budget":
			compute_max_memory = 4096
		case "a loading server":
			pst.loading = true
		case "a stopped pool":
			cp.stop(&compute_pool)
		}
		search_walk_work_take()
		job_send(&j, .Asker, job_query[:])
		admitted := search_walk_work_take()
		compute_pending = 0
		compute_max_memory = j.kept.memory
		pst.loading = kept_loading
		task := job_task(&j)
		testing.expectf(t, task != nil && task.coordinated && compute_coordinated == 1 && compute_reserved == 0 && search_reading == 0, "%s did not leave the query to the coordinator", reason)
		testing.expectf(t, admitted.walk == fi.Walk_Work{} && j.conns[.Asker].wlen == 0, "%s: the query was walked or answered at admission", reason)
		got := job_answer(&j)
		testing.expectf(t, got == want, "%s\ninline: %q\npublished: %q", reason, want, got)
		job_expect(t, &j, reason, {submitted = 1, completed = 1, fallbacks = 1, calls = 1})
	}
}

@(test)
a_request_that_cannot_be_a_job_is_answered_at_once :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	testing.expect_value(t, job_run(&j, "PEXPIRE", "job:5", "5000"), ":1\r\n")
	forms := [][]string{
		{"FT.SEARCH", "missing", "alpha"},
		{"FT.SEARCH", "job", "(alpha"},
		{"FT.SEARCH", "job", "alpha", "LIMIT", "0"},
		{"FT.SEARCH", "job", "alpha", "SORTBY", "n", "ASC", "SORTBY", "n"},
		{"FT.SEARCH", "job", "alpha", "SCORER", "HAMMING", "WITHSCORES"},
		{"FT.SEARCH", "job", "alpha", "WITHSCORES", "LIMIT", "0", "100"},
	}
	for form, i in forms {
		if i == len(forms) - 1 {
			srv.now_ms += 6000
		}
		want := job_inline(&j, form)
		job_send(&j, .Asker, form)
		testing.expectf(t, job_task(&j) == nil, "%v became a job", form)
		got := job_answer(&j)
		testing.expectf(t, got == want, "%v\ninline: %q\nanswered: %q", form, want, got)
		job_expect(t, &j, fmt.tprintf("%v", form), {calls = 1})
	}
	testing.expect_value(t, search_route_last, Search_Route.Lapsed)
}

@(test)
compute_threads_zero_does_no_job_work :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	want := job_inline(&j, job_query[:])
	compute_threads = 0
	fi.write_hook = nil
	search_threads_install()
	testing.expect(t, (fi.write_hook == nil) != ODIN_DEBUG, "the write hook belongs to threads and debug builds")
	job_send(&j, .Asker, job_query[:])
	testing.expect(t, job_task(&j) == nil && search_route_last == .Disabled)
	testing.expect_value(t, job_answer(&j), want)
	job_expect(t, &j, "no threads", {calls = 1})
	compute_threads = 1
	search_threads_install()
	testing.expect(t, fi.write_hook != nil)
}

@(test)
the_fence_reaches_only_reading_jobs :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	testing.expect(t, search_foreign_refusal() == "")
	task := job_start(t, &j, .Running, job_query[:])
	if task == nil {
		return
	}
	testing.expect_value(t, job_run(&j, "HSET", "hold:3", "t", "gamma"), ":0\r\n")
	testing.expect(t, job_held(&j, task) && !cp.cancelled(&task.job) && task.reading, "a write to another index reached the query")
	testing.expect(t, search_foreign_refusal() != "", "a write off the coordinator was not refused during a walk")
	data := task.plan.walks[0].parts[0].data
	data.version += 1
	testing.expect(t, search_pin_intact(task) != ODIN_DEBUG, "a debug build did not see the partition change under a reader")
	data.version -= 1
	testing.expect(t, search_pin_intact(task))
	job_release(&j)
	cp.wait_done(&compute_pool, &task.job)
	testing.expect_value(t, job_run(&j, "HSET", "job:4", "t", "gamma"), ":0\r\n")
	testing.expect(t, !task.reading && search_reading == 0)
	testing.expect_value(t, job_answer(&j), job_inline(&j, job_query[:]))
	job_expect(t, &j, "fence", {submitted = 1, completed = 1, missed = 1, redone = 1, calls = 1})
	testing.expect(t, search_foreign_refusal() == "")
	vset_role = .Worker
	testing.expect(t, search_foreign_refusal() != "", "a write on a worker was not refused")
	vset_role = .Coordinator
}

@(test)
the_walk_budget_starts_on_the_worker_and_its_timeout_is_final :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	query := []string{"FT.SEARCH", "job", "alpha", "TIMEOUT", "30000"}
	want := job_inline(&j, query)
	task := job_start(t, &j, .Queued, query)
	if task == nil {
		return
	}
	testing.expect_value(t, task.deadline, 0)
	released := mono_posix_ns()
	job_release(&j)
	cp.wait_done(&compute_pool, &task.job)
	testing.expect(t, task.deadline >= released + 30_000_000_000, "waiting for a worker used the time of the walk")
	testing.expect_value(t, job_answer(&j), want)
	job_answer(&j, .Holder)
	job_expect(t, &j, "budget", {submitted = 2, completed = 2, answered = 2, calls = 2})
	job_gate(&j, 1)
	job_send(&j, .Asker, {"FT.SEARCH", "job", "alpha", "TIMEOUT", "1"})
	task = job_task(&j)
	testing.expect(t, job_held(&j, task), "the worker did not stop in the query")
	if task == nil {
		return
	}
	for mono_posix_ns() <= task.deadline {
		thread.yield()
	}
	job_release(&j)
	testing.expect_value(t, job_answer(&j), "-Timeout limit was reached\r\n")
	job_expect(t, &j, "timeout", {submitted = 1, completed = 1, answered = 1, calls = 1})
}

@(test)
a_published_query_is_counted_once_with_its_worker_time :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	task := job_start(t, &j, .Finished, job_query[:])
	if task == nil {
		return
	}
	testing.expect(t, j.hot.calls == 0 && task.own > 0, "admission counted the command or lost its time")
	settled := compute_settle_ticks
	task.job.elapsed_ns = 3_000_000_000
	worker := compute_worker_ticks(task)
	job_answer(&j)
	testing.expect_value(t, j.hot.calls, 1)
	testing.expectf(t, j.hot.usec >= 3_000_000, "the command was billed %d microseconds", j.hot.usec)
	testing.expect(t, compute_settle_ticks - settled < worker, "the worker's time was left in the settlement account")
	job_expect(t, &j, "billed", {submitted = 1, completed = 1, answered = 1, calls = 1})
}

@(test)
a_suppressed_reply_leaves_no_bytes :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	c := j.conns[.Asker]
	c.reply = {.Skip_Next}
	job_send(&j, .Asker, job_query[:])
	testing.expect(t, job_task(&j) != nil && c.reply == {})
	testing.expect_value(t, job_answer(&j), "")
	testing.expect(t, c.reply == {})
	c.reply = {.Off}
	job_send(&j, .Asker, job_query[:])
	testing.expect_value(t, job_answer(&j), "")
	testing.expect(t, c.reply == {.Off})
	c.reply = {}
	job_send(&j, .Asker, job_query[:])
	testing.expect_value(t, job_answer(&j), job_inline(&j, job_query[:]))
	job_expect(t, &j, "suppressed", {submitted = 3, completed = 3, answered = 3, calls = 3})
}

@(test)
a_shutdown_ends_a_held_query :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for stage in Job_Stage {
		j: Job_Test
		if job_open(t, &j) && job_start(t, &j, stage, job_query[:]) != nil {
			compute_shutdown()
			testing.expectf(t, j.conns[.Asker].compute == nil && j.conns[.Holder].compute == nil, "%v: a job survived the shutdown", stage)
			jobs: i64 = 2 if stage == .Queued else 1
			job_expect(t, &j, fmt.tprintf("shut down while %v", stage), {submitted = jobs, cancelled = jobs})
		}
		job_close(&j)
	}
}

@(test)
two_parses_compare_equal_only_for_one_query :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	data := job_data()
	options := fi.Query_Options{dialect = 2, params = []fq.Param{{name = "q", value = job_vector(1)}, {name = "p", value = job_vector(2)}}}
	queries := []string{
		"@t:alpha", "@t:beta", "@t:(alpha beta)", "@t:(beta alpha)", "@t:(alpha | beta)", "(@t:alpha)=>{$weight: 2}", "@t:(alpha beta)=>{$slop: 1}", "@t:(alpha beta)=>{$inorder: true}",
		"al*", "%alpha%", "-@t:alpha", "~@t:alpha", "*", "@g:{t1}", "@g:{t2}", "@g:{t1 | t2}", "@n:[1 5]", "@n:[(1 5]", "@n:[1 (5]", "@n:[1 6]", "@n:[2 5]",
		"*=>[KNN 3 @flat $q AS d]", "*=>[KNN 4 @flat $q AS d]", "*=>[KNN 3 @flat $p AS d]", "*=>[KNN 3 @flat $q AS e]", "*=>[KNN 3 @graph $q AS d]", "*=>[KNN 3 @graph $q EF_RUNTIME 40 AS d]", "@g:{t1}=>[KNN 3 @flat $q AS d]",
		"@flat:[VECTOR_RANGE 0.5 $q]", "@flat:[VECTOR_RANGE 0.6 $q]", "@flat:[VECTOR_RANGE 0.5 $q]=>{$YIELD_DISTANCE_AS: r}",
	}
	first := make([]^fq.Parsed, len(queries), context.temp_allocator)
	second := make([]^fq.Parsed, len(queries), context.temp_allocator)
	for query, i in queries {
		a, b: fq.Error
		first[i], a = fi.parse(data, query, options)
		second[i], b = fi.parse(data, query, options)
		testing.expectf(t, a.code == .None && b.code == .None, "%s: %s", query, a.message)
	}
	for one, i in first {
		for other, k in second {
			testing.expectf(t, search_walk_same_parsed(one, other) == (i == k), "%q and %q compared as %v", queries[i], queries[k], i != k)
		}
	}
	for parsed, i in first {
		fq.parsed_destroy(parsed)
		fq.parsed_destroy(second[i])
	}
}

@(test)
an_audited_walk_must_agree_in_every_part :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	data := job_data()
	parsed, problem := fi.parse(data, "@t:(alpha beta) @flat:[VECTOR_RANGE 5 $q]=>{$YIELD_DISTANCE_AS: r}", {dialect = 2, params = []fq.Param{{name = "q", value = job_vector(1)}}})
	defer fq.parsed_destroy(parsed)
	testing.expect(t, problem.code == .None)
	options := fi.Execute_Options{explain_scores = true, track_matches = true}
	a, b: Search_Memo
	a.result, a.problem, a.query_error = fi.execute(data, parsed, options)
	b.result, b.problem, b.query_error = fi.execute(data, parsed, options)
	defer fi.result_destroy(&a.result)
	defer fi.result_destroy(&b.result)
	testing.expect(t, a.problem == .None && len(b.result.hits) > 1 && len(b.result.yields) == 1 && len(b.result.matches) > 0 && len(b.result.explanations) > 0, "the walk is too plain to compare")
	testing.expect(t, search_memo_same(&a, &b), "one walk done twice did not agree with itself")
	if len(b.result.hits) < 2 || len(b.result.yields) == 0 {
		return
	}
	b.problem = .Timeout
	testing.expect(t, !search_memo_same(&a, &b))
	b.problem = .None
	b.result.total += 1
	testing.expect(t, !search_memo_same(&a, &b))
	b.result.total -= 1
	b.result.hits[1].score += 0.5
	testing.expect(t, !search_memo_same(&a, &b))
	b.result.hits[1].score = a.result.hits[1].score
	b.result.yields[0].hits[0].distance += 0.5
	testing.expect(t, !search_memo_same(&a, &b))
	b.result.yields[0].hits[0].distance = a.result.yields[0].hits[0].distance
	id := b.result.hits[0].doc
	words, explanation := b.result.matches[id], b.result.explanations[id]
	b.result.matches[id] = nil
	testing.expect(t, !search_memo_same(&a, &b))
	b.result.matches[id] = words
	b.result.explanations[id] = {text = "another"}
	testing.expect(t, !search_memo_same(&a, &b))
	b.result.explanations[id] = explanation
	testing.expect(t, search_memo_same(&a, &b))
}
