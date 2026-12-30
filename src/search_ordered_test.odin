package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import fi "ftindex"
import "numindex"
import ow "owner"
import "roaring"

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
walk_timeout: i64

@(private = "file")
walk_setup :: proc(t: ^testing.T, c: ^Conn, r: ^Walk_Random, n: int, many: bool) -> i64 {
	if len(dbs) == 0 {
		db_init()
	}
	saved := srv.now_ms
	srv.now_ms = 1_800_000_000_000
	db_cur = &dbs[0]
	db_flush_all()
	walk_timeout = ft_config_numbers[.Timeout]
	ft_config_numbers[.Timeout] = 3_600_000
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
walk_cleanup :: proc(c: ^Conn, saved: i64) {
	c.db = &dbs[0]
	walk_run(c, []string{"FT.DROPINDEX", "oh"})
	walk_run(c, []string{"FT.DROPINDEX", "oj"})
	ft_config_numbers[.Timeout] = walk_timeout
	ft_cursor_shutdown()
	db_flush_all()
	stats_reset()
	runtime.heap_free(c.wbuf)
	srv.now_ms = saved
	search_work = {}
	search_plain_work = {}
	fi.execute_work = {}
	search_work_whole = false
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

@(test)
search_order_walk_answers_as_the_whole_sort :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	r := Walk_Random{WALK_TEST_SEED}
	c: Conn
	n := 700
	saved := walk_setup(t, &c, &r, n, true)
	defer walk_cleanup(&c, saved)
	total: Walk_Work
	walk_round(t, &c, &r, n, 500, &total)
	for i in 0 ..< n {
		switch walk_next(&r, 9) {
		case 0:
			walk_run(&c, []string{"DEL", fmt.tprintf("o:%d", i), fmt.tprintf("j:%d", i)})
		case 1:
			walk_hash(&c, &r, i)
			walk_json(&c, &r, i, true)
		case 2:
			walk_run(&c, []string{"HDEL", fmt.tprintf("o:%d", i), "n"})
			walk_run(&c, []string{"JSON.DEL", fmt.tprintf("j:%d", i), "$.n"})
		case 3:
			walk_run(&c, []string{"PEXPIRE", fmt.tprintf("o:%d", i), "5000"})
			walk_run(&c, []string{"PEXPIRE", fmt.tprintf("j:%d", i), "5000"})
		case 4:
			walk_run(&c, []string{"HPEXPIRE", fmt.tprintf("o:%d", i), "5000", "FIELDS", "1", "n"})
		case 5:
			walk_run(&c, []string{"HPEXPIRE", fmt.tprintf("o:%d", i), "900000", "FIELDS", "1", "m"})
		case:
		}
	}
	walk_round(t, &c, &r, n, 400, &total)
	srv.now_ms += 6000
	walk_round(t, &c, &r, n, 400, &total)
	testing.expect_value(t, walk_run(&c, []string{"FT.ALTER", "oh", "SCHEMA", "ADD", "extra", "NUMERIC"}), "+OK\r\n")
	for i in 0 ..< 40 {
		walk_run(&c, []string{"HSET", fmt.tprintf("o:%d", n + i), "t", "alpha", "g", "t1", "n", fmt.tprintf("%d", i), "extra", "4"})
	}
	walk_round(t, &c, &r, n, 300, &total)
	fmt.printf("order walk, seed %d, 1600 queries: ordered by the index %d, left to the row sort %d, unscored runs %d, rows checked %d, refused %d\n",
		WALK_TEST_SEED, total.engine[.Ordered], total.engine[.Unordered], total.plain[.Unscored], total.plain[.Checked], total.plain[.Refused])
	testing.expect(t, total.engine[.Ordered] > 200)
	testing.expect(t, total.engine[.Unordered] > 0)
	testing.expect(t, total.plain[.Unscored] > total.engine[.Ordered])
	testing.expect_value(t, total.plain[.Refused], 0)
}

@(private = "file")
Walk_Shape :: struct {
	name:  string,
	args:  []string,
	whole: [2]Walk_Work,
	part:  [2]Walk_Work,
}

@(test)
search_order_walk_bounds_the_work :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	sizes := [?]int{400, 4000}
	shapes := [?]Walk_Shape {
		{name = "* sortby n asc limit 0 10", args = {"FT.SEARCH", "oh", "*", "SORTBY", "n", "ASC", "NOCONTENT", "LIMIT", "0", "10"}},
		{name = "alpha sortby n asc limit 0 10", args = {"FT.SEARCH", "oh", "alpha", "SORTBY", "n", "ASC", "NOCONTENT", "LIMIT", "0", "10"}},
		{name = "tag sortby m desc limit 0 10", args = {"FT.SEARCH", "oh", "@g:{t1}", "SORTBY", "m", "DESC", "NOCONTENT", "LIMIT", "0", "10"}},
		{name = "range sortby m asc limit 0 10", args = {"FT.SEARCH", "oh", "@m:[500 700]", "SORTBY", "m", "ASC", "NOCONTENT", "LIMIT", "0", "10"}},
		{name = "term tag range sortby m desc limit 0 10", args = {"FT.SEARCH", "oh", "alpha @g:{t1} @m:[0 500]", "SORTBY", "m", "DESC", "NOCONTENT", "LIMIT", "0", "10"}},
		{name = "* sortby m desc limit 150 10 return 1", args = {"FT.SEARCH", "oh", "*", "SORTBY", "m", "DESC", "LIMIT", "150", "10", "RETURN", "1", "m"}},
		{name = "tag limit 0 0", args = {"FT.SEARCH", "oh", "@g:{t1}", "LIMIT", "0", "0"}},
		{name = "alpha limit 0 0", args = {"FT.SEARCH", "oh", "alpha", "LIMIT", "0", "0"}},
		{name = "json alpha sortby m asc limit 0 10", args = {"FT.SEARCH", "oj", "alpha", "SORTBY", "m", "ASC", "NOCONTENT", "LIMIT", "0", "10"}},
		{name = "json * sortby v asc limit 0 10", args = {"FT.SEARCH", "oj", "*", "SORTBY", "v", "ASC", "NOCONTENT", "LIMIT", "0", "10"}},
	}
	for n, at in sizes {
		r := Walk_Random{WALK_TEST_SEED}
		c: Conn
		saved := walk_setup(t, &c, &r, n, false)
		for &shape in shapes {
			shape.whole[at], shape.part[at] = walk_both(t, &c, shape.args)
		}
		walk_cleanup(&c, saved)
	}
	for shape in shapes {
		for n, at in sizes {
			w, p := shape.whole[at], shape.part[at]
			fmt.printf("order-walk %s | documents %d | before: scored %d, documents read %d, rows built %d | after: scored %d, marked one by one %d, marked from bitmaps %d, index entries walked %d, range applied by the walk %d, documents read %d, rows built %d\n",
				shape.name, n, w.engine[.Scored], w.documents, w.rows, p.engine[.Scored], p.engine[.Marked], p.engine[.Counted], p.engine[.Walked], p.engine[.Ranged], p.documents, p.rows)
		}
	}
	leaf := numindex.LEAF_MAX + 1
	for shape, i in shapes {
		small, large := shape.part[0], shape.part[1]
		testing.expectf(t, large.engine[.Scored] == 0, "%s scored %d documents", shape.name, large.engine[.Scored])
		testing.expectf(t, shape.whole[1].engine[.Scored] >= 100, "%s: the whole sort scored %d documents", shape.name, shape.whole[1].engine[.Scored])
		switch i {
		case 0, 1, 2, 3, 4, 8, 9:
			testing.expectf(t, large.documents == 10 && small.documents == 10, "%s read %d and %d documents", shape.name, small.documents, large.documents)
			testing.expectf(t, shape.whole[1].documents >= 100, "%s: the whole sort read %d documents", shape.name, shape.whole[1].documents)
			testing.expectf(t, large.engine[.Ordered] == 1 && small.engine[.Ordered] == 1, "%s was not ordered by the index", shape.name)
		case 5:
			testing.expectf(t, large.documents == 10 && large.rows == 10, "%s read %d documents for %d rows", shape.name, large.documents, large.rows)
			testing.expectf(t, large.engine[.Walked] <= 160 + 2 * leaf, "%s walked %d entries", shape.name, large.engine[.Walked])
		case 6:
			testing.expectf(t, large.engine[.Marked] == 0 && large.engine[.Counted] > 400 && large.documents == 0, "%s counted %d from the bitmap and %d one by one", shape.name, large.engine[.Counted], large.engine[.Marked])
		case 7:
			testing.expectf(t, large.engine[.Marked] > 400 && large.documents == 0, "%s marked %d", shape.name, large.engine[.Marked])
		}
		switch i {
		case 0:
			testing.expectf(t, large.engine[.Walked] <= leaf && large.engine[.Marked] == 0, "%s walked %d entries and marked %d one by one", shape.name, large.engine[.Walked], large.engine[.Marked])
		case 1, 2, 8:
			testing.expectf(t, large.engine[.Walked] <= 2 * leaf, "%s walked %d entries", shape.name, large.engine[.Walked])
		case 3, 4:
			testing.expectf(t, large.engine[.Ranged] == 1 && large.engine[.Walked] <= sizes[1] / 2, "%s walked %d entries of %d, ranged %d", shape.name, large.engine[.Walked], sizes[1], large.engine[.Ranged])
		}
	}
}

