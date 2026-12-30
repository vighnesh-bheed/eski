package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strconv"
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

JOB_GATE_SAMPLE :: 20

@(private = "file")
job_words := [?]string{"alpha", "alpha beta", "beta gamma", "gamma alpha delta"}

@(private = "file")
job_query := [?]string{"FT.SEARCH", "job", "alpha", "WITHSCORES", "LIMIT", "0", "10", "TIMEOUT", "0"}

Job_Command :: enum {
	Search,
	Aggregate,
	Hybrid,
}

@(private = "file")
job_names := [Job_Command]string{
	.Search    = "FT.SEARCH",
	.Aggregate = "FT.AGGREGATE",
	.Hybrid    = "FT.HYBRID",
}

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

Job_Kept :: struct {
	conns:     [dynamic]^Conn,
	count:     int,
	now:       i64,
	threads:   i64,
	memory:    i64,
	role:      Vset_Role,
	hook:      fi.Write_Hook,
	histogram: bool,
	stats:     [Job_Command]^Cmd_Hot,
}

Job_Test :: struct {
	conns:  [Job_Side]^Conn,
	peers:  [Job_Side]linux.Fd,
	gate:   Search_Gate,
	hot:    [Job_Command]Cmd_Hot,
	counts: Job_Counts,
	kept:   Job_Kept,
}

@(private = "file")
Job_Form :: struct {
	walks: string,
	args:  []string,
}

@(private = "file")
Job_Trace :: struct {
	want:      string,
	got:       string,
	walks:     string,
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
	hot.name = slot.cmd.name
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

job_vector :: proc(i: int) -> string {
	v := [4]f32{f32(i % 7) / 7, f32(i % 5) / 5, f32(i % 3) / 3, f32(i % 11) / 11}
	return strings.clone(string(([^]u8)(&v)[:16]), context.temp_allocator)
}

@(private = "file")
job_request :: proc(command: Job_Command, index := "job") -> []string {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, job_names[command], index)
	switch command {
	case .Search:
		append(&args, "alpha", "WITHSCORES", "LIMIT", "0", "10")
	case .Aggregate:
		append(&args, "alpha", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c", "SORTBY", "2", "@g", "ASC")
	case .Hybrid:
		append(&args, "SEARCH", "alpha", "VSIM", "@flat", "$q", "COMBINE", "LINEAR", "6", "ALPHA", "0.7", "BETA", "0.3", "WINDOW", "100", "PARAMS", "2", "q", job_vector(3))
	}
	append(&args, "TIMEOUT", "0")
	return args[:]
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
	testing.expect_value(t, job_run(j, "FT.CREATE", "job", "PREFIX", "1", "job:", "SCHEMA", "t", "TEXT", "g", "TAG", "SORTABLE", "p", "TAG", "SORTABLE", "n", "NUMERIC", "SORTABLE", "flat", "VECTOR", "FLAT", "6", "TYPE", "FLOAT32", "DIM", "4", "DISTANCE_METRIC", "L2", "graph", "VECTOR", "HNSW", "6", "TYPE", "FLOAT32", "DIM", "4", "DISTANCE_METRIC", "L2"), "+OK\r\n")
}

job_counts :: proc(j: ^Job_Test) -> Job_Counts {
	calls: i64
	for &hot in j.hot {
		calls += hot.calls
	}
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
		calls     = calls,
	}
}

job_begin :: proc(t: ^testing.T, j: ^Job_Test) -> bool {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	j.kept = {srv.conns, srv.nconns, srv.now_ms, compute_threads, compute_max_memory, vset_role, fi.write_hook, cfg.latency_tracking, {}}
	srv.conns = make([dynamic]^Conn, 64)
	srv.nconns = 0
	srv.now_ms = 1_800_000_000_000
	compute_threads = 1
	vset_role = .Coordinator
	fi.write_hook = search_write_hook
	cfg.latency_tracking = false
	for command in Job_Command {
		slot := lookup_entry(transmute([]u8)job_names[command])
		j.kept.stats[command] = slot.stats
		j.hot[command].name = slot.cmd.name
		j.hot[command].flags = {.Skip_Slowlog}
		slot.stats = &j.hot[command]
	}
	for side in Job_Side {
		if !testing.expect(t, job_connect(j, side), "no pipe for a connection") {
			return false
		}
	}
	return true
}

@(private = "file")
job_open :: proc(t: ^testing.T, j: ^Job_Test, documents := JOB_DOCUMENTS) -> bool {
	if !job_begin(t, j) {
		return false
	}
	job_create(t, j)
	testing.expect_value(t, job_run(j, "FT.CREATE", "hold", "PREFIX", "1", "hold:", "SCHEMA", "t", "TEXT"), "+OK\r\n")
	for i in 0 ..< documents {
		blob := job_vector(i)
		job_run(j, "HSET", fmt.tprintf("job:%d", i), "t", job_words[i % len(job_words)], "g", fmt.tprintf("t%d", i % 4), "n", fmt.tprintf("%d", i % 50), "extra", "alpha" if i % 16 == 2 else "none", "p" if i % 3 == 0 else "other", "some", "flat", blob, "graph", blob)
	}
	for i in 0 ..< SEARCH_THREAD_MIN_DOCUMENTS {
		job_run(j, "HSET", fmt.tprintf("hold:%d", i), "t", job_words[i % len(job_words)])
	}
	j.counts = job_counts(j)
	return testing.expect(t, cp.init(&compute_pool, 1, vset_worker_enter, vset_worker_leave), "the pool did not start")
}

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
	for command in Job_Command {
		slot := lookup_entry(transmute([]u8)job_names[command])
		slot.stats = j.kept.stats[command]
	}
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

