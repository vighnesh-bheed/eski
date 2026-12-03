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

@(test)
search_liveness_survives_every_deadline_command :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	c: Conn
	saved := live_setup(t, &c, 16, 8)
	defer live_cleanup(&c, saved)
	testing.expect(t, live_holds(t, "the setup"))
	testing.expect(t, live_same(t, &c, "the setup"))
	first := [?][]string {
		{"EXPIRE", "d:0", "1"},
		{"PEXPIRE", "d:1", "5000"},
		{"EXPIREAT", "d:2", "1800000001"},
		{"PEXPIREAT", "d:3", "1800000005000"},
		{"PEXPIRE", "d:1", "1000", "LT"},
		{"PEXPIRE", "d:1", "5000", "GT"},
		{"PEXPIRE", "d:4", "1000", "NX"},
		{"PEXPIRE", "d:4", "5000", "XX"},
		{"PERSIST", "d:0"},
		{"EXPIRE", "d:0", "1"},
		{"HSET", "d:0", "t", "alpha gamma"},
		{"HINCRBY", "d:1", "n", "2"},
		{"HDEL", "d:1", "g"},
		{"PEXPIRE", "j:0", "1000"},
		{"JSON.SET", "j:0", "$.t", "\"alpha delta\""},
		{"PEXPIRE", "j:1", "5000"},
		{"JSON.NUMINCRBY", "j:1", "$.n", "3"},
		{"PERSIST", "j:0"},
		{"PEXPIREAT", "j:2", "1800000001000"},
		{"JSON.DEL", "j:2", "$.t"},
		{"SET", "d:2", "plain", "PX", "1000"},
		{"SET", "d:2", "other", "KEEPTTL"},
		{"GETEX", "d:2", "PX", "5000"},
		{"GETEX", "d:2", "PERSIST"},
		{"SET", "d:2", "again", "EXAT", "1800000001"},
		{"SET", "d:2", "again", "PXAT", "1800000005000"},
		{"SET", "d:2", "again", "EX", "1"},
		{"GETDEL", "d:2"},
		{"HSET", "d:2", "t", "alpha beta", "g", "red", "n", "2"},
		{"PEXPIRE", "d:2", "3000"},
	}
	for step in first {
		if !live_step(t, &c, step[:]) {
			return
		}
	}
	payload := live_bulk(live_run(&c, []string{"DUMP", "d:3"}))
	testing.expect(t, len(payload) > 0, "DUMP gave no payload")
	second := [?][]string {
		{"RESTORE", "d:20", "1000", payload},
		{"RESTORE", "d:3", "0", payload, "REPLACE"},
		{"RESTORE", "d:21", "1800000005000", payload, "ABSTTL"},
		{"RESTORE", "d:4", "1000", payload, "REPLACE"},
		{"RENAME", "d:20", "d:22"},
		{"RENAME", "d:22", "x:1"},
		{"RENAME", "x:1", "d:23"},
		{"RENAME", "d:5", "d:23"},
		{"PEXPIRE", "d:6", "1000"},
		{"RENAME", "d:6", "d:7"},
		{"RENAMENX", "d:7", "d:24"},
		{"PEXPIRE", "d:8", "5000"},
		{"COPY", "d:8", "d:25"},
		{"COPY", "d:8", "d:9", "REPLACE"},
		{"COPY", "d:8", "d:26", "DB", "1"},
		{"MOVE", "d:8", "1"},
		{"SELECT", "1"},
		{"MOVE", "d:26", "0"},
		{"PEXPIRE", "d:8", "1000"},
		{"COPY", "d:8", "d:27", "DB", "0"},
		{"SELECT", "0"},
		{"SWAPDB", "0", "1"},
		{"SWAPDB", "0", "1"},
		{"PEXPIRE", "j:3", "3000"},
		{"RENAME", "j:3", "j:20"},
		{"COPY", "j:20", "j:21"},
		{"MOVE", "j:21", "1"},
		{"HEXPIRE", "d:10", "1", "FIELDS", "1", "t"},
		{"HPEXPIRE", "d:10", "5000", "FIELDS", "1", "g"},
		{"HPEXPIREAT", "d:11", "1800000001000", "FIELDS", "3", "t", "g", "n"},
		{"HEXPIREAT", "d:12", "1800000001", "FIELDS", "1", "t"},
		{"HPERSIST", "d:10", "FIELDS", "1", "t"},
		{"HPEXPIRE", "d:10", "1000", "FIELDS", "2", "t", "n"},
		{"HSET", "d:10", "t", "beta delta"},
		{"HDEL", "d:12", "t"},
		{"PEXPIRE", "d:11", "5000"},
		{"RENAME", "d:11", "d:28"},
		{"COPY", "d:28", "d:29"},
		{"HPEXPIRE", "d:29", "3000", "FIELDS", "1", "g"},
		{"DEL", "d:13"},
		{"UNLINK", "d:0"},
		{"PEXPIRE", "d:14", "1000"},
		{"PEXPIRE", "d:15", "1000"},
		{"FT.ALTER", "h", "SCHEMA", "ADD", "extra", "TAG"},
	}
	for step in second {
		if !live_step(t, &c, step[:]) {
			return
		}
	}
	testing.expect_value(t, live_run(&c, []string{"FT.DROPINDEX", "j"}), "+OK\r\n")
	testing.expect_value(t, live_run(&c, []string{"FT.CREATE", "j", "ON", "JSON", "PREFIX", "1", "j:", "SCHEMA", "$.t", "AS", "t", "TEXT", "$.n", "AS", "n", "NUMERIC"}), "+OK\r\n")
	testing.expect(t, live_holds(t, "the JSON index created again"))
	testing.expect(t, live_same(t, &c, "the JSON index created again"))
	srv.now_ms = LIVE_T0 + 2000
	lazy := [?][]string {
		{"HGET", "d:14", "t"},
		{"EXISTS", "d:15"},
		{"HGET", "d:10", "n"},
		{"HLEN", "d:28"},
		{"JSON.GET", "j:2"},
	}
	for step in lazy {
		if !live_step(t, &c, step[:]) {
			return
		}
	}
	live_sweep()
	testing.expect(t, live_holds(t, "an expiry sweep at 2000"))
	testing.expect(t, live_same(t, &c, "an expiry sweep at 2000"))
	later := [?][]string {
		{"HSET", "d:40", "t", "alpha", "g", "blue", "n", "4"},
		{"PEXPIRE", "d:40", "1000"},
		{"HSET", "d:41", "t", "beta", "g", "red", "n", "5"},
		{"HPEXPIRE", "d:41", "1000", "FIELDS", "1", "t"},
		{"JSON.SET", "j:40", "$", "{\"t\":\"alpha\",\"n\":6}"},
		{"PEXPIRE", "j:40", "1000"},
	}
	for step in later {
		if !live_step(t, &c, step[:]) {
			return
		}
	}
	srv.now_ms = LIVE_T0 + 6000
	live_sweep()
	testing.expect(t, live_holds(t, "an expiry sweep at 6000"))
	testing.expect(t, live_same(t, &c, "an expiry sweep at 6000"))
	testing.expect_value(t, live_run(&c, []string{"FLUSHDB"}), "+OK\r\n")
	live_create(t, &c)
	testing.expect(t, live_same(t, &c, "FLUSHDB"))
	for i in 0 ..< 6 {
		live_hash(&c, fmt.tprintf("d:%d", i), i)
		live_json(&c, fmt.tprintf("j:%d", i), i)
	}
	flushed := [?][]string {
		{"PEXPIRE", "d:0", "1000"},
		{"PEXPIRE", "j:0", "1000"},
		{"HPEXPIRE", "d:1", "1000", "FIELDS", "1", "t"},
	}
	for step in flushed {
		if !live_step(t, &c, step[:]) {
			return
		}
	}
	testing.expect_value(t, live_run(&c, []string{"FLUSHALL"}), "+OK\r\n")
	live_create(t, &c)
	testing.expect(t, live_same(t, &c, "FLUSHALL"))
	last := [?][]string {
		{"HSET", "d:0", "t", "alpha", "g", "red", "n", "1"},
		{"PEXPIRE", "d:0", "1000"},
		{"JSON.SET", "j:0", "$", "{\"t\":\"alpha\",\"n\":1}"},
		{"PEXPIRE", "j:0", "1000"},
	}
	for step in last {
		if !live_step(t, &c, step[:]) {
			return
		}
	}
}

