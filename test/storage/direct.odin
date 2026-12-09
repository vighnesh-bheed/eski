package main

import "core:fmt"
import "core:sys/linux"
import ht "hashtype"
import st "settype"
import zt "zsettype"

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

direct_zset_key :: proc(buf: []u8, i: int) -> string {
	return fmt.bprintf(buf, "direct-zset-%d", i)
}

direct_zset_fill :: proc() {
	for i in 0 ..< 200 {
		buf: [32]u8
		key := direct_zset_key(buf[:], i)
		if i % 2 == 0 {
			storage_command(cmd_zadd, "ZADD", key, "1", "a", "2", "b", "3", "c")
		} else {
			storage_command(cmd_geoadd, "GEOADD", key, "13.361389", "38.115556", "Palermo", "15.087269", "37.502669", "Catania")
		}
	}
}

direct_zset_exact :: proc(key: string) -> bool {
	e := db_find(transmute([]u8)key)
	if e == nil || entry_type(e) != .Zset {
		return false
	}
	view: Object_View
	z := zset_of(e, &view)
	if entry_is_direct(e) {
		return e.kp.small.tag.val_form == FORM_PACKED && z.encoding == .Listpack && entry_object(e, .Zset) == nil && direct_value_bytes(rawptr(e.vp.ref.addr)) == zt.storage_memory(z)
	}
	return z.encoding == .Skiplist && z.acct == zt.memory_usage(z) && (z.sl.resize == nil || z.sl.resize.reg == db_cur.zctx)
}

direct_zset_census :: proc(label: string) -> (charged: int) {
	view: Object_View
	for i in 0 ..< 200 {
		buf: [32]u8
		key := direct_zset_key(buf[:], i)
		e := db_find(transmute([]u8)key)
		check(e != nil && entry_is_direct(e) && direct_zset_exact(key), label)
		check(zt.length(zset_of(e, &view)) >= 1, label)
		charged += direct_value_bytes(rawptr(e.vp.ref.addr))
	}
	check(db_cur.heap_bytes == charged && db_cur.heap_objs == 200, label)
	return
}

direct_zset_length :: proc(key: string) -> int {
	view: Object_View
	e := db_find(transmute([]u8)key)
	if e == nil {
		return 0
	}
	return zt.length(zset_of(e, &view))
}

