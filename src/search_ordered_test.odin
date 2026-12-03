package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import fi "ftindex"

WALK_TEST_SEED :: 20261124

@(private = "file")
Walk_Random :: struct {
	state: u64,
}

@(private = "file")
walk_next :: proc(r: ^Walk_Random, bound: int) -> int {
	r.state = r.state * 6364136223846793005 + 1442695040888963407
	return int((r.state >> 33) % u64(bound))
}

@(private = "file")
Walk_Work :: struct {
	engine:    [fi.Execute_Work]int,
	plain:     [Search_Plain_Work]int,
	documents: int,
	rows:      int,
}

@(private = "file")
walk_run :: proc(c: ^Conn, args: []string) -> string {
	cmd := lookup_command(transmute([]u8)args[0])
	if cmd == nil {
		return "-no such command\r\n"
	}
	db_cur = c.db
	return strings.clone(set_test_call(c, cmd.handler, args), context.temp_allocator)
}

@(private = "file")
walk_query :: proc(c: ^Conn, args: []string, whole: bool) -> (reply: string, work: Walk_Work) {
	saved := search_work_whole
	search_work_whole = whole
	search_work = {}
	search_plain_work = {}
	fi.execute_work = {}
	reply = walk_run(c, args)
	work = {fi.execute_work, search_plain_work, search_work[.Documents], search_work[.Rows]}
	search_work_whole = saved
	search_work = {}
	search_plain_work = {}
	fi.execute_work = {}
	return
}

@(private = "file")
walk_both :: proc(t: ^testing.T, c: ^Conn, args: []string, loc := #caller_location) -> (whole, part: Walk_Work) {
	old, new: string
	old, whole = walk_query(c, args, true)
	new, part = walk_query(c, args, false)
	if old != new {
		testing.expectf(t, false, "seed %d: %v\nwhole: %q\nwalk:  %q", WALK_TEST_SEED, args, old, new, loc = loc)
	}
	return
}

@(private = "file")
walk_words := [?]string{"alpha", "alpha beta", "beta gamma", "alpha gamma gamma", "delta", "alpha beta gamma delta"}

@(private = "file")
walk_numbers := [?]string{"0", "-0", "1", "2", "3", "5", "8", "13", "21", "34", "2.5", "-7", "1e2", "0.1", "9007199254740993", "inf", "-inf", "34.0", "3e0"}

@(private = "file")
walk_json_numbers := [?]string{"0", "-0.0", "1", "2", "3", "5", "8", "13", "21", "34", "2.5", "-7", "1e2", "0.1", "9007199254740993", "1e300", "-1e300", "34.0", "3e0"}

@(private = "file")
walk_hash :: proc(c: ^Conn, r: ^Walk_Random, i: int) {
	key := fmt.tprintf("o:%d", i)
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "HSET", key, "t", walk_words[walk_next(r, len(walk_words))], "g", fmt.tprintf("t%d", i % 5))
	if walk_next(r, 12) != 0 {
		append(&args, "n", walk_numbers[walk_next(r, len(walk_numbers))])
	}
	if walk_next(r, 3) != 0 {
		append(&args, "m", fmt.tprintf("%d", walk_next(r, 1000)))
	}
	walk_run(c, args[:])
}

@(private = "file")
walk_json :: proc(c: ^Conn, r: ^Walk_Random, i: int, many: bool) {
	key := fmt.tprintf("j:%d", i)
	text := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&text, "{{\"t\":\"%s\",\"g\":\"t%d\"", walk_words[walk_next(r, len(walk_words))], i % 5)
	if walk_next(r, 12) != 0 {
		fmt.sbprintf(&text, ",\"n\":%s", walk_json_numbers[walk_next(r, len(walk_json_numbers))])
	}
	if walk_next(r, 3) != 0 {
		fmt.sbprintf(&text, ",\"m\":%d", walk_next(r, 1000))
	}
	if many {
		switch walk_next(r, 5) {
		case 0:
			fmt.sbprintf(&text, ",\"v\":[%d,%d]", walk_next(r, 50), walk_next(r, 50))
		case 1:
			fmt.sbprintf(&text, ",\"v\":[null,%d]", walk_next(r, 50))
		case 2:
			fmt.sbprintf(&text, ",\"v\":[%d]", walk_next(r, 50))
		case 3:
			fmt.sbprintf(&text, ",\"v\":%d", walk_next(r, 50))
		case:
		}
	} else if walk_next(r, 4) != 0 {
		fmt.sbprintf(&text, ",\"v\":[%d]", walk_next(r, 50))
	}
	strings.write_string(&text, "}")
	walk_run(c, []string{"JSON.SET", key, "$", strings.to_string(text)})
}