@(test)
search_liveness_survives_a_seeded_run :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	c: Conn
	saved := live_setup(t, &c, 40, 15)
	defer live_cleanup(&c, saved)
	r := Live_Random{LIVE_TEST_SEED}
	spans := [?]int{1000, 3000, 5000, 7000, 400_000}
	fields := [?]string{"t", "g", "n"}
	for step in 0 ..< 700 {
		free_all(context.temp_allocator)
		hash := fmt.tprintf("d:%d", live_next(&r, 48))
		other := fmt.tprintf("d:%d", live_next(&r, 48))
		document := fmt.tprintf("j:%d", live_next(&r, 20))
		span := fmt.tprintf("%d", LIVE_T0 + i64(spans[live_next(&r, len(spans))]))
		field := fields[live_next(&r, len(fields))]
		args: []string
		switch live_next(&r, 24) {
		case 0, 1, 2:
			live_hash(&c, hash, live_next(&r, 300))
			args = []string{"HSET", hash, "t", live_texts[live_next(&r, len(live_texts))]}
		case 3, 4, 5:
			args = []string{"PEXPIREAT", hash, span}
		case 6:
			args = []string{"PERSIST", hash}
		case 7:
			args = []string{"DEL", hash, document}
		case 8:
			args = []string{"RENAME", hash, other}
		case 9:
			args = []string{"COPY", hash, other, "REPLACE"}
		case 10, 11:
			args = []string{"HPEXPIREAT", hash, span, "FIELDS", "1", field}
		case 12:
			args = []string{"HPEXPIREAT", hash, span, "FIELDS", "3", "t", "g", "n"}
		case 13:
			args = []string{"HPERSIST", hash, "FIELDS", "1", field}
		case 14, 15:
			live_json(&c, document, live_next(&r, 300))
			args = []string{"PEXPIREAT", document, span}
		case 16:
			args = []string{"PERSIST", document}
		case 17:
			args = []string{"SET", hash, "plain", "PXAT", span}
		case 18:
			args = []string{"MOVE", hash, "1"}
		case 19:
			live_run(&c, []string{"SELECT", "1"})
			live_run(&c, []string{"MOVE", other, "0"})
			args = []string{"SELECT", "0"}
		case 20:
			live_run(&c, []string{"SWAPDB", "0", "1"})
			args = []string{"SWAPDB", "0", "1"}
		case 21:
			srv.now_ms += i64(live_next(&r, 3) * 500)
			args = []string{"HGET", hash, field}
		case 22:
			srv.now_ms += i64(live_next(&r, 3) * 500)
			live_sweep()
			args = []string{"EXISTS", hash}
		case 23:
			args = []string{"HDEL", hash, field}
		}
		reply := live_run(&c, args)
		what := fmt.tprintf("step %d %v", step, args[:min(len(args), 4)])
		if len(reply) == 0 {
			testing.expectf(t, false, "seed %d: %s gave no reply", LIVE_TEST_SEED, what)
			return
		}
		if !live_holds(t, what) {
			return
		}
		if step % 5 == 0 {
			good := live_same_at(t, &c, what, srv.now_ms)
			good = live_same_at(t, &c, what, srv.now_ms + 1000) && good
			good = live_same_at(t, &c, what, srv.now_ms + 1001) && good
			good = live_same_at(t, &c, what, srv.now_ms + 3001) && good
			good = live_same_at(t, &c, what, LIVE_T0 + 500_000) && good
			if !good {
				return
			}
		}
	}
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