direct_zset_stores :: proc() {
	storage_command(cmd_zadd, "ZADD", "store-a", "1", "x", "2", "y")
	storage_command(cmd_zadd, "ZADD", "store-b", "3", "y", "4", "z")
	storage_command(cmd_zunionstore, "ZUNIONSTORE", "store-a", "2", "store-a", "store-b")
	check(direct_zset_exact("store-a") && direct_zset_length("store-a") == 3, "ZUNIONSTORE into one of its sources attaches a direct result")
	storage_command(cmd_zinterstore, "ZINTERSTORE", "store-b", "2", "store-b", "store-a")
	check(direct_zset_exact("store-b") && direct_zset_length("store-b") == 2, "ZINTERSTORE into one of its sources attaches a direct result")
	storage_command(cmd_zdiffstore, "ZDIFFSTORE", "store-c", "2", "store-a", "store-b")
	check(direct_zset_exact("store-c") && direct_zset_length("store-c") == 1, "ZDIFFSTORE attaches a direct result")
	storage_command(cmd_zrangestore, "ZRANGESTORE", "store-a", "store-a", "0", "1")
	check(direct_zset_exact("store-a") && direct_zset_length("store-a") == 2, "ZRANGESTORE into its source attaches a direct result")
	storage_command(cmd_zdiffstore, "ZDIFFSTORE", "store-c", "2", "store-c", "store-c")
	check(db_find(transmute([]u8)string("store-c")) == nil, "an empty STORE result deletes its direct destination")
	storage_command(cmd_geoadd, "GEOADD", "store-geo", "13.361389", "38.115556", "Palermo", "15.087269", "37.502669", "Catania")
	storage_command(cmd_geosearchstore, "GEOSEARCHSTORE", "store-geo", "store-geo", "FROMLONLAT", "13.361389", "38.115556", "BYRADIUS", "200", "km")
	check(direct_zset_exact("store-geo") && direct_zset_length("store-geo") == 2, "GEOSEARCHSTORE into its source attaches a direct result")
	storage_command(cmd_georadius, "GEORADIUS", "store-geo", "15", "37", "200", "km", "STORE", "store-radius")
	check(direct_zset_exact("store-radius") && direct_zset_length("store-radius") >= 1, "GEORADIUS STORE attaches a direct result")
	storage_command(cmd_georadius, "GEORADIUS", "store-geo", "15", "37", "200", "km", "STOREDIST", "store-geo")
	check(direct_zset_exact("store-geo") && direct_zset_length("store-geo") >= 1, "GEORADIUS STOREDIST into its source attaches a direct result")
	storage_command(cmd_copy, "COPY", "store-b", "store-copy")
	check(direct_zset_exact("store-copy") && direct_zset_length("store-copy") == 2, "COPY duplicates a direct buffer")
	long := "0123456789012345678901234567890123456789012345678901234567890123456789"
	storage_command(cmd_zadd, "ZADD", "store-copy", "9", long)
	e := db_find(transmute([]u8)string("store-copy"))
	check(e.kp.small.tag.val_form == FORM_OBJECT && direct_zset_exact("store-copy") && direct_zset_length("store-copy") == 3, "a long member commits a new skiplist wrapper")
	storage_command(cmd_zrem, "ZREM", "store-copy", long)
	check(direct_zset_exact("store-copy") && direct_zset_length("store-copy") == 2, "a skiplist stays a wrapper after removals")
	response := storage_capture(cmd_zpopmin, 2, "ZPOPMIN", "store-b", "5")
	check(string(response) == "*4\r\n$1\r\ny\r\n$1\r\n8\r\n$1\r\nz\r\n$1\r\n8\r\n", "ZPOPMIN copies direct members before it commits and deletes")
	mem_free(raw_data(response))
	check(db_find(transmute([]u8)string("store-b")) == nil, "an emptied direct value is removed after its commit")
	storage_command(cmd_zadd, "ZADD", "store-int", "1", "100", "2", "x")
	response = storage_capture(cmd_bzpopmin, 2, "BZPOPMIN", "store-int", "0")
	check(string(response) == "*3\r\n$9\r\nstore-int\r\n$3\r\n100\r\n$1\r\n1\r\n", "BZPOPMIN serves an integer member from a direct value")
	mem_free(raw_data(response))
	check(direct_zset_exact("store-int") && direct_zset_length("store-int") == 1, "a served pop commits the remaining direct value")
	audit()
	storage_clear()
}