job_task :: proc(j: ^Job_Test, side := Job_Side.Asker) -> ^Search_Task {
	return cast(^Search_Task)j.conns[side].compute
}

@(private = "file")
job_state :: proc(task: ^Search_Task) -> cp.Job_State {
	return intrinsics.atomic_load_explicit(&task.job.state, .Acquire)
}

job_gate :: proc(j: ^Job_Test, at: int) {
	j.gate = {at = at}
	intrinsics.atomic_store_explicit(&search_gate, &j.gate, .Release)
}

job_release :: proc(j: ^Job_Test) {
	intrinsics.atomic_store_explicit(&j.gate.release, 1, .Release)
}

job_held :: proc(j: ^Job_Test, task: ^Search_Task) -> bool {
	if task == nil {
		return false
	}
	for intrinsics.atomic_load_explicit(&j.gate.entered, .Acquire) == 0 && cp.reading(&task.job) {
		thread.yield()
	}
	return intrinsics.atomic_load_explicit(&j.gate.entered, .Acquire) == 1 && intrinsics.atomic_load_explicit(&j.gate.release, .Acquire) == 0 && job_state(task) == .Running
}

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
job_cursors :: proc(reply: string) -> (ids: []string, shown: string) {
	lines := strings.split(reply, "\r\n", context.temp_allocator)
	found := make([dynamic]string, context.temp_allocator)
	for line, i in lines {
		if !strings.has_prefix(line, ":") {
			continue
		}
		if i != len(lines) - 2 && (i == 0 || (lines[i - 1] != "+SEARCH" && lines[i - 1] != "+VSIM")) {
			continue
		}
		append(&found, line[1:])
		if line != ":0" {
			lines[i] = ":id"
		}
	}
	return found[:], strings.join(lines, "\r\n", context.temp_allocator)
}

job_shown :: proc(args: []string, reply: string) -> string {
	for arg in args {
		if arg == "WITHCURSOR" {
			_, shown := job_cursors(reply)
			return shown
		}
	}
	if at := strings.index(reply, "+execution_time\r\n"); at >= 0 {
		return reply[:at]
	}
	return reply
}

@(private = "file")
job_elapsed :: proc(reply: string) -> (ms: f64, ok: bool) {
	mark :: "+execution_time\r\n"
	at := strings.index(reply, mark)
	if at < 0 {
		return 0, false
	}
	lines := strings.split(reply[at + len(mark):], "\r\n", context.temp_allocator)
	return strconv.parse_f64(lines[0][1:] if strings.has_prefix(lines[0], ",") else lines[1])
}

@(private = "file")
job_drain :: proc(t: ^testing.T, j: ^Job_Test, name, want, got: string) -> (pages: int, text: string) {
	theirs, expected := job_cursors(want)
	ours, shown := job_cursors(got)
	if !testing.expectf(t, len(ours) > 0 && len(ours) == len(theirs) && shown == expected, "%s\ninline: %q\npublished: %q", name, want, got) {
		return
	}
	all := make([dynamic]string, context.temp_allocator)
	append(&all, got)
	for id, i in ours {
		left, right := theirs[i], id
		for left != "0" {
			one, page := job_cursors(job_run(j, "FT.CURSOR", "READ", "job", left))
			other, paged := job_cursors(job_run(j, "FT.CURSOR", "READ", "job", right))
			if !testing.expectf(t, len(one) == 1 && len(other) == 1 && page == paged, "%s, page %d\ninline: %q\npublished: %q", name, pages, page, paged) {
				return
			}
			left, right = one[0], other[0]
			append(&all, paged)
			pages += 1
		}
	}
	return pages, strings.concatenate(all[:], context.temp_allocator)
}

@(private = "file")
job_read_on :: proc(t: ^testing.T, j: ^Job_Test, form: []string, changed: bool) {
	name := fmt.tprintf("%v, changed before publication: %v", form[:3], changed)
	open := ft_cursor_count
	task := job_start(t, j, .Finished, form)
	if task == nil {
		return
	}
	expected := Job_Counts{submitted = 1, completed = 1, answered = i64(len(task.memos)), calls = 1}
	want, got: string
	if !changed {
		want, got = job_inline(j, form), job_answer(j)
	}
	testing.expect_value(t, job_run(j, "HSET", "job:3", "t", "alpha later"), ":0\r\n")
	testing.expect_value(t, job_run(j, "DEL", "job:1"), ":1\r\n")
	if changed {
		want, got = job_inline(j, form), job_answer(j)
		expected.answered, expected.missed, expected.redone = 0, expected.answered, 1
	}
	job_expect(t, j, name, expected)
	if job_start(t, j, .Finished, job_query[:]) != nil {
		job_answer(j)
	}
	job_expect(t, j, name, {submitted = 1, completed = 1, answered = 1, calls = 1})
	pages, text := job_drain(t, j, name, want, got)
	testing.expectf(t, pages > 1 && strings.contains(text, "later") == changed, "%s: %d further pages read %q", name, pages, text)
	testing.expectf(t, ft_cursor_count == open, "%s: %d cursors were left open", name, ft_cursor_count - open)
}

