package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"

SCAN_ORDER_TEST_SEED :: u64(20261216)

SCAN_ORDER_QUERIES :: 64

@(private = "file")
scan_order_vector :: proc(state: ^u64) -> [8]f32 {
	v: [8]f32
	for &x in v {
		state^ = state^ * 6364136223846793005 + 1442695040888963407
		x = f32(state^ >> 40) / f32(1 << 24)
	}
	return v
}

@(private = "file")
scan_order_create :: proc(t: ^testing.T, c: ^Conn, name: string) -> bool {
	return testing.expect_value(t, set_test_call(c, cmd_ft_create, []string{"FT.CREATE", name, "PREFIX", "1", "so:", "SCHEMA", "v", "VECTOR", "HNSW", "10", "TYPE", "FLOAT32", "DIM", "8", "DISTANCE_METRIC", "L2", "M", "4", "EF_CONSTRUCTION", "10"}), "+OK\r\n")
}

@(private = "file")
scan_order_answers :: proc(c: ^Conn, name, ef: string) -> []string {
	out := make([]string, SCAN_ORDER_QUERIES + 1, context.temp_allocator)
	out[0] = strings.clone(set_test_call(c, cmd_ft_search, []string{"FT.SEARCH", name, "*", "NOCONTENT", "LIMIT", "0", "4096", "DIALECT", "4"}), context.temp_allocator)
	state := SCAN_ORDER_TEST_SEED ~ 1
	knn := fmt.tprintf("*=>[KNN 10 @v $q EF_RUNTIME %s AS d]", ef)
	for i in 1 ..= SCAN_ORDER_QUERIES {
		q := scan_order_vector(&state)
		out[i] = strings.clone(set_test_call(c, cmd_ft_search, []string{"FT.SEARCH", name, knn, "PARAMS", "2", "q", string(([^]u8)(&q)[:size_of(q)]), "SORTBY", "d", "RETURN", "1", "d", "DIALECT", "2"}), context.temp_allocator)
	}
	return out
}

@(private = "file")
scan_order_differ :: proc(a, b: []string) -> (count, first, at: int) {
	first = -1
	for answer, i in a {
		if answer == b[i] {
			continue
		}
		count += 1
		if first < 0 {
			first = i
			for at < min(len(answer), len(b[i])) && answer[at] == b[i][at] {
				at += 1
			}
		}
	}
	return
}

@(private = "file")
scan_order_same :: proc(t: ^testing.T, what: string, a, b: []string, loc := #caller_location) {
	count, first, at := scan_order_differ(a, b)
	if count > 0 {
		testing.expectf(t, false, "%s: %d of %d answers differ (answer 0 is the listing of *); answer %d first differs at byte %d: %q against %q", what, count, len(a), first, at, a[first][at:min(at + 40, len(a[first]))], b[first][at:min(at + 40, len(b[first]))], loc = loc)
	}
}

@(test)
search_scan_indexes_keys_in_an_order_that_depends_only_on_the_keys :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	if len(dbs) == 0 {
		db_init()
	}
	saved_seed := hash_seed
	db_cur = &dbs[0]
	db_flush_all()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 20}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	names := [?]string{"so-moving", "so-settled"}
	defer {
		for name in names {
			set_test_call(&c, cmd_ft_dropindex, []string{"FT.DROPINDEX", name})
		}
		db_flush_all()
		hash_seed = saved_seed
		stats_reset()
		runtime.heap_free(c.wbuf)
	}
	first: []string
	first_keys := 0
	for seed in ([?]u64{11, 919}) {
		hash_init(seed)
		state := SCAN_ORDER_TEST_SEED
		keys := 0
		for ; keys < 4096 && dbs[0].rehash_idx < 0; keys += 1 {
			v := scan_order_vector(&state)
			set_test_call(&c, cmd_hset, []string{"HSET", fmt.tprintf("so:%d", keys), "v", string(([^]u8)(&v)[:size_of(v)])})
		}
		if !testing.expectf(t, dbs[0].rehash_idx >= 0, "hash seed %d: no rehash began within %d keys", seed, keys) || !scan_order_create(t, &c, names[0]) {
			return
		}
		for other := 0; other < 65536 && dbs[0].rehash_idx >= 0; other += 1 {
			set_test_call(&c, cmd_set, []string{"SET", fmt.tprintf("other:%d", other), "x"})
		}
		if !testing.expectf(t, dbs[0].rehash_idx < 0, "hash seed %d: the rehash did not finish", seed) || !scan_order_create(t, &c, names[1]) {
			return
		}
		moving := scan_order_answers(&c, names[0], "1")
		settled := scan_order_answers(&c, names[1], "1")
		approximate, _, _ := scan_order_differ(settled[1:], scan_order_answers(&c, names[1], "4096")[1:])
		testing.expectf(t, approximate > 0, "hash seed %d: every KNN answer at EF_RUNTIME 1 is the exhaustive one, so the queries cannot tell two graphs apart", seed)
		scan_order_same(t, fmt.tprintf("hash seed %d, %d keys, index built during a rehash against one built after it", seed, keys), moving, settled)
		if first == nil {
			first, first_keys = settled, keys
		} else {
			testing.expect_value(t, keys, first_keys)
			scan_order_same(t, fmt.tprintf("hash seed %d against hash seed 11, %d keys", seed, keys), settled, first)
		}
		for name in names {
			set_test_call(&c, cmd_ft_dropindex, []string{"FT.DROPINDEX", name})
		}
		db_flush_all()
	}
}
