package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "changelog"
import "hll"
import "rdb"

@(private = "file")
STANDBY_EPOCH :: "abababababababababababababababab"

@(private = "file")
STANDBY_NOW :: 1_800_000_000_000

@(private = "file")
Standby_Fixture :: struct {
	c: Conn,
	on: bool,
	state: changelog.Anchor,
	anchors: int,
	now, tick: i64,
}

@(private = "file")
standby_open :: proc(f: ^Standby_Fixture) {
	f.c = hash_test_setup()
	f.on, f.state, f.anchors = standby_on, standby_state, standby_anchors
	f.now, f.tick = srv.now_ms, hash_tick_due
	srv.now_ms = STANDBY_NOW
	standby_on = true
	standby_anchors = 1
	standby_state = {position = 5}
	standby_state.info.version = .Plain
	standby_state.info.epoch = 0xab
}

@(private = "file")
standby_close :: proc(f: ^Standby_Fixture) {
	standby_on, standby_state, standby_anchors = f.on, f.state, f.anchors
	srv.now_ms, hash_tick_due = f.now, f.tick
	db_cur = &dbs[0]
	hash_test_cleanup(&f.c)
}

@(private = "file")
run :: proc(f: ^Standby_Fixture, args: ..string) -> string {
	db_cur = f.c.db
	cmd := lookup_command(set_test_bytes(args[0]))
	return strings.clone(set_test_call(&f.c, cmd.handler, args), context.temp_allocator)
}

@(private = "file")
refused :: proc(f: ^Standby_Fixture, args: ..string) -> bool {
	argv := make([][]u8, len(args), context.temp_allocator)
	for arg, i in args {
		argv[i] = set_test_bytes(arg)
	}
	f.c.wlen = 0
	return persist_gate(&f.c, lookup_command(argv[0]), argv)
}