@(test)
search_order_walk_is_refused_when_a_row_disagrees :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	r := Walk_Random{WALK_TEST_SEED}
	c: Conn
	saved := walk_setup(t, &c, &r, 300, true)
	defer walk_cleanup(&c, saved)
	json_args := []string{"FT.SEARCH", "oj", "*", "SORTBY", "v", "ASC", "NOCONTENT", "WITHSORTKEYS", "LIMIT", "0", "20"}
	_, loose := walk_both(t, &c, json_args)
	testing.expect_value(t, loose.plain[.Ordered], 1)
	testing.expect_value(t, loose.engine[.Ordered], 0)
	testing.expect_value(t, loose.engine[.Unordered], 0)
	testing.expect(t, loose.documents >= 250, "a field that held several values in one document is sorted from the documents")
	index := search_find("oh", ow.SHARED_BOTTOM)
	part := index.partitions[ow.SHARED_BOTTOM]
	numbers := part.data.slots[3].numbers
	testing.expect(t, !part.data.slots[3].loose && !part.data.slots[2].loose)
	args := []string{"FT.SEARCH", "oh", "*", "SORTBY", "m", "ASC", "NOCONTENT", "WITHSORTKEYS", "LIMIT", "0", "10"}
	_, clean := walk_both(t, &c, args)
	testing.expect_value(t, clean.engine[.Ordered], 1)
	testing.expect_value(t, clean.plain[.Refused], 0)
	first := numbers.leaves[0].entries[0]
	testing.expect(t, numindex.remove(numbers, first.doc, first.value))
	numindex.add(numbers, first.doc, first.value + 0.5)
	_, bent := walk_both(t, &c, args)
	testing.expect_value(t, bent.engine[.Ordered], 1)
	testing.expect_value(t, bent.plain[.Refused], 1)
	testing.expect_value(t, bent.plain[.Redone], 1)
	testing.expect(t, numindex.remove(numbers, first.doc, first.value + 0.5))
	numindex.add(numbers, first.doc, first.value)
	_, mended := walk_both(t, &c, args)
	testing.expect_value(t, mended.plain[.Refused], 0)
	kept, known := search_member(part, first.doc)
	testing.expect(t, known && part.wide == nil)
	large := kept
	large[.Inverted] = 6 << 32
	search_member_set(part, first.doc, large)
	read, found := search_member(part, first.doc)
	testing.expect(t, found && read == large && len(part.wide) == 1)
	_, slim := part.members[first.doc]
	testing.expect(t, !slim)
	search_member_set(part, first.doc, kept)
	read, found = search_member(part, first.doc)
	testing.expect(t, found && read == kept && len(part.wide) == 0)
	search_member_set(part, first.doc, large)
	search_member_drop(part, first.doc)
	_, found = search_member(part, first.doc)
	testing.expect(t, !found && part.wide == nil)
	search_member_set(part, first.doc, kept)
}

