package main

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:testing"

LIVE_TEST_SEED :: 20261124

LIVE_T0 :: i64(1_800_000_000_000)

@(private = "file")
Live_Random :: struct {
	state: u64,
}

@(private = "file")
live_next :: proc(r: ^Live_Random, bound: int) -> int {
	r.state = r.state * 6364136223846793005 + 1442695040888963407
	return int((r.state >> 33) % u64(bound))
}

@(private = "file")
live_run :: proc(c: ^Conn, args: []string) -> string {
	cmd := lookup_command(transmute([]u8)args[0])
	if cmd == nil {
		return "-no such command\r\n"
	}
	db_cur = c.db
	return strings.clone(set_test_call(c, cmd.handler, args), context.temp_allocator)
}

@(private = "file")
live_query :: proc(c: ^Conn, args: []string, whole: bool) -> (reply: string, work: [Search_Live_Work]int) {
	saved := search_live_whole
	search_live_whole = whole
	search_live_work = {}
	reply = live_run(c, args)
	work = search_live_work
	search_live_whole = saved
	search_live_work = {}
	return
}

@(private = "file")
live_texts := [?]string{"alpha", "alpha beta", "beta gamma", "alpha gamma gamma", "delta", "alpha beta gamma delta"}

@(private = "file")
live_tags := [?]string{"red", "green", "blue"}

@(private = "file")
live_hash :: proc(c: ^Conn, key: string, i: int) -> string {
	return live_run(c, []string{"HSET", key, "t", live_texts[i % len(live_texts)], "g", live_tags[i % len(live_tags)], "n", fmt.tprintf("%d", i % 50)})
}

@(private = "file")
live_json :: proc(c: ^Conn, key: string, i: int) -> string {
	return live_run(c, []string{"JSON.SET", key, "$", fmt.tprintf("{{\"t\":\"%s\",\"n\":%d}}", live_texts[i % len(live_texts)], i % 50)})
}

@(private = "file")
live_create :: proc(t: ^testing.T, c: ^Conn) {
	testing.expect_value(t, live_run(c, []string{"FT.CREATE", "h", "PREFIX", "1", "d:", "SCHEMA", "t", "TEXT", "g", "TAG", "n", "NUMERIC"}), "+OK\r\n")
	testing.expect_value(t, live_run(c, []string{"FT.CREATE", "j", "ON", "JSON", "PREFIX", "1", "j:", "SCHEMA", "$.t", "AS", "t", "TEXT", "$.n", "AS", "n", "NUMERIC"}), "+OK\r\n")
}

@(private = "file")
Live_Saved :: struct {
	now: i64,
}

@(private = "file")
live_setup :: proc(t: ^testing.T, c: ^Conn, hashes, documents: int) -> Live_Saved {
	if len(dbs) == 0 {
		db_init()
	}
	saved := Live_Saved{srv.now_ms}
	srv.now_ms = LIVE_T0
	db_cur = &dbs[0]
	db_flush_all()
	c^ = Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 22}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	live_create(t, c)
	for i in 0 ..< hashes {
		live_hash(c, fmt.tprintf("d:%d", i), i)
	}
	for i in 0 ..< documents {
		live_json(c, fmt.tprintf("j:%d", i), i)
	}
	return saved
}

@(private = "file")
live_bulk :: proc(reply: string) -> string {
	end := strings.index(reply, "\r\n")
	if len(reply) < 4 || reply[0] != '$' || end < 0 {
		return ""
	}
	n, _ := strconv.parse_int(reply[1:end])
	return reply[end + 2:][:n]
}

@(private = "file")
live_lookups :: proc(t: ^testing.T, c: ^Conn, args: []string, loc := #caller_location) -> (whole, part: int) {
	old, old_work := live_query(c, args, true)
	new, new_work := live_query(c, args, false)
	if old != new {
		testing.expectf(t, false, "seed %d: %v\nkeyspace: %q\nindex:    %q", LIVE_TEST_SEED, args, old, new, loc = loc)
	}
	testing.expectf(t, len(new) > 0 && new[0] != '-', "seed %d: %v answered %q", LIVE_TEST_SEED, args, new, loc = loc)
	return old_work[.Lookups], new_work[.Lookups]
}

@(private = "file")
Live_Counts :: struct {
	bare, bare_whole:   int,
	ten, ten_whole:     int,
	twenty:             int,
	tags, tags_whole:   int,
	count, count_whole: int,
}