direct_zsets :: proc() {
	direct_zset_fill()
	direct_zset_census("direct sorted sets charge exactly their buffers")
	audit()
	cfg.dbfilename = "direct-zsets.rdb"
	parent := linux.getpid()
	pid, err := linux.fork()
	check(err == .NONE, "fork with direct sorted sets")
	if pid == 0 {
		persist_child_setup(parent)
		check(persist_rdb_save(), "child persists direct sorted sets")
		linux.exit_group(0)
	}
	storage_command(cmd_zadd, "ZADD", "direct-zset-0", "4", "d")
	storage_command(cmd_zrem, "ZREM", "direct-zset-1", "Palermo")
	storage_command(cmd_zincrby, "ZINCRBY", "direct-zset-2", "5", "a")
	storage_command(cmd_zpopmax, "ZPOPMAX", "direct-zset-4")
	storage_command(cmd_zremrangebyscore, "ZREMRANGEBYSCORE", "direct-zset-6", "2", "2")
	check(db_cur.heap_bytes == direct_zset_census("parent writes after the fork stay exact"), "parent writes after the fork stay exact")
	deadline := now_ns() + 5_000_000_000
	status: u32
	done := false
	for now_ns() < deadline {
		got, waiterr := linux.waitpid(pid, &status, {.WNOHANG}, nil)
		uncounted_check(waiterr == .NONE, "poll direct sorted set child")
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
	check(done && status == 0, "direct sorted set child completes")
	audit()
	payload := db_cur.heap_bytes
	db_flush_in(db_cur, false)
	check(storage_dead_payload == payload, "a flush hands every direct sorted set buffer to the dead queue")
	settle()
	audit()
	check(persist_rdb_load(false, false) == .Ok, "reload the direct sorted set snapshot")
	direct_zset_census("loaded sorted sets are direct with exact charges")
	check(direct_zset_length("direct-zset-0") == 3 && direct_zset_length("direct-zset-1") == 2 && direct_zset_length("direct-zset-4") == 3 && direct_zset_length("direct-zset-6") == 3, "the snapshot holds the pre-fork sorted sets")
	audit()
	db_flush_in(db_cur, true)
	settle()
	audit()
	direct_zset_fill()
	direct_zset_census("refilled direct sorted sets are exact")
	storage_clear()
	direct_zset_stores()
}

direct_zset_uncommitted :: proc() {
	storage_command(cmd_zadd, "ZADD", "guard", "1", "a")
	w: Zset_Write
	z := zset_write_open(&w, db_find(transmute([]u8)string("guard")))
	zt.add(z, 2, transmute([]u8)string("b"), {})
	zset_write_close(&w)
	fmt.println("an uncommitted sorted set guard closed unchecked")
}

direct_hash_key :: proc(buf: []u8, i: int) -> string {
	return fmt.bprintf(buf, "direct-hash-%d", i)
}

direct_hash_fill :: proc() {
	for i in 0 ..< 200 {
		buf: [32]u8
		key := direct_hash_key(buf[:], i)
		if i % 2 == 0 {
			storage_command(cmd_hset, "HSET", key, "a", "1", "b", "2", "c", "3")
		} else {
			storage_command(cmd_hincrby, "HINCRBY", key, "n", "7")
			storage_command(cmd_hsetnx, "HSETNX", key, "s", "text")
		}
	}
}

direct_hash_exact :: proc(key: string) -> bool {
	e := db_find(transmute([]u8)key)
	if e == nil || entry_type(e) != .Hash {
		return false
	}
	view: Object_View
	h := hash_of(e, &view)
	if entry_is_direct(e) {
		return e.kp.small.tag.val_form == FORM_PACKED && h.encoding == .Listpack && entry_object(e, .Hash) == nil && direct_value_bytes(rawptr(h.lp)) == ht.storage_memory(h)
	}
	return h.acct == ht.memory_usage(h) && (h.table == nil || h.table.resize == nil || h.table.resize.reg == db_cur.hreg)
}

direct_hash_census :: proc(label: string) -> (charged: int) {
	for i in 0 ..< 200 {
		buf: [32]u8
		key := direct_hash_key(buf[:], i)
		e := db_find(transmute([]u8)key)
		check(e != nil && entry_is_direct(e) && direct_hash_exact(key), label)
		charged += direct_value_bytes(rawptr(e.vp.ref.addr))
	}
	check(db_cur.heap_bytes == charged && db_cur.heap_objs == 200, label)
	return
}

direct_hash_length :: proc(key: string) -> int {
	view: Object_View
	e := db_find(transmute([]u8)key)
	return 0 if e == nil else ht.length(hash_of(e, &view))
}

direct_hashes :: proc() {
	direct_hash_fill()
	direct_hash_census("direct hashes charge exactly their buffers")
	audit()
	cfg.dbfilename = "direct-hashes.rdb"
	parent := linux.getpid()
	pid, err := linux.fork()
	check(err == .NONE, "fork with direct hashes")
	if pid == 0 {
		persist_child_setup(parent)
		check(persist_rdb_save(), "child persists direct hashes")
		linux.exit_group(0)
	}
	storage_command(cmd_hset, "HSET", "direct-hash-0", "d", "4")
	storage_command(cmd_hdel, "HDEL", "direct-hash-2", "a")
	storage_command(cmd_hincrbyfloat, "HINCRBYFLOAT", "direct-hash-1", "n", "0.5")
	check(db_cur.heap_bytes == direct_hash_census("parent hash writes after the fork stay exact"), "parent hash writes after the fork stay exact")
	deadline := now_ns() + 5_000_000_000
	status: u32
	done := false
	for now_ns() < deadline {
		got, waiterr := linux.waitpid(pid, &status, {.WNOHANG}, nil)
		uncounted_check(waiterr == .NONE, "poll direct hash child")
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
	check(done && status == 0, "direct hash child completes")
	audit()
	payload := db_cur.heap_bytes
	db_flush_in(db_cur, false)
	check(storage_dead_payload == payload, "a flush hands every direct hash buffer to the dead queue")
	settle()
	audit()
	check(persist_rdb_load(false, false) == .Ok, "reload the direct hash snapshot")
	direct_hash_census("loaded hashes are direct with exact charges")
	check(direct_hash_length("direct-hash-0") == 3 && direct_hash_length("direct-hash-2") == 3 && direct_hash_length("direct-hash-1") == 2, "the snapshot holds the pre-fork hashes")
	audit()
	storage_clear()
	direct_hash_deadlines()
}

direct_hash_deadlines :: proc() {
	storage_command(cmd_hset, "HSET", "volatile", "a", "1", "b", "2")
	check(direct_hash_exact("volatile") && entry_is_direct(db_find(transmute([]u8)string("volatile"))), "a small hash starts direct")
	storage_command(cmd_hpexpire, "HPEXPIRE", "volatile", "100000", "FIELDS", "1", "a")
	h := ht.Hash(entry_object(db_find(transmute([]u8)string("volatile")), .Hash))
	check(h != nil && ht.is_registered(h) && h.hfe.reg == db_cur.hreg && ht.key_ref(h) != nil && direct_hash_exact("volatile"), "a field deadline commits a heap object before the registry sees it")
	storage_command(cmd_hpersist, "HPERSIST", "volatile", "FIELDS", "1", "a")
	check(entry_object(db_find(transmute([]u8)string("volatile")), .Hash) == rawptr(h) && direct_hash_exact("volatile"), "a hash whose last deadline goes away stays an object")
	storage_command(cmd_hset, "HSET", "small", "f", "v")
	storage_command(cmd_copy, "COPY", "small", "copied")
	check(direct_hash_exact("copied") && entry_is_direct(db_find(transmute([]u8)string("copied"))), "COPY duplicates a direct hash buffer")
	long := "0123456789012345678901234567890123456789012345678901234567890123456789"
	storage_command(cmd_hset, "HSET", "copied", "g", long)
	check(direct_hash_exact("copied") && !entry_is_direct(db_find(transmute([]u8)string("copied"))) && direct_hash_length("copied") == 2, "a long value commits a new heap object")
	storage_command(cmd_hdel, "HDEL", "small", "f")
	check(db_find(transmute([]u8)string("small")) == nil, "an emptied direct hash is removed after its commit")
	storage_clear()
}

direct_hash_uncommitted :: proc() {
	storage_command(cmd_hset, "HSET", "guard", "a", "1")
	w: Hash_Write
	h := hash_write_open(&w, db_find(transmute([]u8)string("guard")))
	ht.set(h, transmute([]u8)string("b"), transmute([]u8)string("2"))
	hash_write_close(&w)
	fmt.println("an uncommitted hash guard closed unchecked")
}