@(private = "file")
live_measure :: proc(t: ^testing.T, documents: int) -> (out: Live_Counts) {
	c: Conn
	saved := live_setup(t, &c, documents, 0)
	defer live_cleanup(&c, saved)
	for i in 0 ..< documents {
		key := fmt.tprintf("d:%d", i)
		if i % 2 == 0 {
			live_run(&c, []string{"PEXPIRE", key, "900000"})
		} else if i % 4 == 1 {
			live_run(&c, []string{"HPEXPIRE", key, "900000", "FIELDS", "1", "g"})
		}
	}
	testing.expect(t, live_holds(t, "the load"))
	out.bare_whole, out.bare = live_lookups(t, &c, []string{"FT.SEARCH", "h", "alpha", "NOCONTENT", "LIMIT", "0", "10"})
	out.ten_whole, out.ten = live_lookups(t, &c, []string{"FT.SEARCH", "h", "alpha", "LIMIT", "0", "10"})
	_, out.twenty = live_lookups(t, &c, []string{"FT.SEARCH", "h", "alpha", "LIMIT", "0", "20"})
	out.tags_whole, out.tags = live_lookups(t, &c, []string{"FT.TAGVALS", "h", "g"})
	out.count_whole, out.count = live_lookups(t, &c, []string{"FT.SEARCH", "h", "@n:[0 100]", "LIMIT", "0", "0"})
	return
}