@(private = "file")
job_letters :: proc(task: ^Search_Task) -> string {
	letters := [Search_Walk_Kind]u8{.Query = 'Q', .Probe = 'P', .Direct = 'D', .Vector = 'V', .Highlight = 'H'}
	out := make([]u8, len(task.memos), context.temp_allocator)
	for &memo, i in task.memos {
		walk := &task.plan.walks[i]
		letter := letters[walk.kind]
		out[i] = letter if memo.ready else (lower(letter) if walk.optional else '-')
	}
	return string(out)
}

@(private = "file")
job_slot :: proc(data: ^fi.Index) -> ^u32 {
	field, _ := fi.field_index(data, "g")
	column := fi.sorted_column(data, field)
	if column == nil || len(column.pages) == 0 {
		return nil
	}
	values := ([^]u32)(column.pages[0].data)
	for off in 0 ..< column.pages[0].held {
		if values[off] >= fi.SORTED_FIRST {
			return &values[off]
		}
	}
	return nil
}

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
job_follow_one :: proc(t: ^testing.T, j: ^Job_Test, command: Job_Command, stage: Job_Stage, change: Job_Change) {
	name := fmt.tprintf("%v, %v while %v", command, change, stage)
	query := job_request(command, "al" if change == .Alias else "job")
	testing.expect_value(t, job_run(j, "FT.ALIASADD", "al", "job"), "+OK\r\n")
	testing.expect_value(t, job_run(j, "PEXPIRE", "job:5", "5000"), ":1\r\n")
	before := job_shown(query, job_inline(j, query))
	task := job_start(t, j, stage, query)
	if task == nil {
		return
	}
	walks := i64(len(task.memos))
	job_change(t, j, change)
	touched := change != .Expiry && change != .Configuration && change != .Alias
	testing.expectf(t, task.reading == !touched, "%s: the job reads its partition: %v", name, task.reading)
	testing.expectf(t, !touched || !cp.reading(&task.job), "%s: the change did not wait for the worker", name)
	for &memo in task.memos {
		testing.expectf(t, !memo.ready || !touched || stage == .Finished, "%s: an interrupted walk kept a result", name)
	}
	if stage == .Queued && touched {
		testing.expectf(t, task.checks == 0 && !task.expired, "%s: a withdrawn query ran", name)
		compute_tick()
		testing.expectf(t, j.conns[.Asker].compute == nil && job_held(j, job_task(j, .Holder)), "%s: the withdrawn query waited for the other one", name)
	}
	want := job_shown(query, job_inline(j, query))
	if change != .Recreation && change != .Configuration {
		testing.expectf(t, want != before, "%s: the change does not show in the reply", name)
	}
	job_release(j)
	got := job_shown(query, job_answer(j))
	testing.expectf(t, got == want, "%s\ninline: %q\npublished: %q", name, want, got)
	expected := Job_Counts{submitted = 1, completed = 1, calls = 1}
	if change != .Drop && (change != .Alias || command != .Hybrid) {
		expected.missed, expected.redone = walks, 1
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
			expected.missed += 1
			expected.redone += 1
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
	for command in Job_Command {
		for stage in stages {
			for change in changes {
				j: Job_Test
				if job_open(t, &j) {
					job_follow_one(t, &j, command, stage, change)
				}
				job_close(&j)
			}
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
job_forms :: proc() -> []Job_Form {
	q := job_vector(3)
	forms := []Job_Form{
		{"Q", {"FT.SEARCH", "job", "alpha", "WITHSCORES"}},
		{"Q", {"FT.SEARCH", "job", "@g:{t1}", "SORTBY", "n", "DESC", "LIMIT", "2", "5"}},
		{"Q", {"FT.SEARCH", "job", "@n:[10 30]", "SORTBY", "n", "ASC", "WITHSORTKEYS", "NOCONTENT", "LIMIT", "0", "20"}},
		{"Q", {"FT.SEARCH", "job", "*", "LIMIT", "0", "0"}},
		{"Q", {"FT.SEARCH", "job", "al* | %betta%", "NOCONTENT", "LIMIT", "0", "40"}},
		{"Q", {"FT.SEARCH", "job", "alpha -delta", "WITHSCORES", "EXPLAINSCORE", "LIMIT", "0", "4"}},
		{"Q", {"FT.SEARCH", "job", "beta", "INKEYS", "3", "job:1", "job:2", "job:5"}},
		{"Q", {"FT.SEARCH", "job", "gamma", "HIGHLIGHT", "FIELDS", "1", "t", "DIALECT", "4", "LIMIT", "0", "3"}},
		{"Q", {"FT.SEARCH", "job", "*=>[KNN 3 @flat $q AS d]", "PARAMS", "2", "q", q, "SORTBY", "d", "DIALECT", "2"}},
		{"Q", {"FT.SEARCH", "job", "(@g:{t2})=>[KNN 4 @graph $q AS d]", "PARAMS", "2", "q", q, "SORTBY", "d", "DIALECT", "2"}},
		{"Q", {"FT.SEARCH", "job", "@flat:[VECTOR_RANGE 0.5 $q]=>{$YIELD_DISTANCE_AS: r}", "PARAMS", "2", "q", q, "SORTBY", "r", "DIALECT", "2"}},
		{"Q", {"FT.SEARCH", "job", "@graph:[VECTOR_RANGE 0.5 $q]", "PARAMS", "2", "q", q, "NOCONTENT", "DIALECT", "2"}},
		{"Pd", {"FT.AGGREGATE", "job", "*", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c", "SORTBY", "2", "@g", "ASC"}},
		{"D", {"FT.AGGREGATE", "job", "@n:[10 30]", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"}},
		{"D", {"FT.AGGREGATE", "job", "alpha", "GROUPBY", "1", "@g", "REDUCE", "SUM", "1", "@n", "AS", "s"}},
		{"D", {"FT.AGGREGATE", "job", "*", "LOAD", "1", "@n", "FILTER", "@n > 12", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"}},
		{"Q", {"FT.AGGREGATE", "job", "*", "GROUPBY", "1", "@p", "REDUCE", "COUNT", "0", "AS", "c"}},
		{"Q", {"FT.AGGREGATE", "job", "alpha", "LOAD", "2", "@t", "@n", "SORTBY", "2", "@n", "DESC", "LIMIT", "0", "8"}},
		{"Q", {"FT.AGGREGATE", "job", "beta", "APPLY", "@n * 2", "AS", "twice", "LIMIT", "0", "7"}},
		{"Q", {"FT.AGGREGATE", "job", "*=>[KNN 5 @flat $q AS d]", "PARAMS", "2", "q", q, "LOAD", "1", "@g", "DIALECT", "2"}},
		{"Q", {"FT.AGGREGATE", "job", "(@g:{t2})=>[KNN 4 @graph $q AS d]", "PARAMS", "2", "q", q, "SORTBY", "2", "@d", "ASC", "DIALECT", "2"}},
		{"Q", {"FT.AGGREGATE", "job", "alpha -delta", "ADDSCORES", "SORTBY", "2", "@__score", "DESC", "LIMIT", "0", "5"}},
		{"Q", {"FT.AGGREGATE", "job", "alpha | beta", "APPLY", "matched_terms()", "AS", "words", "LIMIT", "0", "6"}},
		{"Q", {"FT.AGGREGATE", "job", "@flat:[VECTOR_RANGE 0.5 $q]=>{$YIELD_DISTANCE_AS: r}", "PARAMS", "2", "q", q, "SORTBY", "2", "@r", "ASC", "DIALECT", "2"}},
		{"Q", {"FT.AGGREGATE", "job", "alpha", "LOAD", "1", "@n", "WITHCURSOR", "COUNT", "5"}},
		{"QV", {"FT.HYBRID", "job", "SEARCH", "alpha", "VSIM", "@flat", "$q", "PARAMS", "2", "q", q}},
		{"QV", {"FT.HYBRID", "job", "SEARCH", "beta", "VSIM", "@graph", "$q", "KNN", "2", "K", "4", "COMBINE", "LINEAR", "4", "ALPHA", "0.7", "BETA", "0.3", "PARAMS", "2", "q", q}},
		{"QV", {"FT.HYBRID", "job", "SEARCH", "gamma", "VSIM", "@flat", "$q", "RANGE", "2", "RADIUS", "0.5", "FILTER", "@g:{t2}", "PARAMS", "2", "q", q}},
		{"QV", {"FT.HYBRID", "job", "SEARCH", "@n:[10 30]", "VSIM", "@graph", "$q", "RANGE", "2", "RADIUS", "0.5", "COMBINE", "RRF", "4", "WINDOW", "8", "CONSTANT", "40", "LOAD", "2", "@n", "@g", "PARAMS", "2", "q", q}},
		{"QV", {"FT.HYBRID", "job", "SEARCH", "al*", "VSIM", "@graph", "$q", "KNN", "2", "K", "6", "FILTER", "@g:{t1 | t3}", "PARAMS", "2", "q", q}},
		{"QV", {"FT.HYBRID", "job", "SEARCH", "alpha", "VSIM", "@flat", "$q", "FILTER", "-beta", "EXPLAINSCORE", "PARAMS", "2", "q", q}},
		{"QV", {"FT.HYBRID", "job", "SEARCH", "alpha", "VSIM", "@flat", "$q", "WITHCURSOR", "COUNT", "3", "PARAMS", "2", "q", q}},
	}
	out := make([]Job_Form, len(forms), context.temp_allocator)
	for form, i in forms {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, ..form.args)
		append(&args, "TIMEOUT", "100000")
		out[i] = {form.walks, args[:]}
	}
	return out
}

@(private = "file")
job_answers :: proc(walks: string) -> (n: i64) {
	for letter in walks {
		n += i64(letter < 'a')
	}
	return
}

@(private = "file")
job_trace :: proc(t: ^testing.T, j: ^Job_Test, form: []string) -> (trace: Job_Trace) {
	search_walk_work_take()
	trace.want = job_shown(form, job_inline(j, form))
	trace.direct = search_walk_work_take()
	task := job_start(t, j, .Finished, form)
	admitted := search_walk_work_take()
	testing.expectf(t, admitted.walk == fi.Walk_Work{}, "%v walked an index at admission: %v", form, admitted.walk)
	if task != nil {
		trace.walks = job_letters(task)
		trace.worker = search_job_work[task.slot]
	}
	trace.got = job_shown(form, job_answer(j))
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
	testing.expect_value(t, j.hot[.Search].calls, 0)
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
			trace := job_trace(t, &j, form.args)
			testing.expectf(t, len(trace.got) > 0 && trace.got[0] != '-' && trace.got == trace.want, "RESP%d %v\ninline: %q\npublished: %q", resp, form.args, trace.want, trace.got)
			testing.expectf(t, trace.walks == form.walks, "RESP%d %v left the walks %q, expected %q", resp, form.args, trace.walks, form.walks)
			testing.expectf(t, form.args[3] == "HIGHLIGHT" || trace.published.walk == trace.worker.walk, "RESP%d %v walked again at publication: %v against %v", resp, form.args, trace.published.walk, trace.worker.walk)
			job_expect(t, &j, fmt.tprintf("RESP%d %v", resp, form.args), {submitted = 1, completed = 1, answered = job_answers(form.walks), calls = 1})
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
		trace := job_trace(t, &j, form.args)
		testing.expectf(t, trace.published.walk == trace.direct.walk, "%v: the worker did %v, the inline walk %v", form.args, trace.published.walk, trace.direct.walk)
		threaded, direct := trace.published.search[.Deadline_Checks], trace.direct.search[.Deadline_Checks]
		testing.expectf(t, threaded == direct && trace.worker.search[.Deadline_Checks] > 0, "%v: %d deadline checks with a worker, %d inline", form.args, threaded, direct)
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
	for item in job_forms() {
		form := item.args
		charged := search_memory.bytes
		task := job_start(t, &j, .Finished, form)
		if task == nil {
			return
		}
		testing.expectf(t, search_memory.bytes == charged, "%v charged an index for a walk", form)
		testing.expectf(t, task.reserved == compute_reserved && task.arena.limit == task.reserved - len(task.region), "%v reserved %d bytes for an arena of %d", form, task.reserved, task.arena.limit)
		testing.expectf(t, !task.arena.spent && task.arena.held <= task.arena.limit, "%v held %d bytes of %d", form, task.arena.held, task.arena.limit)
		testing.expectf(t, job_owns(task, raw_data(task.memos)) && job_owns(task, raw_data(task.plan.parts)) && job_owns(task, raw_data(task.plan.walks)) && job_owns(task, raw_data(task.view.indexes)), "%v: the plan is not the job's own memory", form)
		for memo, i in task.memos {
			walk := &task.plan.walks[i]
			testing.expectf(t, (memo.ready || walk.optional) && job_owns(task, walk.parsed), "%v: walk %d has no answer", form, i)
			testing.expectf(t, job_owns(task, raw_data(memo.result.hits)) && job_owns(task, raw_data(memo.result.yields)), "%v: a result is not the job's own memory", form)
			testing.expectf(t, (len(memo.vectors) > 0) == (walk.kind == .Vector) && job_owns(task, raw_data(memo.vectors)), "%v: %d vector hits of walk %d are not the job's own memory", form, len(memo.vectors), i)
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
	for command in Job_Command {
		query := job_request(command)
		want := job_shown(query, job_inline(&j, query))
		task := job_start(t, &j, .Queued, query)
		if task == nil {
			return
		}
		walks := i64(len(task.memos))
		task.arena.limit = 1
		job_release(&j)
		cp.wait_done(&compute_pool, &task.job)
		testing.expect(t, task.arena.spent && !task.memos[0].ready && !task.memos[walks - 1].ready, "a walk over its reservation kept its result")
		testing.expect_value(t, job_shown(query, job_answer(&j)), want)
		job_answer(&j, .Holder)
		job_expect(t, &j, fmt.tprintf("%v, exhausted", command), {submitted = 2, completed = 2, answered = 1, missed = walks, redone = 1, calls = 2})
	}
}

@(test)
a_reservation_of_a_search_is_reported_and_never_presses_on_the_limit :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	kept := maxmemory_bytes
	defer maxmemory_bytes = kept
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	apart := mem_not_counted()
	task := job_start(t, &j, .Running, job_query[:])
	if task == nil {
		return
	}
	testing.expect(t, task.reserved > 0 && compute_reserved == task.reserved && compute_estimated == task.reserved)
	testing.expect_value(t, mem_not_counted(), apart + task.reserved)
	mem_registry_changed()
	limit := mem_used_current() - task.reserved / 2
	maxmemory_bytes = u64(limit)
	testing.expect(t, mem_used_current() > limit && !memory_state_over_current())
	testing.expect(t, memory_state_over_current(task.reserved))
	maxmemory_bytes = 0
	job_release(&j)
	testing.expect(t, len(job_answer(&j)) > 0)
	testing.expect(t, compute_reserved == 0 && compute_estimated == 0)
	testing.expect_value(t, mem_not_counted(), apart)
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
	kept_loading := pst.loading
	defer pst.loading = kept_loading
	for reason in ([]string{"a full pool", "a small budget", "a loading server", "a stopped pool"}) {
		if reason == "a stopped pool" {
			cp.stop(&compute_pool)
		}
		for command in Job_Command {
			name := fmt.tprintf("%v, %s", command, reason)
			query := job_request(command)
			want := job_shown(query, job_inline(&j, query))
			switch reason {
			case "a full pool":
				compute_pending = cp.CAPACITY
			case "a small budget":
				compute_max_memory = 4096
			case "a loading server":
				pst.loading = true
			}
			search_walk_work_take()
			job_send(&j, .Asker, query)
			admitted := search_walk_work_take()
			compute_pending = 0
			compute_max_memory = j.kept.memory
			pst.loading = kept_loading
			task := job_task(&j)
			testing.expectf(t, task != nil && task.coordinated && compute_coordinated == 1 && compute_reserved == 0 && search_reading == 0, "%s did not leave the query to the coordinator", name)
			testing.expectf(t, admitted.walk == fi.Walk_Work{} && j.conns[.Asker].wlen == 0, "%s: the query was walked or answered at admission", name)
			got := job_shown(query, job_answer(&j))
			testing.expectf(t, got == want, "%s\ninline: %q\npublished: %q", name, want, got)
			job_expect(t, &j, name, {submitted = 1, completed = 1, fallbacks = 1, calls = 1})
		}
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
	q := job_vector(3)
	forms := [][]string{
		{"FT.SEARCH", "missing", "alpha"},
		{"FT.SEARCH", "job", "(alpha"},
		{"FT.SEARCH", "job", "alpha", "LIMIT", "0"},
		{"FT.SEARCH", "job", "alpha", "SORTBY", "n", "ASC", "SORTBY", "n"},
		{"FT.SEARCH", "job", "alpha", "SCORER", "HAMMING", "WITHSCORES"},
		{"FT.AGGREGATE", "missing", "alpha"},
		{"FT.AGGREGATE", "job", "(alpha"},
		{"FT.AGGREGATE", "job", "alpha", "GROUPBY"},
		{"FT.AGGREGATE", "job", "alpha", "SCORER", "HAMMING", "ADDSCORES", "LIMIT", "0", "3"},
		{"FT.HYBRID", "missing", "SEARCH", "alpha", "VSIM", "@flat", "$q", "PARAMS", "2", "q", q},
		{"FT.HYBRID", "job", "SEARCH", "(alpha", "VSIM", "@flat", "$q", "PARAMS", "2", "q", q},
		{"FT.HYBRID", "job", "SEARCH", "alpha", "VSIM", "@t", "$q", "PARAMS", "2", "q", q},
		{"FT.HYBRID", "job", "SEARCH", "alpha", "VSIM", "@flat", "$q", "FILTER", "(alpha", "PARAMS", "2", "q", q},
		{"FT.HYBRID", "job", "SEARCH", "alpha", "SCORER", "HAMMING", "VSIM", "@flat", "$q", "PARAMS", "2", "q", q},
		job_request(.Search),
		job_request(.Aggregate),
		job_request(.Hybrid),
	}
	lapsed := len(forms) - len(Job_Command)
	for form, i in forms {
		if i == lapsed {
			srv.now_ms += 6000
		}
		want := job_shown(form, job_inline(&j, form))
		job_send(&j, .Asker, form)
		testing.expectf(t, job_task(&j) == nil, "%v became a job", form)
		testing.expectf(t, i < lapsed || search_route_last == .Lapsed, "%v was noted as %v", form, search_route_last)
		got := job_shown(form, job_answer(&j))
		testing.expectf(t, got == want, "%v\ninline: %q\nanswered: %q", form, want, got)
		job_expect(t, &j, fmt.tprintf("%v", form), {calls = 1})
	}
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
	compute_threads = 0
	fi.write_hook = nil
	search_threads_install()
	testing.expect(t, (fi.write_hook == nil) != ODIN_DEBUG, "the write hook belongs to threads and debug builds")
	for command in Job_Command {
		query := job_request(command)
		want := job_shown(query, job_inline(&j, query))
		job_send(&j, .Asker, query)
		testing.expect(t, job_task(&j) == nil && search_route_last == .Disabled)
		testing.expect_value(t, job_shown(query, job_answer(&j)), want)
		job_expect(t, &j, "no threads", {calls = 1})
	}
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
	data := task.plan.parts[0].data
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
	stopped := [Job_Command]string{.Search = "Q", .Aggregate = "D", .Hybrid = "Q-"}
	for command in Job_Command {
		query := job_request(command)
		query[len(query) - 1] = "30000"
		want := job_shown(query, job_inline(&j, query))
		task := job_start(t, &j, .Queued, query)
		if task == nil {
			return
		}
		walks := i64(len(task.memos))
		testing.expect_value(t, task.deadline, 0)
		released := mono_posix_ns()
		job_release(&j)
		cp.wait_done(&compute_pool, &task.job)
		testing.expect(t, task.deadline >= released + 30_000_000_000, "waiting for a worker used the time of the walk")
		testing.expect_value(t, job_shown(query, job_answer(&j)), want)
		job_answer(&j, .Holder)
		job_expect(t, &j, fmt.tprintf("%v, budget", command), {submitted = 2, completed = 2, answered = walks + 1, calls = 2})
		query[len(query) - 1] = "1"
		job_gate(&j, 1)
		job_send(&j, .Asker, query)
		task = job_task(&j)
		testing.expect(t, job_held(&j, task), "the worker did not stop in the query")
		if task == nil {
			return
		}
		for mono_posix_ns() <= task.deadline {
			thread.yield()
		}
		job_release(&j)
		cp.wait_done(&compute_pool, &task.job)
		testing.expect_value(t, job_letters(task), stopped[command])
		testing.expect_value(t, job_answer(&j), "-Timeout limit was reached\r\n")
		job_expect(t, &j, fmt.tprintf("%v, timeout", command), {submitted = 1, completed = 1, answered = 1, calls = 1})
	}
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
	index := search_find("job", ow.SHARED_BOTTOM)
	for command in Job_Command {
		index.uses = 0
		index.dialects = {}
		task := job_start(t, &j, .Finished, job_request(command))
		if task == nil {
			return
		}
		walks := i64(len(task.memos))
		hot := &j.hot[command]
		testing.expect(t, hot.calls == 0 && task.own > 0, "admission counted the command or lost its time")
		testing.expect(t, index.uses == 0 && index.dialects == {}, "admission counted a use of the index")
		settled := compute_settle_ticks
		task.job.elapsed_ns = 3_000_000_000
		worker := compute_worker_ticks(task)
		job_answer(&j)
		testing.expect_value(t, hot.calls, 1)
		testing.expect(t, index.uses == 1 && index.dialects != {}, "publication did not count one use of the index")
		testing.expectf(t, hot.usec >= 3_000_000, "the command was billed %d microseconds", hot.usec)
		testing.expect(t, compute_settle_ticks - settled < worker, "the worker's time was left in the settlement account")
		job_expect(t, &j, fmt.tprintf("%v, billed", command), {submitted = 1, completed = 1, answered = walks, calls = 1})
	}
}

@(test)
a_hybrid_reply_reports_the_worker_time_and_not_the_wait :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	query := job_request(.Hybrid)
	for resp in ([]u8{2, 3}) {
		j.conns[.Asker].resp = resp
		task := job_start(t, &j, .Queued, query)
		if task == nil {
			return
		}
		for _ in 0 ..< 8 {
			job_inline(&j, query)
		}
		job_release(&j)
		cp.wait_done(&compute_pool, &task.job)
		task.job.elapsed_ns = 3_000_000_000
		spent := u64(u128(task.own + compute_worker_ticks(task)) * 1000 / u128(mono_ticks_per_us))
		started := mono_posix_ns()
		reply := job_answer(&j)
		passed := mono_posix_ns() - started
		elapsed, shown := job_elapsed(reply)
		testing.expectf(t, shown && spent >= 2_999_000_000 && elapsed >= f64(spent) / 1e6 && elapsed <= f64(spent + passed) / 1e6, "RESP%d: %v milliseconds for %d ns of work and at most %d ns of publication", resp, elapsed, spent, passed)
		job_answer(&j, .Holder)
		job_expect(t, &j, "timed", {submitted = 2, completed = 2, answered = 3, calls = 2})
	}
}

@(test)
a_declined_direct_plan_is_walked_inline_without_a_miss :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	for text in ([]string{"alpha", "*"}) {
		query := job_request(.Aggregate)
		query[2], query[len(query) - 1] = text, "100000"
		task := job_start(t, &j, .Finished, query)
		slot := job_slot(job_data())
		if task == nil || !testing.expect(t, slot != nil, "no document holds a group") {
			return
		}
		testing.expect_value(t, job_letters(task), "Pd" if text == "*" else "D")
		held := slot^
		slot^ = fi.SORTED_ABSENT if text == "*" else fi.SORTED_UNKNOWN
		search_walk_work_take()
		want := job_inline(&j, query)
		direct := search_walk_work_take()
		got := job_answer(&j)
		published := search_walk_work_take()
		slot^ = held
		testing.expectf(t, got == want, "%s\ninline: %q\npublished: %q", text, want, got)
		testing.expectf(t, published.walk == direct.walk && published.search[.Deadline_Checks] == direct.search[.Deadline_Checks], "%s: %v with a worker, %v inline", text, published, direct)
		job_expect(t, &j, text, {submitted = 1, completed = 1, answered = 1, calls = 1})
	}
}

@(test)
one_missed_walk_leaves_the_other_one_answered :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	query := job_request(.Hybrid)
	want := job_shown(query, job_inline(&j, query))
	for at in 0 ..< 2 {
		task := job_start(t, &j, .Finished, query)
		if task == nil || !testing.expect_value(t, job_letters(task), "QV") {
			return
		}
		task.memos[at].ready = false
		testing.expect_value(t, job_shown(query, job_answer(&j)), want)
		job_expect(t, &j, fmt.tprintf("without walk %d", at), {submitted = 1, completed = 1, answered = 1, missed = 1, redone = 1, calls = 1})
	}
}

@(test)
a_published_cursor_outlives_its_job_and_later_changes :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	q := job_vector(3)
	forms := [][]string{
		{"FT.AGGREGATE", "job", "alpha | beta", "LOAD", "2", "@t", "@n", "APPLY", "matched_terms()", "AS", "words", "WITHCURSOR", "COUNT", "7", "TIMEOUT", "0"},
		{"FT.AGGREGATE", "job", "*=>[KNN 20 @flat $q AS d]", "PARAMS", "2", "q", q, "LOAD", "2", "@t", "@d", "SORTBY", "2", "@d", "ASC", "WITHCURSOR", "COUNT", "3", "DIALECT", "2", "TIMEOUT", "0"},
		{"FT.HYBRID", "job", "SEARCH", "alpha | beta", "YIELD_SCORE_AS", "words", "VSIM", "@graph", "$q", "KNN", "2", "K", "20", "YIELD_SCORE_AS", "near", "LOAD", "2", "@t", "@n", "WITHCURSOR", "COUNT", "7", "PARAMS", "2", "q", q, "TIMEOUT", "0"},
	}
	for changed in ([]bool{false, true}) {
		for form in forms {
			j: Job_Test
			if job_open(t, &j) {
				job_read_on(t, &j, form, changed)
			}
			job_close(&j)
		}
	}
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
	field, _ := fi.field_index(data, "flat")
	vector := fi.Hybrid_Vector{field = field, blob = transmute([]u8)job_vector(3), k = 5}
	c, d: Search_Memo
	c.vectors = make([dynamic]fi.Vector_Hit, context.temp_allocator)
	d.vectors = make([dynamic]fi.Vector_Hit, context.temp_allocator)
	c.problem, c.query_error = fi.vector_branch(data, &vector, &options, &c.vectors)
	d.problem, d.query_error = fi.vector_branch(data, &vector, &options, &d.vectors)
	if !testing.expect(t, c.problem == .None && len(c.vectors) == 5 && search_memo_same(&c, &d), "one vector walk done twice did not agree with itself") {
		return
	}
	d.vectors[4].distance += 0.5
	testing.expect(t, !search_memo_same(&c, &d))
	d.vectors[4] = c.vectors[4]
	d.vectors[4].doc += 1
	testing.expect(t, !search_memo_same(&c, &d))
	d.vectors[4] = c.vectors[4]
	testing.expect(t, search_memo_same(&c, &d))
	resize(&d.vectors, 4)
	testing.expect(t, !search_memo_same(&c, &d))
}

@(private = "file")
job_late :: proc(ctx: rawptr) -> bool {
	return (^bool)(ctx)^
}

@(test)
a_recorded_walk_with_a_problem_hands_out_no_match :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	arena: cp.Arena
	defer cp.arena_destroy(&arena)
	data := job_data()
	parsed, refused := fi.parse(data, "alpha", {dialect = 2})
	defer fq.parsed_destroy(parsed)
	testing.expect(t, refused.code == .None)
	field, _ := fi.field_index(data, "flat")
	vector := fi.Hybrid_Vector{field = field, blob = transmute([]u8)job_vector(3), k = 5}
	cases := []struct {
		problem: fi.Error,
		late:    bool,
		want:    fi.Error,
	}{
		{.None, false, .None},
		{.Timeout, false, .Timeout},
		{.None, true, .Timeout},
	}
	for example in cases {
		late := false
		indexes := [1]^fi.Index{data}
		view := fi.Execution_View{indexes = indexes[:], ctx = &late, timed_out = job_late, screened = true}
		options := fi.Execute_Options{view = &view}
		memo: Search_Memo
		memo.result, memo.problem, _ = fi.execute(data, parsed, options, cp.arena_allocator(&arena))
		memo.vectors = make([dynamic]fi.Vector_Hit, cp.arena_allocator(&arena))
		near_problem, _ := fi.vector_branch(data, &vector, &options, &memo.vectors)
		matched, near := len(memo.result.hits), len(memo.vectors)
		testing.expect(t, memo.problem == .None && near_problem == .None && matched > 0 && near == 5, "the walks found nothing")
		if example.want != .None {
			matched, near = 0, 0
		}
		late, memo.problem = example.late, example.problem
		result, problem, _ := search_memo_take(&memo, data, parsed, options)
		testing.expectf(t, problem == example.want && len(result.hits) == matched && result.total == matched, "%v: %v with %d matches of %d", example, problem, len(result.hits), result.total)
		memo.problem = example.problem
		out := make([dynamic]fi.Vector_Hit, context.temp_allocator)
		problem, _ = search_memo_take_vector(&memo, data, &vector, &options, &out)
		testing.expectf(t, problem == example.want && len(out) == near, "%v: %v with %d vectors", example, problem, len(out))
	}
}

@(test)
a_recorded_list_is_ordered_without_growing_its_job :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j: Job_Test
	defer job_close(&j)
	if !job_open(t, &j) {
		return
	}
	arena: cp.Arena
	defer cp.arena_destroy(&arena)
	data := job_data()
	parsed, refused := fi.parse(data, "alpha", {dialect = 2})
	defer fq.parsed_destroy(parsed)
	testing.expect(t, refused.code == .None)
	field, _ := fi.field_index(data, "n")
	late := false
	indexes := [1]^fi.Index{data}
	view := fi.Execution_View{indexes = indexes[:], ctx = &late, timed_out = job_late, screened = true}
	asked := fi.Execute_Options{view = &view, unscored = true, ordered = true, order_field = field, order_ties = true, limit = 5}
	recorded := fi.Execute_Options{view = &view, unscored = true}
	want, problem, _ := fi.execute(data, parsed, asked)
	defer fi.result_destroy(&want)
	testing.expect(t, problem == .None && want.ordered && len(want.hits) >= 5 && len(want.hits) < want.total, "the walk did not answer")
	memo: Search_Memo
	memo.result, memo.problem, _ = fi.execute(data, parsed, recorded, cp.arena_allocator(&arena))
	testing.expect(t, memo.problem == .None && !memo.result.ordered && len(memo.result.hits) == want.total, "the recorded list is not whole")
	used, held := arena.used, arena.held
	got, failure, _ := search_memo_take(&memo, data, parsed, asked)
	testing.expectf(t, failure == .None && got.ordered && got.total == want.total && len(got.hits) == len(want.hits), "%v: %d matches of %d", failure, len(got.hits), got.total)
	for hit, at in got.hits {
		testing.expect(t, hit.doc == want.hits[at].doc && hit.score == want.hits[at].score)
	}
	testing.expectf(t, arena.used == used && arena.held == held, "the job grew from %d to %d bytes", held, arena.held)
}