@(private = "file")
walk_map_bytes :: proc(m: $M/map[$K]$V) -> int {
	if cap(m) == 0 {
		return 0
	}
	return int(runtime.map_total_allocation_size(uintptr(cap(m)), runtime.map_info(M)))
}

@(test)
search_index_bytes_by_structure :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	c: Conn
	c = Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 20}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer runtime.heap_free(c.wbuf)
	vocabulary := [?]string{"amber", "basil", "cedar", "delta", "ember", "fennel", "gamma", "harbor", "indigo", "juniper", "kestrel", "lumen", "maple", "nectar", "onyx", "pepper",
		"quartz", "raven", "saffron", "tundra", "umber", "velvet", "willow", "xenon", "yonder", "zephyr", "anchor", "bramble", "cobalt", "dune", "falcon", "glacier"}
	r := Walk_Random{WALK_TEST_SEED}
	n := 20000
	word :: proc(r: ^Walk_Random, vocabulary: []string) -> string {
		x := f64(walk_next(r, 1 << 20)) / f64(1 << 20) * 4.0585
		acc := 0.0
		for w, i in vocabulary {
			acc += 1 / f64(i + 1)
			if x < acc {
				return w
			}
		}
		return vocabulary[len(vocabulary) - 1]
	}
	for i in 0 ..< n {
		title := fmt.tprintf("%s %s %s", word(&r, vocabulary[:]), word(&r, vocabulary[:]), word(&r, vocabulary[:]))
		body := strings.builder_make(context.temp_allocator)
		for k in 0 ..< 12 {
			if k != 0 {
				strings.write_byte(&body, ' ')
			}
			strings.write_string(&body, word(&r, vocabulary[:]))
		}
		walk_run(&c, []string{"HSET", fmt.tprintf("bench:h:%d", i), "title", title, "body", strings.to_string(body), "tag", fmt.tprintf("t%d", i % 16), "num", fmt.tprintf("%d", (i * 7919) % n)})
		if i % 512 == 0 {
			free_all(context.temp_allocator)
		}
	}
	testing.expect_value(t, walk_run(&c, []string{"FT.CREATE", "h-fields", "ON", "HASH", "PREFIX", "1", "bench:h:", "SCHEMA", "title", "TEXT", "tag", "TAG", "num", "NUMERIC", "SORTABLE"}), "+OK\r\n")
	defer {
		walk_run(&c, []string{"FT.DROPINDEX", "h-fields"})
		ft_cursor_shutdown()
		db_flush_all()
		stats_reset()
	}
	index := search_find("h-fields", ow.SHARED_BOTTOM)
	part := index.partitions[ow.SHARED_BOTTOM]
	if !testing.expect(t, part != nil) {
		return
	}
	ix := &part.data
	docs := &ix.docs
	pages := 0
	for p in docs.pages {
		pages += int(p != nil)
	}
	key_bytes := 0
	for name in docs.keys {
		key_bytes += len(name)
	}
	forward_bytes, forward_blocks := 0, 0
	for page in docs.pages {
		if page == nil {
			continue
		}
		for &d in page.docs {
			if d.aux != nil {
				forward_bytes += fi.forward_length(d.aux)
				forward_blocks += 1
			}
		}
	}
	lists, list_data, list_data_cap, list_blocks, list_tail := 0, 0, 0, 0, 0
	for l in ix.lists {
		if l == nil {
			continue
		}
		lists += 1
		list_data += len(l.data)
		list_data_cap += cap(l.data)
		list_blocks += cap(l.blocks) * size_of(l.blocks[0])
		list_tail += cap(l.tail) * 4
	}
	number_entries, number_cap, leaves := 0, 0, 0
	tag_bytes := 0
	for &s in ix.slots {
		if s.numbers != nil {
			leaves += len(s.numbers.leaves)
			for &leaf in s.numbers.leaves {
				number_entries += len(leaf.entries)
				number_cap += cap(leaf.entries)
			}
		}
		if s.tag != nil {
			for &b in s.tag.values.bitmaps {
				tag_bytes += roaring.bytes_used(&b)
			}
		}
	}
	count := len(docs.keys)
	rows := [?]struct{name: string, bytes: int, blocks: int} {
		{"document table pages (1024 entries a page, with the forward record's address)", pages * size_of(docs.pages[0]^), pages},
		{"document table key copies", key_bytes, count},
		{"document table key map", walk_map_bytes(docs.keys), 1},
		{"forward records blocks", forward_bytes, forward_blocks},
		{"per-document charge map (id to 8 counters of 4 bytes)", walk_map_bytes(part.members) + walk_map_bytes(part.wide), 1},
		{"postings data (capacity)", list_data_cap, lists},
		{"postings block directory", list_blocks, lists},
		{"postings tails", list_tail, lists},
		{"postings list headers", lists * size_of(ix.lists[0]^), lists},
		{"numeric leaves (capacity, 16 bytes an entry)", number_cap * size_of(numindex.Entry), leaves},
		{"tag bitmaps", tag_bytes, 16},
		{"live and deleted bitmaps", roaring.bytes_used(&docs.live) + roaring.bytes_used(&docs.deleted), 2},
	}
	total, blocks := 0, 0
	fmt.printf("index bytes by structure, %d documents (title of 3 words, tag of 16 values, one number), postings data used %d of capacity %d, numeric entries %d in capacity %d:\n",
		count, list_data, list_data_cap, number_entries, number_cap)
	for row in rows {
		fmt.printf("  index-bytes %s | %d bytes | %d blocks | %.1f bytes a document\n", row.name, row.bytes, row.blocks, f64(row.bytes + 8 * row.blocks) / f64(count))
		total += row.bytes
		blocks += row.blocks
	}
	fmt.printf("  index-bytes sum | %d bytes | %d blocks | %.1f bytes a document with 8 bytes of allocator header a block; charged to the partition %d\n", total, blocks, f64(total + 8 * blocks) / f64(count), search_part_real(part))
	testing.expect_value(t, count, n)
	testing.expectf(t, total + 8 * blocks < 280 * count, "the index holds %d bytes in %d blocks for %d documents", total, blocks, count)
}
