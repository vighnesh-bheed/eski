package main

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:testing"
import ow "owner"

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
live_cleanup :: proc(c: ^Conn, saved: Live_Saved) {
	c.db = &dbs[0]
	live_run(c, []string{"FT.DROPINDEX", "h"})
	live_run(c, []string{"FT.DROPINDEX", "j"})
	ft_cursor_shutdown()
	db_flush_all()
	stats_reset()
	runtime.heap_free(c.wbuf)
	srv.now_ms = saved.now
	search_live_work = {}
	search_live_whole = false
}

@(private = "file")
live_holds :: proc(t: ^testing.T, what: string, loc := #caller_location) -> bool {
	db := &dbs[0]
	good := true
	for index in search_visible(ow.SHARED_BOTTOM) {
		part := index.partitions[ow.SHARED_BOTTOM]
		if part == nil {
			continue
		}
		for name, id in part.data.docs.keys {
			at := db_deadline_in(db, transmute([]u8)name)
			if at == 0 {
				continue
			}
			held := false
			for entry in part.due {
				if entry.id == id && entry.at == at {
					held = true
					break
				}
			}
			if !held {
				testing.expectf(t, false, "seed %d, after %s: the index holds no deadline entry for %s (id %d, deadline %d)", LIVE_TEST_SEED, what, name, id, at, loc = loc)
				good = false
			}
		}
		for i in 1 ..< len(part.due) {
			if part.due[(i - 1) / 2].at > part.due[i].at {
				testing.expectf(t, false, "seed %d, after %s: the deadline entries are out of heap order at %d", LIVE_TEST_SEED, what, i, loc = loc)
				good = false
				break
			}
		}
		bound := 2 * len(part.data.docs.keys) + SEARCH_DUE_SLACK + 1
		if len(part.due) > bound {
			testing.expectf(t, false, "seed %d, after %s: %d deadline entries for %d documents", LIVE_TEST_SEED, what, len(part.due), len(part.data.docs.keys), loc = loc)
			good = false
		}
	}
	return good
}

@(private = "file")
live_counts :: proc(index_name: string, whole: bool) -> [3]int {
	index := search_find(index_name, ow.SHARED_BOTTOM)
	if index == nil {
		return {-1, -1, -1}
	}
	part := index.partitions[ow.SHARED_BOTTOM]
	if part == nil {
		return {0, 0, 0}
	}
	saved := search_live_whole
	search_live_whole = whole
	info := search_part_counts(index, part)
	search_live_whole = saved
	return {info.num_docs, info.num_terms, info.num_records}
}

@(private = "file")
live_same_at :: proc(t: ^testing.T, c: ^Conn, what: string, at: i64, loc := #caller_location) -> bool {
	queries := [?][]string {
		{"FT.SEARCH", "h", "*", "NOCONTENT", "LIMIT", "0", "400"},
		{"FT.SEARCH", "h", "alpha", "WITHSCORES", "NOCONTENT", "LIMIT", "0", "400"},
		{"FT.SEARCH", "h", "alpha|beta", "WITHSCORES", "LIMIT", "0", "5"},
		{"FT.SEARCH", "h", "@g:{red}", "NOCONTENT", "LIMIT", "0", "400"},
		{"FT.SEARCH", "h", "@n:[0 100]", "RETURN", "1", "t", "LIMIT", "0", "400"},
		{"FT.SEARCH", "h", "gamma", "SORTBY", "n", "LIMIT", "0", "400"},
		{"FT.SEARCH", "h", "*", "INKEYS", "3", "d:0", "d:1", "d:2", "NOCONTENT"},
		{"FT.AGGREGATE", "h", "*", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c", "SORTBY", "2", "@g", "ASC"},
		{"FT.TAGVALS", "h", "g"},
		{"FT.SEARCH", "j", "*", "NOCONTENT", "LIMIT", "0", "400"},
		{"FT.SEARCH", "j", "alpha", "WITHSCORES", "NOCONTENT", "LIMIT", "0", "400"},
		{"FT.SEARCH", "j", "@n:[0 100]", "LIMIT", "0", "400"},
		{"FT.AGGREGATE", "j", "*", "GROUPBY", "1", "@n", "REDUCE", "COUNT", "0", "AS", "c", "SORTBY", "2", "@n", "ASC"},
	}
	saved := srv.now_ms
	defer srv.now_ms = saved
	srv.now_ms = at
	good := true
	for query in queries {
		whole, _ := live_query(c, query[:], true)
		part, _ := live_query(c, query[:], false)
		if len(part) == 0 || part[0] == '-' {
			testing.expectf(t, false, "seed %d, after %s, clock %d: %v answered %q", LIVE_TEST_SEED, what, at - LIVE_T0, query, part, loc = loc)
			good = false
		}
		if whole != part {
			testing.expectf(t, false, "seed %d, after %s, clock %d: %v\nkeyspace: %q\nindex:    %q", LIVE_TEST_SEED, what, at - LIVE_T0, query, whole, part, loc = loc)
			good = false
		}
	}
	for name in ([?]string{"h", "j"}) {
		whole := live_counts(name, true)
		part := live_counts(name, false)
		if whole != part {
			testing.expectf(t, false, "seed %d, after %s, clock %d: counts of %s are %v from the keyspace and %v from the index", LIVE_TEST_SEED, what, at - LIVE_T0, name, whole, part, loc = loc)
			good = false
		}
	}
	return good
}

@(private = "file")
live_same :: proc(t: ^testing.T, c: ^Conn, what: string, loc := #caller_location) -> bool {
	offsets := [?]i64{0, 999, 1000, 1001, 2999, 3000, 3001, 4999, 5000, 5001, 6999, 7000, 7001, 500_000}
	good := live_same_at(t, c, what, srv.now_ms, loc)
	for offset in offsets {
		if LIVE_T0 + offset != srv.now_ms {
			good = live_same_at(t, c, what, LIVE_T0 + offset, loc) && good
		}
	}
	return good
}

@(private = "file")
live_step :: proc(t: ^testing.T, c: ^Conn, args: []string, loc := #caller_location) -> bool {
	reply := live_run(c, args)
	what := fmt.tprintf("%v", args[:min(len(args), 4)])
	if len(reply) == 0 || reply[0] == '-' {
		testing.expectf(t, false, "seed %d: %s answered %q", LIVE_TEST_SEED, what, reply, loc = loc)
		return false
	}
	held := live_holds(t, what, loc)
	return live_same(t, c, what, loc) && held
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
live_sweep :: proc() {
	db := &dbs[0]
	db_cur = db
	for round := 0; round < 64 && db.expires > 0; round += 1 {
		db_expire_scan(db, max(i64))
	}
	hash_expire_partition(db, hash_now())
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
