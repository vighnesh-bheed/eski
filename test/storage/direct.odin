package main

import "core:fmt"
import "core:sys/linux"
import st "settype"

direct_key :: proc(buf: []u8, i: int) -> string {
	return fmt.bprintf(buf, "direct-%d", i)
}

direct_fill :: proc() {
	for i in 0 ..< 200 {
		buf: [32]u8
		key := direct_key(buf[:], i)
		if i % 2 == 0 {
			storage_command(cmd_sadd, "SADD", key, "1", "2", "3")
		} else {
			storage_command(cmd_sadd, "SADD", key, "a", "b", "c")
		}
	}
}

direct_census :: proc(label: string) -> (charged: int) {
	view: Object_View
	for i in 0 ..< 200 {
		buf: [32]u8
		e := db_find(transmute([]u8)direct_key(buf[:], i))
		check(e != nil && entry_is_direct(e), label)
		s := set_of(e, &view)
		check(st.size(s) >= 2 && e.kp.small.tag.val_form == set_form(s), label)
		bytes := direct_value_bytes(rawptr(e.vp.ref.addr))
		check(bytes == st.storage_memory(s), label)
		charged += bytes
	}
	check(db_cur.heap_bytes == charged && db_cur.heap_objs == 200, label)
	return
}

direct_sets :: proc() {
	direct_fill()
	direct_census("direct sets charge exactly their buffers")
	audit()
	cfg.dbfilename = "direct-sets.rdb"
	parent := linux.getpid()
	pid, err := linux.fork()
	check(err == .NONE, "fork with direct sets")
	if pid == 0 {
		persist_child_setup(parent)
		check(persist_rdb_save(), "child persists direct sets")
		linux.exit_group(0)
	}
	storage_command(cmd_sadd, "SADD", "direct-0", "4")
	storage_command(cmd_srem, "SREM", "direct-1", "a")
	check(db_cur.heap_bytes == direct_census("parent writes after the fork stay exact"), "parent writes after the fork stay exact")
	deadline := now_ns() + 5_000_000_000
	status: u32
	done := false
	for now_ns() < deadline {
		got, waiterr := linux.waitpid(pid, &status, {.WNOHANG}, nil)
		uncounted_check(waiterr == .NONE, "poll direct set child")
		if got == pid {
			done = true
			break
		}
		ts := linux.Time_Spec{time_nsec = 100_000}
		linux.nanosleep(&ts, nil)
	}
	if !done {
		linux.kill(pid, .SIGKILL)
		linux.waitpid(pid, &status, {}, nil)
	}
	check(done && status == 0, "direct set child completes")
	audit()
	payload := db_cur.heap_bytes
	db_flush_in(db_cur, false)
	check(storage_dead_payload == payload, "a flush hands every direct buffer to the dead queue")
	settle()
	audit()
	check(persist_rdb_load(false, false) == .Ok, "reload the direct set snapshot")
	direct_census("loaded sets are direct with exact charges")
	view: Object_View
	check(st.size(set_of(db_find(transmute([]u8)string("direct-0")), &view)) == 3 && st.size(set_of(db_find(transmute([]u8)string("direct-1")), &view)) == 3, "the snapshot holds the pre-fork sets")
	audit()
	db_flush_in(db_cur, true)
	settle()
	audit()
	direct_fill()
	direct_census("refilled direct sets are exact")
	storage_clear()
}

direct_uncommitted :: proc() {
	storage_command(cmd_sadd, "SADD", "guard", "a")
	w: Set_Write
	s := set_write_open(&w, db_find(transmute([]u8)string("guard")))
	st.add(s, transmute([]u8)string("b"))
	set_write_close(&w)
	fmt.println("an uncommitted set guard closed unchecked")
}