@(private = "file")
batch :: proc(commands: ..[]string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for command in commands {
		fmt.sbprintf(&b, "*%d\r\n", len(command))
		for word in command {
			fmt.sbprintf(&b, "$%d\r\n%s\r\n", len(word), word)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
apply :: proc(f: ^Standby_Fixture, position, db: int, payload: string, epoch := STANDBY_EPOCH, skew := 0) -> string {
	sum := int(changelog.crc32c(set_test_bytes(payload))) + skew
	return run(f, "CHANGELOG", "APPLY", epoch, fmt.tprintf("%d", position), fmt.tprintf("%d", db), fmt.tprintf("%d", sum), payload)
}

@(private = "file")
held :: proc(db: int, key: string) -> bool {
	exists, _ := db_key_state(&dbs[db], set_test_bytes(key))
	return exists
}

@(test)
the_gate_of_a_standby_refuses_exactly_the_writes :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Standby_Fixture
	standby_open(&f)
	defer standby_close(&f)
	owners := owners_on
	owners_on = true
	defer owners_on = owners
	refusals := 0
	for spec in cmd_specs {
		if spec.name == "FT.CONFIG|SET" || spec.name == "xgroup" || spec.name == "xgroup|help" || spec.name == "restore-asking" {
			continue
		}
		name, _, sub := strings.partition(spec.name, "|")
		no := refused(&f, name, sub if sub != "" else "x", "x")
		testing.expectf(t, no == (.Write in spec.flags), "%s: refused %v", spec.name, no)
		if no {
			refusals += 1
			testing.expect_value(t, string(f.c.wbuf[:f.c.wlen]), "-" + ERR_STANDBY + "\r\n")
		}
	}
	testing.expectf(t, refusals > 120, "%d commands were refused", refusals)
	for form in ([]string{"POPULATE", "reload", "LoadAof"}) {
		testing.expect(t, refused(&f, "DEBUG", form))
	}
	testing.expect(t, !refused(&f, "DEBUG", "DIGEST"))
	testing.expect(t, refused(&f, "OWNERS", "QUOTA", "u1", "LIMIT", "5"))
	testing.expect(t, refused(&f, "LABEL", "QUOTA", "U", "LIMIT", "5"))
	testing.expect(t, !refused(&f, "OWNERS", "QUOTA", "u1"))
	testing.expect(t, !refused(&f, "LABEL", "QUOTA", "U"))
	testing.expect(t, refused(&f, "EVAL", "#!lua\nreturn 1", "0"))
	testing.expect(t, !refused(&f, "EVAL", "#!lua flags=no-writes\nreturn 1", "0"))
	testing.expect(t, !refused(&f, "EVAL", "return 1", "0"))
	for name in ([]string{"label-levels", "label-compartments", "label-trust-levels", "owners"}) {
		testing.expect(t, standby_refuses_setting(name, set_test_bytes("x")))
	}
	testing.expect(t, standby_refuses_setting("appendonly", set_test_bytes("YES")))
	testing.expect(t, !standby_refuses_setting("appendonly", set_test_bytes("no")))
	testing.expect(t, !standby_refuses_setting("maxmemory", set_test_bytes("0")))
}

@(test)
an_apply_is_checked_before_it_touches_anything :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Standby_Fixture
	standby_open(&f)
	defer standby_close(&f)
	payload := batch({"SET", "k", "v"})
	testing.expect_value(t, apply(&f, 5, 0, payload, "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd"), "-" + ERR_STANDBY_EPOCH + "\r\n")
	testing.expect_value(t, apply(&f, 5, 0, payload, "abab"), "-" + ERR_STANDBY_EPOCH + "\r\n")
	for position in ([]int{4, 6, -5}) {
		testing.expect_value(t, apply(&f, position, 0, payload), "-ERR this standby expects position 5\r\n")
	}
	for db in ([]int{-2, len(dbs)}) {
		testing.expect_value(t, apply(&f, 5, db, payload), "-" + ERR_DB_RANGE + "\r\n")
	}
	testing.expect_value(t, apply(&f, 5, 0, payload, STANDBY_EPOCH, 1), "-" + ERR_STANDBY_CHECKSUM + "\r\n")
	testing.expect_value(t, apply(&f, 5, 0, ""), "-" + ERR_SYNTAX + "\r\n")
	testing.expect_value(t, run(&f, "CHANGELOG", "APPLY", STANDBY_EPOCH, "5", "zero", "1", payload), "-" + ERR_NOT_INT + "\r\n")
	testing.expect(t, !held(0, "k"))
	testing.expect_value(t, standby_state.position, u64(5))
	testing.expect_value(t, apply(&f, 5, -1, payload), ":6\r\n")
	testing.expect(t, held(0, "k"))
	standby_on = false
	testing.expect_value(t, apply(&f, 6, 0, payload), "-" + ERR_STANDBY_OFF + "\r\n")
}

@(test)
an_applied_record_leaves_the_state_of_its_command_alone :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Standby_Fixture
	standby_open(&f)
	defer standby_close(&f)
	stats: Cmd_Stats
	f.c.db = &dbs[3]
	stat_cur, store_no_touch, deny_blocking = &stats, true, false
	defer stat_cur, store_no_touch = nil, false
	dirty := pst.dirty
	payload := batch({"SET", "a", "1"}, {"MULTI"}, {"SET", "b", "2"}, {"SET", "c", "3"}, {"EXEC"}, {"SELECT", "4"}, {"SET", "d", "4"})
	testing.expect_value(t, apply(&f, 5, 2, payload), ":6\r\n")
	testing.expect(t, db_cur == &dbs[3] && f.c.db == &dbs[3])
	testing.expect(t, stat_cur == &stats && store_no_touch && !deny_blocking)
	testing.expect(t, !aof.loading && !pst.loading && !pst.dirty_explicit)
	testing.expect_value(t, pst.dirty - dirty, i64(4))
	testing.expect(t, held(2, "a") && held(2, "b") && held(2, "c") && held(4, "d"))
	testing.expect(t, !held(3, "a") && !held(2, "d"))
}

