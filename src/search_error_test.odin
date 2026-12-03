package main

import "base:runtime"
import "core:strings"
import "core:testing"

@(private = "file")
error_run :: proc(c: ^Conn, args: []string) -> string {
	cmd := lookup_command(transmute([]u8)args[0])
	if cmd == nil {
		return "-no such command\r\n"
	}
	db_cur = c.db
	return strings.clone(set_test_call(c, cmd.handler, args), context.temp_allocator)
}

@(test)
search_query_error_text_is_sent_while_its_memory_lives :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 16}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer runtime.heap_free(c.wbuf)
	defer {
		error_run(&c, []string{"FT.DROPINDEX", "vx"})
		ft_cursor_shutdown()
		db_flush_all()
		stats_reset()
	}
	testing.expect_value(t, error_run(&c, []string{"FT.CREATE", "vx", "PREFIX", "1", "v:", "SCHEMA", "vec", "VECTOR", "FLAT", "6", "TYPE", "FLOAT32", "DIM", "2", "DISTANCE_METRIC", "L2", "n", "NUMERIC"}), "+OK\r\n")
	point := "\x00\x00\x80\x3f\x00\x00\x00\x40"
	for name in ([?]string{"v:1", "v:2", "v:3"}) {
		testing.expect_value(t, error_run(&c, []string{"HSET", name, "vec", point, "n", "4"}), ":2\r\n")
	}
	for _ in 0 ..< 3 {
		negative := error_run(&c, []string{"FT.SEARCH", "vx", "@vec:[VECTOR_RANGE -5 $v]", "PARAMS", "2", "v", point, "DIALECT", "2"})
		testing.expectf(t, strings.has_prefix(negative, "-") && strings.contains(negative, "negative radius (-5) given in a range query"), "a negative radius answered %q", negative)
		sorted := error_run(&c, []string{"FT.SEARCH", "vx", "@vec:[VECTOR_RANGE -5 $v] @n:[0 9]", "PARAMS", "2", "v", point, "SORTBY", "n", "ASC", "LIMIT", "0", "2", "DIALECT", "2"})
		testing.expectf(t, strings.contains(sorted, "negative radius (-5) given in a range query"), "a negative radius with SORTBY answered %q", sorted)
		short := error_run(&c, []string{"FT.SEARCH", "vx", "*=>[KNN 2 @vec $v]", "PARAMS", "2", "v", point[:4], "DIALECT", "2"})
		testing.expectf(t, strings.has_prefix(short, "-") && strings.contains(short, "query vector blob size (4) does not match index's expected size (8)."), "a short query vector answered %q", short)
	}
	good := error_run(&c, []string{"FT.SEARCH", "vx", "@vec:[VECTOR_RANGE 5 $v]", "PARAMS", "2", "v", point, "NOCONTENT", "DIALECT", "2"})
	testing.expectf(t, strings.has_prefix(good, "*4\r\n:3\r\n"), "a valid range answered %q", good)
}