@(private = "file")
walk_setup :: proc(t: ^testing.T, c: ^Conn, r: ^Walk_Random, n: int, many: bool) -> i64 {
	if len(dbs) == 0 {
		db_init()
	}
	saved := srv.now_ms
	srv.now_ms = 1_800_000_000_000
	db_cur = &dbs[0]
	db_flush_all()
	c^ = Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 22}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	testing.expect_value(t, walk_run(c, []string{"FT.CREATE", "oh", "PREFIX", "1", "o:", "SCHEMA", "t", "TEXT", "g", "TAG", "n", "NUMERIC", "SORTABLE", "m", "NUMERIC"}), "+OK\r\n")
	testing.expect_value(t, walk_run(c, []string{"FT.CREATE", "oj", "ON", "JSON", "PREFIX", "1", "j:", "SCHEMA", "$.t", "AS", "t", "TEXT", "$.g", "AS", "g", "TAG", "$.n", "AS", "n", "NUMERIC", "$.m", "AS", "m", "NUMERIC", "$.v[*]", "AS", "v", "NUMERIC"}), "+OK\r\n")
	for i in 0 ..< n {
		walk_hash(c, r, i)
		walk_json(c, r, i, many)
	}
	return saved
}

@(private = "file")
walk_queries := [?]string{"*", "alpha", "@g:{t1}", "@n:[2 21]", "alpha @g:{t2}", "@n:[1 40] @g:{t1}", "-alpha", "alpha|delta", "@m:[100 600]", "@n:[(3 +inf]", "@n:[-inf 5] beta", "nothing"}

@(private = "file")
walk_limits := [?][2]string{{"0", "10"}, {"5", "10"}, {"0", "1"}, {"37", "5"}, {"0", "1000"}, {"190", "20"}, {"0", "0"}, {"3", "0"}}

@(private = "file")
walk_round :: proc(t: ^testing.T, c: ^Conn, r: ^Walk_Random, n, queries: int, total: ^Walk_Work) {
	fields := [?]string{"n", "m", "v"}
	for _ in 0 ..< queries {
		args := make([dynamic]string, context.temp_allocator)
		json := walk_next(r, 2) == 0
		append(&args, "FT.SEARCH", "oj" if json else "oh", walk_queries[walk_next(r, len(walk_queries))])
		field := fields[walk_next(r, 3 if json else 2)]
		if walk_next(r, 8) != 0 {
			append(&args, "SORTBY", field, "ASC" if walk_next(r, 2) == 0 else "DESC")
		}
		switch walk_next(r, 5) {
		case 0:
			append(&args, "NOCONTENT")
		case 1:
			append(&args, "NOCONTENT", "WITHSORTKEYS")
		case 2:
			append(&args, "RETURN", "2", "n", "m")
		case 3:
			append(&args, "WITHSORTKEYS")
		case:
		}
		if walk_next(r, 12) == 0 {
			append(&args, "INKEYS", "3", fmt.tprintf("%s:%d", "j" if json else "o", walk_next(r, n)), fmt.tprintf("%s:%d", "j" if json else "o", walk_next(r, n)), "o:none")
		}
		if walk_next(r, 10) != 0 {
			limit := walk_limits[walk_next(r, len(walk_limits))]
			append(&args, "LIMIT", limit[0], limit[1])
		}
		if walk_next(r, 3) == 0 {
			append(&args, "DIALECT", fmt.tprintf("%d", 1 + walk_next(r, 4)))
		}
		_, part := walk_both(t, c, args[:])
		for kind in fi.Execute_Work {
			total.engine[kind] += part.engine[kind]
		}
		for kind in Search_Plain_Work {
			total.plain[kind] += part.plain[kind]
		}
	}
}

@(private = "file")
Walk_Shape :: struct {
	name:  string,
	args:  []string,
	whole: [2]Walk_Work,
	part:  [2]Walk_Work,
}

@(private = "file")
walk_map_bytes :: proc(m: $M/map[$K]$V) -> int {
	if cap(m) == 0 {
		return 0
	}
	return int(runtime.map_total_allocation_size(uintptr(cap(m)), runtime.map_info(M)))
}
