package main

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import cp "compute"
import vt "vsettype"

@(private = "file")
Pin_Test :: struct {
	c:          Conn,
	out:        Conn,
	kept_hook:  vt.Write_Hook,
	kept_role:  Vset_Role,
	kept_tasks: [cp.CAPACITY]^Compute_Task,
}

@(private = "file")
Blocker :: struct {
	entered: u32,
	release: u32,
}

@(private = "file")
blocker_work :: proc "contextless" (job: ^cp.Job) {
	b := (^Blocker)(job.data)
	intrinsics.atomic_store_explicit(&b.entered, 1, .Release)
	for intrinsics.atomic_load_explicit(&b.release, .Acquire) == 0 {
		linux.sched_yield()
	}
}

@(private = "file")
gated_vsim :: proc "contextless" (job: ^cp.Job) {
	task := cast(^Vsim_Task)job.data
	gate := (^Blocker)(uintptr(task.extra))
	intrinsics.atomic_store_explicit(&gate.entered, 1, .Release)
	for intrinsics.atomic_load_explicit(&gate.release, .Acquire) == 0 {
		linux.sched_yield()
	}
	vsim_worker(job)
}

@(private = "file")
pin_open :: proc(p: ^Pin_Test) -> bool {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	p.c = Conn{fd = 7, id = 9001, db = db_cur, resp = 2, wcap = 1 << 16}
	p.c.wbuf = cast([^]u8)runtime.heap_alloc(p.c.wcap)
	p.out = Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 16}
	p.out.wbuf = cast([^]u8)runtime.heap_alloc(p.out.wcap)
	p.kept_hook = vt.write_hook
	p.kept_role = vset_role
	p.kept_tasks = compute_tasks
	vt.write_hook = vset_write_hook
	vset_role = .Coordinator
	return cp.init(&compute_pool, 1, vset_worker_enter, vset_worker_leave)
}

@(private = "file")
pin_close :: proc(p: ^Pin_Test) {
	cp.stop(&compute_pool)
	for job := cp.poll(&compute_pool); job != nil; job = cp.poll(&compute_pool) {
		if job.procedure == blocker_work {
			continue
		}
		task := cast(^Compute_Task)job.data
		compute_release(task)
	}
	cp.destroy(&compute_pool)
	compute_pool = {}
	db_flush_all()
	vt.write_hook = p.kept_hook
	vset_role = p.kept_role
	compute_tasks = p.kept_tasks
	runtime.heap_free(p.c.wbuf)
	runtime.heap_free(p.out.wbuf)
	stats_reset()
}

@(private = "file")
pin_run :: proc(c: ^Conn, handler: Command_Proc, args: ..string) -> string {
	argv := make([][]u8, len(args), context.temp_allocator)
	for a, i in args {
		argv[i] = transmute([]u8)a
	}
	c.wlen = 0
	c.wpos = 0
	saved := context.allocator
	context.allocator = runtime.heap_allocator()
	db_cur = c.db
	handler(c, argv)
	context.allocator = saved
	return strings.clone(string(c.wbuf[:c.wlen]), context.temp_allocator)
}

@(private = "file")
pin_vector := [3]f32{0.3, 0.6, 0.2}

@(private = "file")
pin_query :: proc() -> vt.Search_Request {
	return vt.Search_Request{kind = .Vector, vector = pin_vector[:], count = 7, use_filter = true, filter = ".a >= 1"}
}

@(private = "file")
pin_inline_reply :: proc(out: ^Conn, s: vt.Vset, req: ^vt.Search_Request, scores, attribs: bool) -> string {
	hits: [dynamic]vt.Hit
	defer delete(hits)
	sc: vt.Scratch
	vt.scratch_init(&sc)
	defer vt.scratch_destroy(&sc)
	vt.search(s, req, &sc, &hits)
	out.wlen = 0
	out.wpos = 0
	vset_reply_hits(out, s, hits[:], scores, attribs)
	return strings.clone(string(out.wbuf[:out.wlen]), context.temp_allocator)
}

@(private = "file")
Rules_Kept :: struct {
	force:    bool,
	commit:   ^Vset_Cas_Task,
	lua:      ^Lua_Invocation,
	exec:     ^Conn,
	loading:  bool,
	replay:   bool,
	child:    bool,
	pending:  int,
	reserved: int,
	max:      i64,
	fallback: i64,
}

@(private = "file")
rules_keep :: proc() -> Rules_Kept {
	return Rules_Kept {
		force = vset_force_single_threaded,
		commit = vset_commit_task,
		lua = lua_active,
		exec = tx_exec_conn,
		loading = pst.loading,
		replay = aof.loading,
		child = pst.in_child,
		pending = compute_pending,
		reserved = compute_reserved,
		max = compute_max_memory,
		fallback = compute_fallbacks,
	}
}

@(private = "file")
rules_restore :: proc(k: Rules_Kept) {
	vset_force_single_threaded = k.force
	vset_commit_task = k.commit
	lua_active = k.lua
	tx_exec_conn = k.exec
	pst.loading = k.loading
	aof.loading = k.replay
	pst.in_child = k.child
	compute_pending = k.pending
	compute_reserved = k.reserved
	compute_max_memory = k.max
	compute_fallbacks = k.fallback
}

@(test)
the_visible_size_threshold_is_one_named_constant :: proc(t: ^testing.T) {
	testing.expect(t, VSET_THREAD_MIN_VISIBLE > 0)
	testing.expect(t, !vset_search_wide(0))
	testing.expect(t, !vset_search_wide(VSET_THREAD_MIN_VISIBLE - 1))
	testing.expect(t, vset_search_wide(VSET_THREAD_MIN_VISIBLE))
	testing.expect(t, vset_search_wide(VSET_THREAD_MIN_VISIBLE * 100))
}

@(private = "file")
Task_Probe :: struct {
	base: Compute_Task,
}

@(test)
held_commits_wait_for_the_pause_and_leave_in_order :: proc(t: ^testing.T) {
	kept_end := srv.pause_end_ms
	kept_now := srv.now_ms
	defer {
		srv.pause_end_ms = kept_end
		srv.now_ms = kept_now
	}
	srv.now_ms = 1_000_000
	srv.pause_end_ms = 0
	testing.expect(t, !vset_write_paused())
	srv.pause_end_ms = srv.now_ms + 5000
	testing.expect(t, vset_write_paused())
	srv.pause_end_ms = srv.now_ms
	testing.expect(t, !vset_write_paused())
	srv.pause_end_ms = srv.now_ms + 5000
	a, b, c: Compute_Task
	vset_hold(&a)
	vset_hold(&b)
	vset_hold(&c)
	testing.expect_value(t, len(vset_held), 3)
	testing.expect(t, vset_held_next() == nil)
	srv.pause_end_ms = 0
	testing.expect(t, vset_held_next() == &a)
	testing.expect(t, vset_held_next() == &b)
	srv.pause_end_ms = srv.now_ms + 5000
	testing.expect(t, vset_held_next() == nil)
	testing.expect_value(t, len(vset_held), 1)
	testing.expect(t, vset_held_drop() == &c)
	testing.expect(t, vset_held_drop() == nil)
	testing.expect_value(t, len(vset_held), 0)
}