@(test)
a_standby_hides_expired_data_and_keeps_it_for_the_log :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Standby_Fixture
	standby_open(&f)
	defer standby_close(&f)
	past := fmt.tprintf("%d", STANDBY_NOW - 1000)
	payload := batch(
		{"SET", "gone", "1", "PXAT", past},
		{"SET", "live", "1"},
		{"HSET", "h", "f", "1", "g", "2"},
		{"HPEXPIREAT", "h", past, "FIELDS", "1", "f"},
		{"PFADD", "p", "a", "b", "c"},
	)
	testing.expect_value(t, apply(&f, 5, 0, payload), ":6\r\n")
	dirty := pst.dirty
	testing.expect_value(t, run(&f, "GET", "gone"), "$-1\r\n")
	testing.expect_value(t, run(&f, "EXISTS", "gone", "live"), ":1\r\n")
	testing.expect_value(t, run(&f, "HGET", "h", "f"), "$-1\r\n")
	testing.expect_value(t, run(&f, "HGET", "h", "g"), "$1\r\n2\r\n")
	testing.expect(t, !strings.contains(run(&f, "SCAN", "0", "COUNT", "100"), "gone"))
	for _ in 0 ..< 50 {
		testing.expect(t, run(&f, "RANDOMKEY") != "$4\r\ngone\r\n")
	}
	testing.expect_value(t, run(&f, "PFCOUNT", "p"), ":3\r\n")
	testing.expect_value(t, run(&f, "PFCOUNT", "p"), ":3\r\n")
	testing.expect(t, !hll.hll_cache_valid(db_find(set_test_bytes("p")).val))
	db_active_expire()
	hash_tick_due = 0
	hash_tick()
	testing.expect_value(t, pst.dirty, dirty)
	testing.expect(t, held(0, "gone"))
	payload = batch({"PERSIST", "gone"}, {"HPERSIST", "h", "FIELDS", "1", "f"}, {"PFCOUNT", "p"})
	testing.expect_value(t, apply(&f, 6, 0, payload), ":7\r\n")
	testing.expect_value(t, run(&f, "GET", "gone"), "$1\r\n1\r\n")
	testing.expect_value(t, run(&f, "HGET", "h", "f"), "$1\r\n1\r\n")
	testing.expect(t, hll.hll_cache_valid(db_find(set_test_bytes("p")).val))
	testing.expect_value(t, apply(&f, 7, 0, batch({"PEXPIREAT", "gone", past})), ":8\r\n")
	testing.expect(t, held(0, "gone"))
	standby_on = false
	testing.expect_value(t, run(&f, "GET", "gone"), "$-1\r\n")
	testing.expect(t, !held(0, "gone"))
}

@(test)
a_snapshot_of_a_standby_names_the_position_it_expects :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Standby_Fixture
	standby_open(&f)
	defer standby_close(&f)
	testing.expect_value(t, apply(&f, 5, 0, batch({"SET", "k", "v"})), ":6\r\n")
	followed := standby_state
	w: rdb.Writer
	rdb.writer_init_mem(&w, false, false)
	defer rdb.writer_destroy(&w)
	testing.expect(t, persist_write_rdb(&w))
	r: rdb.Reader
	rdb.reader_init_mem(&r, rdb.writer_bytes(&w), false)
	defer rdb.reader_destroy(&r)
	rdb.take(&r, 9)
	record := make([dynamic]u8, context.temp_allocator)
	for rdb.get_type(&r) == rdb.OPCODE_AUX {
		name, _ := rdb.get_string(&r, 0)
		value, _ := rdb.get_string(&r, 1)
		if string(name) == changelog.ANCHOR_FIELD {
			append(&record, ..value)
		}
	}
	standby_state, standby_anchors = {}, 0
	testing.expect(t, !standby_anchor_usable())
	standby_anchor_read(record[:])
	testing.expect(t, standby_anchor_usable())
	testing.expect_value(t, standby_state.info, followed.info)
	testing.expect_value(t, standby_state.position, u64(6))
	standby_state.info.flags = changelog.SCOPE_OWNERS
	testing.expect(t, !standby_anchor_usable())
	standby_anchor_read(record[:])
	testing.expect(t, !standby_anchor_usable())
	standby_anchors = 0
	record[20] ~= 1
	standby_anchor_read(record[:])
	testing.expect(t, !standby_anchor_usable())
}