@(test)
search_lookups_follow_the_reply_not_the_candidates :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	small := live_measure(t, 300)
	large := live_measure(t, 3000)
	fmt.printf("search liveness, keyspace lookups per query (keyspace judgement -> index judgement), 300 and 3000 documents, two in three hold alpha, every second key and every fourth hash timed:\n")
	fmt.printf("  alpha NOCONTENT LIMIT 0 10: %d -> %d and %d -> %d\n", small.bare_whole, small.bare, large.bare_whole, large.bare)
	fmt.printf("  alpha LIMIT 0 10: %d -> %d and %d -> %d\n", small.ten_whole, small.ten, large.ten_whole, large.ten)
	fmt.printf("  alpha LIMIT 0 20: -> %d and -> %d\n", small.twenty, large.twenty)
	fmt.printf("  FT.TAGVALS: %d -> %d and %d -> %d\n", small.tags_whole, small.tags, large.tags_whole, large.tags)
	fmt.printf("  numeric range LIMIT 0 0: %d -> %d and %d -> %d\n", small.count_whole, small.count, large.count_whole, large.count)
	testing.expect_value(t, small.bare, 0)
	testing.expect_value(t, large.bare, 0)
	testing.expect_value(t, large.tags, 0)
	testing.expect_value(t, large.count, 0)
	testing.expect_value(t, large.ten, small.ten)
	testing.expect_value(t, large.twenty, small.twenty)
	testing.expect(t, small.ten > 0 && small.ten <= 30, "a returned row costs at most three lookups")
	testing.expect_value(t, small.twenty, 2 * small.ten)
	testing.expect(t, small.bare_whole >= 300 + 200, "the keyspace judgement looks every document and every candidate up")
	testing.expect(t, large.bare_whole >= 3000 + 2000, "the keyspace judgement looks every document and every candidate up")
	testing.expect(t, large.tags_whole >= 3000)
	testing.expect(t, large.count_whole >= 3000 + 3000)
}

@(test)
search_stale_deadlines_cost_one_lookup_each_once :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	c: Conn
	saved := live_setup(t, &c, 200, 0)
	defer live_cleanup(&c, saved)
	for i in 0 ..< 200 {
		live_run(&c, []string{"PEXPIRE", fmt.tprintf("d:%d", i), "1000"})
	}
	for i in 0 ..< 150 {
		live_run(&c, []string{"PERSIST", fmt.tprintf("d:%d", i)})
	}
	for i in 150 ..< 200 {
		live_run(&c, []string{"PEXPIRE", fmt.tprintf("d:%d", i), "900000"})
	}
	testing.expect(t, live_holds(t, "the load"))
	srv.now_ms = LIVE_T0 + 2000
	query := []string{"FT.SEARCH", "h", "alpha", "NOCONTENT", "LIMIT", "0", "10"}
	first, first_work := live_query(&c, query, false)
	second, second_work := live_query(&c, query, false)
	whole, _ := live_query(&c, query, true)
	testing.expect_value(t, first, whole)
	testing.expect_value(t, second, whole)
	testing.expect_value(t, first_work[.Popped], 200)
	testing.expect_value(t, first_work[.Lookups], 200)
	testing.expect_value(t, second_work[.Popped], 0)
	testing.expect_value(t, second_work[.Lookups], 0)
	for round in 0 ..< 5000 {
		live_run(&c, []string{"PEXPIRE", "d:7", fmt.tprintf("%d", 900_000 + round)})
	}
	testing.expect(t, live_holds(t, "5000 deadline writes on one key"))
	testing.expect(t, live_same(t, &c, "5000 deadline writes on one key"))
}

@(test)
search_liveness_falls_back_when_the_field_registry_cannot_answer :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	c: Conn
	saved := live_setup(t, &c, 3, 0)
	defer live_cleanup(&c, saved)
	for i in 0 ..< 200 {
		key := fmt.tprintf("x:%d", i)
		live_run(&c, []string{"HSET", key, "t", "alpha", "g", "red"})
		live_run(&c, []string{"HPEXPIRE", key, "1000", "FIELDS", "1", "g"})
	}
	live_run(&c, []string{"HPEXPIRE", "d:1", "3000", "FIELDS", "1", "t"})
	query := []string{"FT.SEARCH", "h", "alpha", "NOCONTENT", "LIMIT", "0", "10"}
	srv.now_ms = LIVE_T0 + 2000
	reply, work := live_query(&c, query, false)
	whole, _ := live_query(&c, query, true)
	testing.expect_value(t, reply, whole)
	testing.expect_value(t, work[.Registry], 3 + SEARCH_DUE_SLACK)
	testing.expect_value(t, work[.Lookups], 3)
	testing.expect(t, live_same(t, &c, "200 lapsed hashes outside the index"))
}

@(test)
search_deadline_hook_costs_nothing_for_keys_no_index_holds :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	c: Conn
	saved := live_setup(t, &c, 400, 40)
	defer live_cleanup(&c, saved)
	testing.expect_value(t, live_run(&c, []string{"RPUSH", "d:list", "x"}), ":1\r\n")
	testing.expect_value(t, live_run(&c, []string{"SADD", "d:set", "x"}), ":1\r\n")
	testing.expect_value(t, live_run(&c, []string{"ZADD", "j:zset", "1", "x"}), ":1\r\n")
	testing.expect_value(t, live_run(&c, []string{"SET", "d:string", "v"}), "+OK\r\n")
	testing.expect_value(t, live_run(&c, []string{"HSET", "other:1", "t", "alpha"}), ":1\r\n")
	testing.expect_value(t, live_run(&c, []string{"HSET", "j:hash", "t", "alpha"}), ":1\r\n")
	testing.expect_value(t, live_run(&c, []string{"JSON.SET", "other:2", "$", "{\"t\":\"alpha\"}"}), "+OK\r\n")
	testing.expect_value(t, live_run(&c, []string{"JSON.SET", "d:json", "$", "{\"t\":\"alpha\"}"}), "+OK\r\n")
	outside := [?]string{"d:list", "d:set", "j:zset", "d:string", "other:1", "j:hash", "other:2", "d:json"}
	commands := [?][]string{{"PEXPIRE", "", "900000"}, {"EXPIRE", "", "900"}, {"PEXPIREAT", "", "1800000950000"}}
	for key in outside {
		for command in commands {
			args := []string{command[0], key, command[2]}
			search_live_work = {}
			reply := live_run(&c, args)
			w := search_live_work
			testing.expectf(t, reply == ":1\r\n", "%v answered %q", args, reply)
			testing.expectf(t, w[.Allocated] == 0 && w[.Sought] == 0 && w[.Pushed] == 0 && w[.Lookups] == 0,
				"%v on a key no index holds: %d allocations, %d document lookups, %d pushes, %d keyspace lookups", args, w[.Allocated], w[.Sought], w[.Pushed], w[.Lookups])
		}
	}
	search_live_work = {}
	testing.expect_value(t, live_run(&c, []string{"PEXPIRE", "d:1", "900000"}), ":1\r\n")
	testing.expect_value(t, search_live_work[.Sought], 1)
	testing.expect_value(t, search_live_work[.Pushed], 1)
	search_live_work = {}
	testing.expect_value(t, live_run(&c, []string{"PEXPIRE", "j:1", "900000"}), ":1\r\n")
	testing.expect_value(t, search_live_work[.Sought], 1)
	testing.expect_value(t, search_live_work[.Pushed], 1)
	for i in 0 ..< 200 {
		live_run(&c, []string{"PEXPIRE", fmt.tprintf("d:%d", 2 * i), "900000"})
	}
	testing.expect(t, live_holds(t, "deadline writes on indexed and other keys"))
	testing.expect(t, live_same(t, &c, "deadline writes on indexed and other keys"))
	index := search_find("h", ow.SHARED_BOTTOM)
	part := index.partitions[ow.SHARED_BOTTOM]
	timed := 0
	for name in part.data.docs.keys {
		timed += int(db_deadline_in(&dbs[0], transmute([]u8)name) != 0)
	}
	fmt.printf("deadline heap of a partition: %d documents, %d with a deadline, %d entries of %d bytes, room for %d entries; the rule allows %d entries before a rebuild\n",
		len(part.data.docs.keys), timed, len(part.due), size_of(Search_Due), cap(part.due), 2 * len(part.data.docs.keys) + SEARCH_DUE_SLACK)
	for round in 0 ..< 3000 {
		live_run(&c, []string{"PEXPIRE", fmt.tprintf("d:%d", 2 * (round % 200)), fmt.tprintf("%d", 900_001 + round)})
	}
	fmt.printf("deadline heap after 3000 more deadline writes on the same 200 keys: %d entries, room for %d entries\n", len(part.due), cap(part.due))
	testing.expect(t, live_holds(t, "3000 more deadline writes"))
}
