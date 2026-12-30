package main

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import dt "doctable"
import fi "ftindex"
import fq "ftquery"
import ht "hashtype"
import tx "text"

ORDER_TEST_SEED :: 20261124

@(private = "file")
Order_Random :: struct {
	state: u64,
}

@(private = "file")
order_next :: proc(r: ^Order_Random, bound: int) -> int {
	r.state = r.state * 6364136223846793005 + 1442695040888963407
	return int((r.state >> 33) % u64(bound))
}

@(private = "file")
Order_Run :: struct {
	reply: string,
	work:  [Search_Work_Kind]int,
	allocations, bytes: int,
}

@(private = "file")
Order_Counter :: struct {
	backing: runtime.Allocator,
	allocations, bytes: int,
}

@(private = "file")
order_counting :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	counter := (^Order_Counter)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		counter.allocations += 1
		counter.bytes += size
	}
	return counter.backing.procedure(counter.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
order_call :: proc(c: ^Conn, handler: Command_Proc, args: []string, whole: bool) -> Order_Run {
	saved := search_work_whole
	search_work_whole = whole
	search_work = {}
	counter := Order_Counter{backing = context.temp_allocator}
	reply: string
	{
		context.temp_allocator = runtime.Allocator{order_counting, &counter}
		reply = set_test_call(c, handler, args)
	}
	out := Order_Run{strings.clone(reply, context.temp_allocator), search_work, counter.allocations, counter.bytes}
	search_work_whole = saved
	return out
}

@(private = "file")
order_both :: proc(t: ^testing.T, c: ^Conn, handler: Command_Proc, args: []string, loc := #caller_location) -> (Order_Run, Order_Run) {
	whole := order_call(c, handler, args, true)
	part := order_call(c, handler, args, false)
	if whole.reply != part.reply {
		testing.expectf(t, false, "seed %d: replies differ for %v\nwhole: %q\npart:  %q", ORDER_TEST_SEED, args, whole.reply, part.reply, loc = loc)
	}
	testing.expectf(t, len(part.reply) > 0 && part.reply[0] != '-', "seed %d: %v answered %q", ORDER_TEST_SEED, args, part.reply, loc = loc)
	return whole, part
}

@(private = "file")
order_cursor_id :: proc(reply: string) -> (string, i64) {
	at := strings.last_index(reply, ":")
	if at < 0 {
		return reply, 0
	}
	id, _ := strconv.parse_i64(strings.trim_right(reply[at+1:], "\r\n"))
	return reply[:at], id
}

@(private = "file")
order_cursor_pages :: proc(c: ^Conn, args: []string, whole: bool) -> string {
	out := strings.builder_make(context.temp_allocator)
	first := order_call(c, cmd_ft_aggregate, args, whole)
	body, id := order_cursor_id(first.reply)
	strings.write_string(&out, body)
	for pages := 0; id != 0 && pages < 1000; pages += 1 {
		text := fmt.tprintf("%d", id)
		next := order_call(c, cmd_ft_cursor, []string{"FT.CURSOR", "READ", args[1], text}, whole)
		body, id = order_cursor_id(next.reply)
		strings.write_string(&out, "|")
		strings.write_string(&out, body)
	}
	return strings.to_string(out)
}

@(private = "file")
order_timeout: i64

@(private = "file")
order_setup :: proc(t: ^testing.T, c: ^Conn, n: int) {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	order_timeout = ft_config_numbers[.Timeout]
	ft_config_numbers[.Timeout] = 3_600_000
	c^ = Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 20}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	testing.expect_value(t, set_test_call(c, cmd_ft_create, []string{"FT.CREATE", "ord", "PREFIX", "1", "o:", "PAYLOAD_FIELD", "p", "SCHEMA", "t", "TEXT", "g", "TAG", "n", "NUMERIC", "s", "TEXT", "NOSTEM", "k", "NUMERIC", "first", "NUMERIC"}), "+OK\r\n")
	testing.expect_value(t, set_test_call(c, cmd_ft_create, []string{"FT.CREATE", "jord", "ON", "JSON", "PREFIX", "1", "j:", "SCHEMA", "$.t", "AS", "t", "TEXT", "$.g", "AS", "g", "TAG", "$.n", "AS", "n", "NUMERIC", "$.s", "AS", "s", "TEXT", "NOSTEM", "$.m.k", "AS", "k", "NUMERIC", "$.a[0]", "AS", "first", "NUMERIC"}), "+OK\r\n")
	r := Order_Random{ORDER_TEST_SEED}
	texts := [?]string{"alpha", "alpha alpha beta", "beta gamma", "alpha gamma gamma", "delta", "alpha beta gamma delta"}
	words := [?]string{"pear", "apple", "fig", "Apple", "plum", "kiwi", "fig tree"}
	for i in 0 ..< n {
		key := fmt.tprintf("o:%d", i)
		words_text := texts[order_next(&r, len(texts))]
		group := fmt.tprintf("t%d", i % 7)
		number := fmt.tprintf("%d", order_next(&r, 40))
		word := words[order_next(&r, len(words))]
		shape := order_next(&r, 20)
		deep := fmt.tprintf("%d", order_next(&r, 9))
		head := fmt.tprintf("%d", order_next(&r, 5))
		if shape == 0 {
			set_test_call(c, cmd_hset, []string{"HSET", key, "t", words_text, "g", group, "s", word, "p", key, "first", head})
		} else if shape == 1 {
			set_test_call(c, cmd_hset, []string{"HSET", key, "t", words_text, "g", group, "n", number, "p", key, "k", deep, "first", head})
		} else {
			set_test_call(c, cmd_hset, []string{"HSET", key, "t", words_text, "g", group, "n", number, "s", word, "p", key, "k", deep, "first", head})
		}
		document := fmt.tprintf("{{\"t\":\"%s\",\"g\":\"%s\",\"n\":%s,\"s\":\"%s\",\"m\":{{\"k\":%s}},\"a\":[%s,7]}}", words_text, group, number, word, deep, head)
		if shape == 0 {
			document = fmt.tprintf("{{\"t\":\"%s\",\"g\":\"%s\",\"s\":\"%s\",\"m\":7,\"a\":[%s]}}", words_text, group, word, head)
		}
		reply := set_test_call(c, cmd_json, []string{"JSON.SET", fmt.tprintf("j:%d", i), "$", document})
		if reply != "+OK\r\n" {
			testing.expectf(t, false, "JSON.SET answered %q", reply)
		}
	}
}

@(private = "file")
order_cleanup :: proc(c: ^Conn) {
	set_test_call(c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "ord"})
	set_test_call(c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "jord"})
	ft_config_numbers[.Timeout] = order_timeout
	ft_cursor_shutdown()
	db_flush_all()
	stats_reset()
	runtime.heap_free(c.wbuf)
	search_work = {}
	search_work_whole = false
}

@(test)
search_selection_equals_the_whole_sort :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	defer search_work = {}
	r := Order_Random{ORDER_TEST_SEED}
	kinds := [?]Search_Sort_Kind{.Score, .Id, .Numeric, .Text, .Distance}
	texts := [?]string{"", "a", "b", "ab", "B", "aa"}
	for round in 0 ..< 400 {
		n := order_next(&r, 300)
		keep := order_next(&r, 320)
		sort := Search_Sort{kind = kinds[order_next(&r, len(kinds))], desc = order_next(&r, 2) == 0, scoped = order_next(&r, 4) == 0}
		rows := make([]Search_Row, n, context.temp_allocator)
		for &row, i in rows {
			row.id = u32(i + 1)
			row.key = fmt.tprintf("k%04d", (i * 7919) % 10007)
			row.score = f64(order_next(&r, 6))
			if order_next(&r, 9) == 0 {
				row.score = math.nan_f64()
			}
			row.sort = {order_next(&r, 8) != 0, f64(order_next(&r, 5)), texts[order_next(&r, len(texts))]}
			if order_next(&r, 11) == 0 {
				row.sort.number = math.nan_f64()
			}
			if sort.kind == .Score {
				row.sort = {true, row.score, ""}
			}
		}
		for i := n - 1; i > 0; i -= 1 {
			j := order_next(&r, i + 1)
			rows[i], rows[j] = rows[j], rows[i]
		}
		whole := slice.clone(rows, context.temp_allocator)
		slice.sort_by_with_data(whole, search_row_before, &sort)
		part := slice.clone(rows, context.temp_allocator)
		search_work = {}
		search_rows_first(part, keep, &sort)
		kept := min(keep, n)
		for i in 0 ..< kept {
			if part[i].id != whole[i].id {
				testing.expectf(t, false, "seed %d round %d: row %d of %d (keep %d, %v) is id %d, the whole sort has %d", ORDER_TEST_SEED, round, i, n, keep, sort, part[i].id, whole[i].id)
				break
			}
		}
		if kept > 0 && kept <= n / 2 {
			testing.expect_value(t, search_work[.Ordered], kept)
			bound := n + 4 * kept + 2 * (n + kept) * order_log2(kept)
			testing.expectf(t, search_work[.Compared] <= bound, "seed %d round %d: %d comparisons for %d rows, keep %d", ORDER_TEST_SEED, round, search_work[.Compared], n, keep)
		}
		pick := Search_Pick{sort = &sort, keep = keep}
		stream := make([dynamic]Search_Row, context.temp_allocator)
		search_work = {}
		for &row in rows {
			if search_rows_wanted(stream[:], &row, &pick) {
				search_rows_place(&stream, row, &pick)
			}
		}
		search_rows_settle(stream[:], &pick)
		testing.expect_value(t, len(stream), kept)
		testing.expect_value(t, search_work[.Rows], kept)
		for row, i in stream {
			if row.id != whole[i].id {
				testing.expectf(t, false, "seed %d round %d: streamed row %d of %d (keep %d, %v) is id %d, the whole sort has %d", ORDER_TEST_SEED, round, i, n, keep, sort, row.id, whole[i].id)
				break
			}
		}
		if kept > 0 {
			bound := n + 4 * kept + 2 * (n + kept) * order_log2(kept)
			testing.expectf(t, search_work[.Compared] <= bound, "seed %d round %d: %d comparisons to stream %d rows, keep %d", ORDER_TEST_SEED, round, search_work[.Compared], n, keep)
		}
		loose := slice.clone(rows, context.temp_allocator)
		search_rows_first(loose, keep, &sort, false)
		seen := make(map[u32]bool, context.temp_allocator)
		for row in loose[:kept] {
			seen[row.id] = true
		}
		for row in whole[:kept] {
			if !seen[row.id] {
				testing.expectf(t, false, "seed %d round %d: the unordered selection lost id %d", ORDER_TEST_SEED, round, row.id)
				break
			}
		}
		testing.expect_value(t, len(seen), kept)
	}
}

@(private = "file")
order_log2 :: proc(n: int) -> int {
	bits := 0
	for v := n; v > 1; v >>= 1 {
		bits += 1
	}
	return bits + 1
}

@(test)
search_pipeline_selection_needs_one_class_per_column :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	defer search_work = {}
	r := Order_Random{ORDER_TEST_SEED}
	order := []FT_Order{{"a", false}, {"b", true}}
	for round in 0 ..< 200 {
		n := 2 + order_next(&r, 200)
		keep := order_next(&r, n + 3)
		mixed := round % 4 == 0
		rows := make([]FT_Row, n, context.temp_allocator)
		for &row, i in rows {
			row.order = i
			row.doc.id = u32(n - i)
			pick := order_next(&r, 6)
			if pick == 0 {
				ft_set_cell(&row, "a", nil)
			} else if pick > 1 {
				if mixed && pick == 2 {
					ft_set_cell(&row, "a", fmt.tprintf("%d", order_next(&r, 30)))
				} else {
					ft_set_cell(&row, "a", f64(order_next(&r, 12)))
				}
			}
			ft_set_cell(&row, "b", fmt.tprintf("w%d", order_next(&r, 4)))
		}
		testing.expect_value(t, ft_order_total(rows, order), !mixed || !order_has_text(rows))
		whole := slice.clone(rows, context.temp_allocator)
		local := order
		slice.sort_by_with_data(whole, ft_row_before, &local)
		part := slice.clone(rows, context.temp_allocator)
		search_work = {}
		ft_rows_first(part, keep, order)
		limit := n if mixed && order_has_text(rows) else min(keep, n)
		for i in 0 ..< limit {
			if part[i].order != whole[i].order {
				testing.expectf(t, false, "seed %d round %d: row %d of %d (keep %d, mixed %v) differs from the whole sort", ORDER_TEST_SEED, round, i, n, keep, mixed)
				break
			}
		}
		if !mixed && keep > 0 && keep <= n / 2 {
			testing.expect_value(t, search_work[.Ordered], keep)
		}
		if mixed && order_has_text(rows) && keep > 0 {
			testing.expect_value(t, search_work[.Ordered], n)
		}
	}
}

@(private = "file")
order_has_text :: proc(rows: []FT_Row) -> bool {
	numbers, strs := false, false
	for row in rows {
		value, _ := ft_cell_get(row.cells[:], "a")
		#partial switch _ in value {
		case string:
			strs = true
		case f64:
			numbers = true
		}
	}
	return numbers && strs
}

@(test)
search_limit_bounds_the_work_of_a_query :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	sizes := [?]int{300, 3000}
	sorted: [2][2]Order_Run
	scored: [2][2]Order_Run
	paged: [2][2]Order_Run
	grouped: [2][2]Order_Run
	topped: [2][2]Order_Run
	json_sorted: [2][2]Order_Run
	json_loaded: [2][2]Order_Run
	shown: [2][2]Order_Run
	matched: [2]int
	apply_sort := "aggregate numeric filter load apply sortby limit 0 10"
	for n, at in sizes {
		c: Conn
		order_setup(t, &c, n)
		defer order_cleanup(&c)
		sorted[at][0], sorted[at][1] = order_both(t, &c, cmd_ft_search, []string{"FT.SEARCH", "ord", "*", "SORTBY", "n", "ASC", "NOCONTENT", "LIMIT", "0", "10"})
		scored[at][0], scored[at][1] = order_both(t, &c, cmd_ft_search, []string{"FT.SEARCH", "ord", "alpha|gamma", "WITHSCORES", "NOCONTENT", "LIMIT", "0", "10"})
		paged[at][0], paged[at][1] = order_both(t, &c, cmd_ft_search, []string{"FT.SEARCH", "ord", "*", "SORTBY", "n", "DESC", "WITHPAYLOADS", "LIMIT", "5", "10", "RETURN", "3", "t", "n", "s"})
		grouped[at][0], grouped[at][1] = order_both(t, &c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "ord", "*", "LOAD", "2", "@t", "@s", "GROUPBY", "1", "@g", "REDUCE", "SUM", "1", "@n", "AS", "total", "REDUCE", "COUNT_DISTINCT", "1", "@s", "AS", "kinds", "SORTBY", "2", "@total", "DESC", "LIMIT", "0", "3"})
		topped[at][0], topped[at][1] = order_both(t, &c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "ord", "@n:[0 100]", "LOAD", "1", "@n", "APPLY", "@n * 2", "AS", "twice", "SORTBY", "2", "@twice", "DESC", "LIMIT", "0", "10"})
		json_sorted[at][0], json_sorted[at][1] = order_both(t, &c, cmd_ft_search, []string{"FT.SEARCH", "jord", "*", "SORTBY", "n", "ASC", "NOCONTENT", "LIMIT", "0", "10"})
		json_loaded[at][0], json_loaded[at][1] = order_both(t, &c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "jord", "*", "LOAD", "2", "@t", "@s", "GROUPBY", "1", "@g", "REDUCE", "SUM", "1", "@n", "AS", "total", "SORTBY", "2", "@total", "DESC", "LIMIT", "0", "3"})
		shown[at][0], shown[at][1] = order_both(t, &c, cmd_ft_search, []string{"FT.SEARCH", "ord", "alpha", "WITHPAYLOADS", "LIMIT", "0", "10"})
		matched[at] = scored[at][0].work[.Rows]
	}
	shapes := [?]struct{name: string, runs: ^[2][2]Order_Run}{
		{"search sortby n limit 0 10", &sorted}, {"search score order limit 0 10", &scored}, {"search sortby n limit 5 10 return 3 payload", &paged},
		{"aggregate load 2 groupby sum count_distinct sortby limit 0 3", &grouped}, {apply_sort, &topped},
		{"json search sortby n limit 0 10", &json_sorted}, {"json aggregate load 2 groupby sum sortby limit 0 3", &json_loaded},
		{"search score order limit 0 10 with content and payload", &shown},
	}
	for shape in shapes {
		for n, at in sizes {
			for mode in 0 ..< 2 {
				w := shape.runs[at][mode].work
				log.infof("search-work %s | documents %d | %s | rows built %d | rows ordered %d of %d offered | comparisons %d | lookups for rows %d | json paths compiled %d | deadline checks %d | clock reads %d | temporary allocations %d | temporary bytes %d",
					shape.name, n, "whole" if mode == 0 else "bounded", w[.Rows], w[.Ordered], w[.Offered], w[.Compared], w[.Documents], w[.Paths], w[.Deadline_Checks], w[.Clock_Reads],
					shape.runs[at][mode].allocations, shape.runs[at][mode].bytes)
			}
		}
	}
	for n, at in sizes {
		testing.expect_value(t, sorted[at][0].work[.Ordered], n)
		testing.expect_value(t, sorted[at][1].work[.Ordered], 0)
		testing.expect_value(t, sorted[at][0].work[.Rows], n)
		testing.expect_value(t, sorted[at][1].work[.Rows], 10)
		testing.expect_value(t, sorted[at][1].work[.Offered], 0)
		testing.expect(t, sorted[at][1].work[.Compared] <= 2 * n + 200)
		testing.expect_value(t, sorted[at][0].work[.Documents], n)
		testing.expect_value(t, sorted[at][1].work[.Documents], 10)

		testing.expect_value(t, scored[at][0].work[.Ordered], matched[at])
		testing.expect(t, matched[at] > n / 2)
		testing.expect_value(t, scored[at][1].work[.Rows], 10)
		testing.expect_value(t, scored[at][1].work[.Ordered], 0)
		testing.expect_value(t, scored[at][1].work[.Compared], 9)
		testing.expect_value(t, scored[at][1].work[.Documents], 0)

		testing.expect_value(t, shown[at][0].work[.Documents], 20)
		testing.expect_value(t, shown[at][1].work[.Documents], 10)
		testing.expect_value(t, shown[at][1].work[.Rows], 10)

		testing.expect_value(t, paged[at][0].work[.Documents], n + 20)
		testing.expect_value(t, paged[at][1].work[.Documents], 10)
		testing.expect_value(t, paged[at][1].work[.Ordered], 0)
		testing.expect_value(t, paged[at][1].work[.Rows], 10)

		testing.expect(t, grouped[at][0].work[.Documents] >= 3 * n)
		testing.expect_value(t, grouped[at][1].work[.Documents], n)
		testing.expect(t, grouped[at][1].work[.Ordered] <= 7)
		testing.expect(t, grouped[at][1].work[.Compared] <= n + 100)
		numbered := topped[at][0].work[.Rows]
		testing.expect(t, numbered > n / 2 && numbered < n)
		testing.expect_value(t, topped[at][0].work[.Documents], numbered)
		testing.expect(t, topped[at][1].work[.Documents] <= numbered / 8)
		testing.expect_value(t, topped[at][0].work[.Fields], numbered)
		testing.expect_value(t, topped[at][1].work[.Fields], topped[at][1].work[.Documents])
		testing.expect_value(t, topped[at][0].work[.Entries], 0)
		testing.expect(t, topped[at][1].work[.Entries] >= numbered && topped[at][1].work[.Entries] <= n)
		testing.expect_value(t, topped[at][0].work[.Cell_Blocks], numbered)
		testing.expect_value(t, topped[at][1].work[.Cell_Blocks], 1)
		testing.expect_value(t, topped[at][0].work[.Ordered], 2 * numbered)
		testing.expect_value(t, topped[at][1].work[.Ordered], 10)
		testing.expect(t, topped[at][1].work[.Compared] <= 3 * numbered + 200)

		testing.expect_value(t, json_sorted[at][0].work[.Paths], n)
		testing.expect_value(t, json_sorted[at][1].work[.Paths], 1)
		testing.expect_value(t, json_sorted[at][1].work[.Documents], 10)
		testing.expect_value(t, json_sorted[at][1].work[.Ordered], 0)
		testing.expect_value(t, json_sorted[at][1].work[.Rows], 10)
		testing.expect(t, json_loaded[at][0].work[.Paths] >= 3 * n)
		testing.expect(t, json_loaded[at][1].work[.Paths] <= 4)
		testing.expect_value(t, json_loaded[at][1].work[.Documents], n)

		for shape in shapes {
			whole, part := shape.runs[at][0].work, shape.runs[at][1].work
			testing.expect(t, whole[.Clock_Reads] >= whole[.Deadline_Checks])
			walked := shape.runs == &sorted || shape.runs == &paged || shape.runs == &json_sorted
			testing.expect(t, walked || part[.Deadline_Checks] >= whole[.Rows])
			testing.expectf(t, part[.Clock_Reads] <= part[.Deadline_Checks] / SEARCH_DEADLINE_STRIDE + 12, "%s: %d clock reads for %d checks", shape.name, part[.Clock_Reads], part[.Deadline_Checks])
		}
	}
	testing.expect_value(t, sorted[1][1].work[.Ordered], sorted[0][1].work[.Ordered])
	testing.expect_value(t, sorted[1][1].work[.Rows], sorted[0][1].work[.Rows])
	testing.expect_value(t, scored[1][1].work[.Rows], scored[0][1].work[.Rows])
	testing.expect_value(t, scored[1][1].work[.Compared], scored[0][1].work[.Compared])
}

@(test)
search_replies_keep_their_order_and_pages :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	c: Conn
	order_setup(t, &c, 240)
	defer order_cleanup(&c)
	r := Order_Random{ORDER_TEST_SEED + 1}
	queries := [?]string{"*", "alpha", "@t:beta", "alpha|gamma", "@g:{t3}", "@n:[5 30]", "alpha -delta", "@s:fig"}
	numbered := [?]string{"@n:[0 100]", "@n:[0 100] alpha", "@n:[5 30]", "@n:[0 100] @g:{t3}", "@n:[0 100] @t:beta", "@n:[0 100] -delta"}
	sorts := [?][]string{{}, {"SORTBY", "n", "ASC"}, {"SORTBY", "n", "DESC"}, {"SORTBY", "s", "ASC"}, {"SORTBY", "s", "DESC"}, {"SORTBY", "k", "ASC"}, {"SORTBY", "first", "DESC"}}
	limits := [?][2]string{{"0", "0"}, {"0", "1"}, {"0", "10"}, {"3", "7"}, {"50", "10"}, {"0", "1000"}, {"190", "20"}, {"100", "30"}}
	scorers := [?]string{"", "TFIDF", "BM25STD.NORM", "DISMAX", "DOCSCORE", "BM25STD.TANH"}
	indexes := [?]string{"ord", "jord"}
	for round in 0 ..< 600 {
		args := make([dynamic]string, context.temp_allocator)
		index := indexes[order_next(&r, 2)]
		append(&args, "FT.SEARCH", index, queries[order_next(&r, len(queries))])
		content := order_next(&r, 3)
		if content == 0 {
			append(&args, "NOCONTENT")
		}
		if order_next(&r, 2) == 0 {
			append(&args, "WITHSCORES")
		}
		if order_next(&r, 3) == 0 {
			append(&args, "WITHSORTKEYS")
		}
		if order_next(&r, 3) == 0 && index == "ord" {
			append(&args, "WITHPAYLOADS")
		}
		if scorer := scorers[order_next(&r, len(scorers))]; scorer != "" {
			append(&args, "SCORER", scorer)
		}
		append(&args, ..sorts[order_next(&r, len(sorts))])
		limit := limits[order_next(&r, len(limits))]
		append(&args, "LIMIT", limit[0], limit[1])
		if content == 1 {
			append(&args, "RETURN", "5", "n", "s", "t", "k", "first")
		}
		dialect := order_next(&r, 4)
		if dialect == 0 {
			append(&args, "DIALECT", "4")
		} else if dialect == 1 {
			append(&args, "DIALECT", "3")
		}
		whole := order_call(&c, cmd_ft_search, args[:], true)
		part := order_call(&c, cmd_ft_search, args[:], false)
		if whole.reply != part.reply || len(part.reply) == 0 || part.reply[0] == '-' {
			testing.expectf(t, false, "seed %d round %d: replies differ or fail for %v\nwhole: %q\npart:  %q", ORDER_TEST_SEED + 1, round, args[:], whole.reply, part.reply)
			break
		}
	}
	pipelines := [?][]string{
		{"LOAD", "2", "@t", "@n", "SORTBY", "2", "@n", "DESC", "MAX", "5"},
		{"LOAD", "1", "@n", "APPLY", "@n * 2", "AS", "twice", "SORTBY", "2", "@twice", "DESC", "LIMIT", "0", "10"},
		{"GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c", "REDUCE", "SUM", "1", "@n", "AS", "total", "SORTBY", "2", "@total", "DESC", "LIMIT", "1", "3"},
		{"SORTBY", "4", "@n", "ASC", "@s", "DESC", "LIMIT", "5", "10"},
		{"LOAD", "1", "@s", "SORTBY", "2", "@s", "ASC"},
		{"SORTBY", "2", "@n", "ASC", "MAX", "40", "LIMIT", "10", "8"},
		{"LOAD", "2", "@s", "@n", "FILTER", "@n > 10", "SORTBY", "2", "@s", "DESC", "LIMIT", "2", "9"},
		{"LOAD", "1", "@n", "SORTBY", "2", "@n", "DESC", "LIMIT", "0", "40", "FILTER", "@n > 3", "LIMIT", "2", "5"},
		{"LOAD", "1", "@__key", "APPLY", "upper(@__key)", "AS", "loud", "SORTBY", "4", "@n", "DESC", "@loud", "ASC", "MAX", "12"},
		{"LIMIT", "4", "9"},
		{},
		{"LOAD", "2", "@k", "@first", "SORTBY", "4", "@k", "DESC", "@first", "ASC", "LIMIT", "3", "11"},
		{"GROUPBY", "1", "@k", "REDUCE", "SUM", "1", "@first", "AS", "heads", "SORTBY", "2", "@heads", "DESC", "MAX", "4"},
		{"GROUPBY", "1", "@s", "REDUCE", "TOLIST", "1", "@g", "AS", "groups", "REDUCE", "FIRST_VALUE", "4", "@n", "BY", "@n", "DESC", "AS", "top", "SORTBY", "2", "@s", "ASC", "LIMIT", "0", "4"},
		{"LOAD", "*", "LIMIT", "3", "4"},
		{"LOAD", "3", "@t", "@n", "@s", "SORTBY", "2", "@n", "ASC", "MAX", "100"},
	}
	for round in 0 ..< 400 {
		args := make([dynamic]string, context.temp_allocator)
		pipeline := pipelines[order_next(&r, len(pipelines))]
		needs_number := false
		for word in pipeline {
			needs_number = needs_number || word == "@n * 2" || word == "@n > 10" || word == "@n > 3"
		}
		query := numbered[order_next(&r, len(numbered))] if needs_number else queries[order_next(&r, len(queries))]
		append(&args, "FT.AGGREGATE", indexes[order_next(&r, 2)], query)
		append(&args, ..pipeline)
		cursor := order_next(&r, 3) == 0
		if cursor {
			append(&args, "WITHCURSOR", "COUNT", "7")
			whole := order_cursor_pages(&c, args[:], true)
			part := order_cursor_pages(&c, args[:], false)
			if whole != part || len(part) == 0 || part[0] == '-' {
				testing.expectf(t, false, "seed %d round %d: cursor pages differ or fail for %v\nwhole: %q\npart:  %q", ORDER_TEST_SEED + 1, round, args[:], whole, part)
				break
			}
			continue
		}
		whole := order_call(&c, cmd_ft_aggregate, args[:], true)
		part := order_call(&c, cmd_ft_aggregate, args[:], false)
		if whole.reply != part.reply || len(part.reply) == 0 || part.reply[0] == '-' {
			testing.expectf(t, false, "seed %d round %d: replies differ or fail for %v\nwhole: %q\npart:  %q", ORDER_TEST_SEED + 1, round, args[:], whole.reply, part.reply)
			break
		}
	}
	testing.expect_value(t, ft_cursor_count, 0)
}

@(test)
search_hits_are_put_in_id_order :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	r := Order_Random{ORDER_TEST_SEED + 2}
	sizes := [?]int{0, 1, 2, 63, 64, 65, 500, 5000}
	for n in sizes {
		for spread in ([?]int{1, 3000, 800_000}) {
			hits := make([]fi.Hit, n, context.temp_allocator)
			for &hit, i in hits {
				hit = {doc = u32(i * spread + 1), score = f64(i)}
			}
			for i := n - 1; i > 0; i -= 1 {
				j := order_next(&r, i + 1)
				hits[i], hits[j] = hits[j], hits[i]
			}
			search_hits_by_id(hits)
			for hit, i in hits {
				if hit.doc != u32(i * spread + 1) || hit.score != f64(i) {
					testing.expectf(t, false, "seed %d: %d hits with spread %d are out of order at %d", ORDER_TEST_SEED + 2, n, spread, i)
					break
				}
			}
		}
	}
}

@(test)
search_deadline_is_sampled_and_never_lost :: proc(t: ^testing.T) {
	defer search_work = {}
	search_work = {}
	state := Search_Query_State{deadline = max(u64)}
	testing.expect(t, !search_deadline_sampled(&state))
	testing.expect_value(t, search_work[.Clock_Reads], 1)
	state.deadline = 1
	for _ in 1 ..< SEARCH_DEADLINE_STRIDE {
		testing.expect(t, !search_deadline_sampled(&state))
	}
	testing.expect_value(t, search_work[.Clock_Reads], 1)
	testing.expect(t, search_deadline_sampled(&state))
	testing.expect_value(t, search_work[.Clock_Reads], 2)
	testing.expect_value(t, search_work[.Deadline_Checks], SEARCH_DEADLINE_STRIDE + 1)
	testing.expect(t, search_deadline_sampled(&state))
	testing.expect_value(t, search_work[.Clock_Reads], 2)
	late := Search_Query_State{deadline = max(u64)}
	testing.expect(t, !search_deadline_sampled(&late))
	late.deadline = 1
	testing.expect(t, !search_deadline_sampled(&late))
	testing.expect(t, search_deadline_reached(&late))
	testing.expect(t, search_deadline_sampled(&late))
	none: Search_Query_State
	testing.expect(t, !search_deadline_sampled(&none) && !search_deadline_reached(&none))
}

@(private = "file")
order_reference_tokens: int

@(private = "file")
order_snippet_reference :: proc(index: ^Search_Index, snippet: ^Search_Snippet, row: ^Search_Row, source, name, value: string) -> string {
	variant := snippet.highlight.on || snippet.summary.on
	if !variant || value == "" {
		return value
	}
	highlight := search_snippet_select(&snippet.highlight, source, name)
	summary := search_snippet_select(&snippet.summary, source, name)
	if !highlight && !summary {
		return value
	}
	field: ^fi.Field
	for &item in index.spec.definition.fields {
		if item.kind == .Text && item.name == name && item.source == source {
			field = &item
			break
		}
	}
	if field == nil {
		return value
	}
	a := context.temp_allocator
	tok: tx.Doc_Tokenizer
	tx.doc_tokenizer_init(&tok, a)
	tx.doc_tokenizer_reset(&tok, transmute([]u8)value)
	folded := make([dynamic]u8, a)
	words := make([dynamic]Search_Span, a)
	matches := make([dynamic]int, a)
	token: tx.Token
	stemmers: tx.Stemmers
	fi.install_stemmers(&stemmers)
	stemmer := stemmers[index.spec.definition.language]
	stem_buf := make([dynamic]u8, a)
	for tx.doc_tokenizer_next(&tok, &token) {
		order_reference_tokens += 1
		append(&words, Search_Span{token.start, token.end})
		clear(&folded)
		tx.fold(token.text, token.tail, &folded)
		hit := false
		for match in row.matches {
			if match == string(folded[:]) {
				hit = true
				break
			}
			if !field.no_stem && stemmer != nil && len(match) > 0 && match[0] == tx.STEM_PREFIX {
				resize(&stem_buf, 2 * len(folded) + 16)
				stem, ok := stemmer(folded[:], stem_buf[:])
				if ok && string(stem) == match[1:] {
					hit = true
					break
				}
			}
		}
		if hit {
			append(&matches, len(words) - 1)
		}
	}
	tags := snippet.highlight.tags.? or_else [2]string{"<b>", "</b>"}
	if !highlight {
		tags = {}
	}
	out := strings.builder_make(a)
	if !summary {
		search_snippet_append(&out, value, words[:], matches[:], {0, len(value)}, tags)
		return strings.to_string(out)
	}
	fragments := snippet.summary.fragments.? or_else 3
	separator := snippet.summary.separator.? or_else "... "
	length := min(10, snippet.summary.length.? or_else 20)
	if len(matches) == 0 {
		if len(words) != 0 && fragments > 0 {
			n := min(len(words), max(1, snippet.summary.length.? or_else 20))
			strings.write_string(&out, value[:words[n-1].end])
			strings.write_string(&out, separator)
		}
		return strings.to_string(out)
	}
	for at, emitted := 0, 0; at < len(matches) && emitted < fragments; emitted += 1 {
		next := at + 1
		for next < len(matches) && words[matches[next]].start - words[matches[next-1]].end <= 45 {
			next += 1
		}
		first, last := matches[at], matches[next-1]
		span := Search_Span{words[first].start, words[last].end}
		for i := first - 1; i >= 0 && words[first].start - words[i].start <= length; i -= 1 {
			span.start = words[i].start
		}
		for i := last + 1; i < len(words) && words[i].end - words[last].end < length; i += 1 {
			span.end = words[i].end
		}
		search_snippet_append(&out, value, words[:], matches[at:next], span, tags)
		strings.write_string(&out, separator)
		at = next
	}
	return strings.to_string(out)
}

@(private = "file")
order_numbers_setup :: proc(t: ^testing.T, c: ^Conn, n: int) {
	order_setup(t, c, n)
	testing.expect_value(t, set_test_call(c, cmd_ft_create, []string{"FT.CREATE", "ords", "PREFIX", "1", "o:", "SCHEMA", "g", "TAG", "SORTABLE", "n", "NUMERIC", "SORTABLE", "k", "NUMERIC", "SORTABLE", "s", "TEXT", "SORTABLE", "first", "AS", "head", "NUMERIC"}), "+OK\r\n")
	edits := [?]string{"-0", "0", "0.0", "-0.0", "1e2", "0x10", "inf", "-inf", "007", "3.50", "-7", "12345678901234567890", "1e-3", "+4", ".5"}
	for value, i in edits {
		set_test_call(c, cmd_hset, []string{"HSET", fmt.tprintf("o:%d", 10 + i * 3), "n", value})
		set_test_call(c, cmd_hset, []string{"HSET", fmt.tprintf("o:%d", 11 + i * 3), "k", value, "g", "T Mixed"})
	}
	for i in 0 ..< n / 30 {
		set_test_call(c, cmd_del, []string{"DEL", fmt.tprintf("o:%d", 100 + i * 7)})
		set_test_call(c, cmd_hdel, []string{"HDEL", fmt.tprintf("o:%d", 101 + i * 7), "n"})
		set_test_call(c, cmd_hset, []string{"HSET", fmt.tprintf("o:%d", 102 + i * 7), "n", fmt.tprintf("%d", i - 3)})
		set_test_call(c, cmd_hset, []string{"HSET", fmt.tprintf("o:new%d", i), "n", fmt.tprintf("%d.25", i), "g", "fresh", "first", "2"})
	}
}

@(private = "file")
order_numbers_cleanup :: proc(c: ^Conn) {
	set_test_call(c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "ords"})
	order_cleanup(c)
}

@(test)
search_pipeline_numbers_come_from_the_index :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	c: Conn
	n := 900
	order_numbers_setup(t, &c, n)
	defer order_numbers_cleanup(&c)
	queries := [?]string{"*", "@n:[-inf inf]", "@g:{t3}", "alpha", "@n:[5 20]", "@k:[0 3]"}
	pipelines := [?][]string{
		{"LOAD", "1", "@n", "SORTBY", "2", "@n", "ASC", "MAX", "2000"},
		{"LOAD", "4", "@n", "AS", "num", "@k", "APPLY", "@num * 2 + @k", "AS", "x", "SORTBY", "4", "@x", "DESC", "@num", "ASC", "LIMIT", "0", "50"},
		{"LOAD", "1", "@n", "APPLY", "1 / @n", "AS", "inverse", "SORTBY", "2", "@inverse", "DESC", "MAX", "2000"},
		{"GROUPBY", "1", "@g", "REDUCE", "SUM", "1", "@n", "AS", "s", "REDUCE", "MIN", "1", "@n", "AS", "lo", "REDUCE", "MAX", "1", "@n", "AS", "hi", "REDUCE", "AVG", "1", "@k", "AS", "mean", "REDUCE", "COUNT_DISTINCT", "1", "@n", "AS", "d", "REDUCE", "STDDEV", "1", "@head", "AS", "dev", "REDUCE", "QUANTILE", "2", "@n", "0.5", "AS", "q", "REDUCE", "TOLIST", "1", "@k", "AS", "ks", "REDUCE", "COUNT_DISTINCTISH", "1", "@k", "AS", "about", "SORTBY", "2", "@g", "ASC"},
		{"GROUPBY", "1", "@n", "REDUCE", "COUNT", "0", "AS", "c", "SORTBY", "2", "@n", "ASC", "LIMIT", "0", "100"},
		{"LOAD", "1", "@n", "FILTER", "@n < 12", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c", "SORTBY", "2", "@g", "ASC"},
		{"SORTBY", "2", "@n", "DESC", "LIMIT", "0", "20"},
		{"GROUPBY", "2", "@k", "@head", "REDUCE", "FIRST_VALUE", "4", "@n", "BY", "@n", "ASC", "AS", "low", "REDUCE", "COUNT", "0", "AS", "c", "SORTBY", "4", "@k", "ASC", "@head", "ASC"},
		{"LOAD", "2", "@n", "@n", "LIMIT", "0", "30"},
		{"LOAD", "1", "@k", "SORTBY", "2", "@k", "ASC", "LIMIT", "0", "5", "LOAD", "1", "@n"},
		{"APPLY", "@n + @k", "AS", "both", "FILTER", "@both > 6", "SORTBY", "4", "@both", "ASC", "@n", "DESC", "MAX", "2000"},
		{"APPLY", "floor(@n / 10)", "AS", "tens", "GROUPBY", "1", "@tens", "REDUCE", "COUNT", "0", "AS", "c", "REDUCE", "MAX", "1", "@k", "AS", "top", "SORTBY", "2", "@tens", "ASC"},
		{"LOAD", "2", "@head", "@n", "GROUPBY", "1", "@head", "REDUCE", "COLLECT", "8", "FIELDS", "2", "@n", "@head", "SORTBY", "2", "@n", "DESC", "AS", "kept", "SORTBY", "2", "@head", "ASC"},
		{"GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c", "SORTBY", "2", "@g", "ASC", "LIMIT", "0", "50"},
		{"LOAD", "*", "SORTBY", "2", "@n", "ASC", "LIMIT", "0", "12"},
		{"LOAD", "1", "@__key", "SORTBY", "4", "@n", "ASC", "@__key", "DESC", "MAX", "2000"},
		{"LOAD", "2", "@t", "@s", "LIMIT", "2", "5"},
		{"LOAD", "1", "@n", "APPLY", "@n * 2", "AS", "twice", "LIMIT", "0", "200"},
		{"LOAD", "1", "@n", "APPLY", "@n * 2", "AS", "twice", "LIMIT", "3", "5", "SORTBY", "2", "@twice", "DESC"},
		{"LOAD", "1", "@n", "APPLY", "@n * 2", "AS", "twice", "LOAD", "1", "@k", "LIMIT", "0", "0"},
		{"LOAD", "1", "@s", "LIMIT", "10", "0"},
		{"LOAD", "1", "@n", "LIMIT", "0", "7", "LOAD", "1", "@k", "APPLY", "@k + 1", "AS", "next", "LIMIT", "1", "3"},
		{"LOAD", "1", "@k", "APPLY", "@k + 1", "AS", "next", "LIMIT", "0", "4"},
		{"LOAD", "1", "@s", "FILTER", "@s == 'fig'", "LIMIT", "0", "3"},
	}
	indexes := [?]string{"ord", "ords"}
	numbers_only := 0
	for index in indexes {
		for query in queries {
			for pipeline, which in pipelines {
				if index == "ord" && (which == 10 || which == 11) {
					continue
				}
				if index == "ord" && (which == 7 || which == 3 || which == 12) {
					continue
				}
				args := make([dynamic]string, context.temp_allocator)
				append(&args, "FT.AGGREGATE", index, query)
				append(&args, ..pipeline)
				whole := order_call(&c, cmd_ft_aggregate, args[:], true)
				part := order_call(&c, cmd_ft_aggregate, args[:], false)
				if whole.reply != part.reply || len(part.reply) == 0 || (part.reply[0] == '-' && (which == 0 || which == 13 || which == 16)) {
					testing.expectf(t, false, "seed %d: replies differ or fail for %v\nwhole: %q\npart:  %q", ORDER_TEST_SEED, args[:], whole.reply, part.reply)
					return
				}
				if which == 0 && (query == "*" || query == "@n:[-inf inf]") {
					numbers_only += 1
					log.infof("pipeline-work %s %s load n sortby n max | whole: documents %d fields %d entries %d cell blocks %d allocations %d bytes %d | new: documents %d fields %d entries %d cell blocks %d allocations %d bytes %d",
						index, query, whole.work[.Documents], whole.work[.Fields], whole.work[.Entries], whole.work[.Cell_Blocks], whole.allocations, whole.bytes,
						part.work[.Documents], part.work[.Fields], part.work[.Entries], part.work[.Cell_Blocks], part.allocations, part.bytes)
					testing.expect(t, whole.work[.Documents] > n / 2)
					testing.expect_value(t, whole.work[.Fields], whole.work[.Documents])
					testing.expect_value(t, whole.work[.Entries], 0)
					testing.expect(t, part.work[.Documents] <= whole.work[.Documents] / 4)
					testing.expect_value(t, part.work[.Fields], part.work[.Documents])
					if index == "ords" {
						testing.expect_value(t, part.work[.Entries], 0)
					} else {
						testing.expect(t, part.work[.Entries] > n / 2 && part.work[.Entries] <= 2 * n)
					}
					testing.expect_value(t, part.work[.Cell_Blocks], 1)
					testing.expect(t, whole.work[.Cell_Blocks] > n / 2)
				}
				if which == 13 {
					testing.expect_value(t, part.work[.Fields], part.work[.Documents])
					testing.expect_value(t, part.work[.Entries], 0)
				}
				if which == 16 && query == "*" {
					log.infof("pipeline-work %s load 2 limit 2 5 | whole: documents %d fields %d | new: documents %d fields %d", index, whole.work[.Documents], whole.work[.Fields], part.work[.Documents], part.work[.Fields])
					testing.expect(t, whole.work[.Documents] > n / 2)
					testing.expect_value(t, part.work[.Documents], 7)
					testing.expect(t, part.work[.Fields] <= 14)
				}
				cursor := make([dynamic]string, context.temp_allocator)
				append(&cursor, ..args[:])
				append(&cursor, "WITHCURSOR", "COUNT", "37")
				if which % 3 == 0 {
					if order_cursor_pages(&c, cursor[:], true) != order_cursor_pages(&c, cursor[:], false) {
						testing.expectf(t, false, "seed %d: cursor pages differ for %v", ORDER_TEST_SEED, cursor[:])
						return
					}
				}
			}
		}
	}
	testing.expect_value(t, numbers_only, 4)
	narrow := order_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "ord", "@n:[7 9] @g:{t3}", "LOAD", "1", "@n", "SORTBY", "2", "@n", "ASC"}, false)
	testing.expect_value(t, narrow.work[.Entries], 0)
	testing.expect(t, narrow.work[.Documents] > 0)
	testing.expect_value(t, narrow.work[.Fields], narrow.work[.Documents])
	kept := order_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "ords", "@n:[7 9] @g:{t3}", "LOAD", "1", "@n", "SORTBY", "2", "@n", "ASC"}, false)
	testing.expect_value(t, kept.work[.Entries], 0)
	testing.expect_value(t, kept.work[.Documents], 0)
	testing.expect_value(t, kept.work[.Fields], 0)
	for i in 0 ..< 40 {
		set_test_call(&c, cmd_hpexpire, []string{"HPEXPIRE", fmt.tprintf("o:%d", i * 11), "100000000", "FIELDS", "2", "n", "g"})
	}
	testing.expect_value(t, set_test_call(&c, cmd_pexpire, []string{"PEXPIRE", "o:6", "100000000"}), ":1\r\n")
	for pipeline, which in pipelines[:6] {
		if which == 2 {
			continue
		}
		args := make([dynamic]string, context.temp_allocator)
		append(&args, "FT.AGGREGATE", "ords", "*")
		append(&args, ..pipeline)
		whole := order_call(&c, cmd_ft_aggregate, args[:], true)
		part := order_call(&c, cmd_ft_aggregate, args[:], false)
		if whole.reply != part.reply || len(part.reply) == 0 || (part.reply[0] == '-' && which == 0) {
			testing.expectf(t, false, "seed %d: with deadlines set, replies differ or fail for %v\nwhole: %q\npart:  %q", ORDER_TEST_SEED, args[:], whole.reply, part.reply)
			return
		}
	}
	saved_now := srv.now_ms
	defer srv.now_ms = saved_now
	srv.now_ms = 5_000_000
	for i in 0 ..< 60 {
		set_test_call(&c, cmd_hpexpire, []string{"HPEXPIRE", fmt.tprintf("o:%d", 3 + i * 13), "1000", "FIELDS", "1", "n"})
	}
	for i in 0 ..< 20 {
		set_test_call(&c, cmd_pexpire, []string{"PEXPIRE", fmt.tprintf("o:%d", 7 + i * 17), "1000"})
	}
	srv.now_ms = 5_500_000
	for index in indexes {
		for pipeline, which in pipelines[:7] {
			if which == 2 || (index == "ord" && which == 3) {
				continue
			}
			args := make([dynamic]string, context.temp_allocator)
			append(&args, "FT.AGGREGATE", index, "*")
			append(&args, ..pipeline)
			whole := order_call(&c, cmd_ft_aggregate, args[:], true)
			part := order_call(&c, cmd_ft_aggregate, args[:], false)
			if whole.reply != part.reply || len(part.reply) == 0 || (part.reply[0] == '-' && which == 0) {
				testing.expectf(t, false, "seed %d: with deadlines passed, replies differ or fail for %v\nwhole: %q\npart:  %q", ORDER_TEST_SEED, args[:], whole.reply, part.reply)
				return
			}
			if which == 0 {
				log.infof("pipeline-work %s after deadlines passed | whole: documents %d fields %d | new: documents %d fields %d entries %d", index, whole.work[.Documents], whole.work[.Fields], part.work[.Documents], part.work[.Fields], part.work[.Entries])
				if index == "ords" {
					testing.expect_value(t, part.work[.Entries], 0)
				} else {
					testing.expect(t, part.work[.Entries] > 0)
				}
			}
		}
	}
	testing.expect_value(t, ft_cursor_count, 0)
}

@(test)
search_pipeline_full_sort_uses_keys :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	defer search_work = {}
	r := Order_Random{ORDER_TEST_SEED + 4}
	for round in 0 ..< 300 {
		n := order_next(&r, 400)
		mixed := order_next(&r, 5) == 0
		rows := make([]FT_Row, n, context.temp_allocator)
		for &row, i in rows {
			row.order = i
			row.doc.id = u32(order_next(&r, 50) + 1)
			switch order_next(&r, 8) {
			case 0:
			case 1:
				ft_set_cell(&row, "a", nil)
			case 2:
				ft_set_cell(&row, "a", math.nan_f64())
			case 3:
				if mixed {
					ft_set_cell(&row, "a", fmt.tprintf("%d", order_next(&r, 30)))
				} else {
					ft_set_cell(&row, "a", i64(order_next(&r, 12)))
				}
			case:
				ft_set_cell(&row, "a", f64(order_next(&r, 12)) - 0.5)
			}
			if order_next(&r, 6) != 0 {
				ft_set_cell(&row, "b", fmt.tprintf("w%d", order_next(&r, 4)))
			}
		}
		order := []FT_Order{{"a", order_next(&r, 2) == 0}, {"b", order_next(&r, 2) == 0}}
		if order_next(&r, 4) == 0 {
			order = order[:1]
		}
		expected := slice.clone(rows, context.temp_allocator)
		local := order
		slice.sort_by_with_data(expected, ft_row_before, &local)
		keep := n if order_next(&r, 2) == 0 else n / 2 + 1 + order_next(&r, n / 2 + 1)
		search_work = {}
		ft_rows_first(rows, keep, order)
		if !ft_order_total(expected, order) {
			testing.expect(t, mixed)
			continue
		}
		for i in 0 ..< n {
			if rows[i].order != expected[i].order {
				testing.expectf(t, false, "seed %d round %d: %d rows keep %d differ at %d", ORDER_TEST_SEED + 4, round, n, keep, i)
				return
			}
		}
		if n >= FT_KEYED_SORT_ROWS {
			testing.expect(t, search_work[.Compared] <= 3 * n * 10 + 64)
		}
	}
	numbers := [?]f64{0, math.inf_f64(1), math.inf_f64(-1), 1e300, -1e300, 0.5, -0.5, 3, 3, 7}
	keyed := 0
	for round in 0 ..< 200 {
		n := 16 + order_next(&r, 300)
		rows := make([]FT_Row, n, context.temp_allocator)
		for &row, i in rows {
			row.order = i
			row.doc.id = u32(order_next(&r, 40))
			value := numbers[order_next(&r, len(numbers))]
			if order_next(&r, 3) == 0 {
				value = f64(order_next(&r, 9)) - 4
			}
			if value == 0 && order_next(&r, 2) == 0 {
				value = -value
			}
			ft_set_cell(&row, "a", value)
		}
		order := []FT_Order{{"a", order_next(&r, 2) == 0}}
		expected := slice.clone(rows, context.temp_allocator)
		local := order
		slice.sort_by_with_data(expected, ft_row_before, &local)
		search_work = {}
		ft_rows_first(rows, n, order)
		keyed += search_work[.Keyed]
		for i in 0 ..< n {
			if rows[i].order != expected[i].order {
				testing.expectf(t, false, "seed %d number round %d: %d rows differ at %d", ORDER_TEST_SEED + 4, round, n, i)
				return
			}
		}
	}
	testing.expect(t, keyed > 150)
}

@(test)
search_snippets_equal_the_whole_scan :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	c: Conn
	order_setup(t, &c, 4)
	defer order_cleanup(&c)
	index := search_find("ord", search_scope())
	if index == nil {
		testing.expect(t, false, "the index is missing")
		return
	}
	a := context.temp_allocator
	r := Order_Random{ORDER_TEST_SEED + 3}
	vocabulary := [?]string{"alpha", "Alpha", "running", "runs", "beta", "gamma", "delta", "a", "fig-tree", "\u00fcber", "x", "the", "connected", "connection", "CONNECTING", "ran"}
	fillers := [?]string{" ", " ", " ", "  ", ", ", " - ", "\t", ". ", "... ", "                                                  ", " (a very long aside that holds no word of note at all, none) "}
	stemmers: tx.Stemmers
	fi.install_stemmers(&stemmers)
	stemmer := stemmers[index.spec.definition.language]
	testing.expect(t, stemmer != nil)
	separators := [?]string{"... ", "|", ""}
	visited, scanned := 0, 0
	shared: Search_Snippet
	for round in 0 ..< 4000 {
		text := strings.builder_make(a)
		words := order_next(&r, 70)
		if order_next(&r, 6) == 0 {
			words = order_next(&r, 600)
		}
		for _ in 0 ..< words {
			strings.write_string(&text, vocabulary[order_next(&r, len(vocabulary))])
			strings.write_string(&text, fillers[order_next(&r, len(fillers))])
		}
		value := strings.to_string(text)
		terms := make([dynamic]string, a)
		for _ in 0 ..< order_next(&r, 5) {
			word := vocabulary[order_next(&r, len(vocabulary))]
			folded := make([dynamic]u8, a)
			tx.fold(transmute([]u8)word, nil, &folded)
			if order_next(&r, 2) == 0 {
				append(&terms, string(folded[:]))
			} else {
				buffer := make([]u8, 2 * len(folded) + 16, a)
				if stem, ok := stemmer(folded[:], buffer); ok {
					append(&terms, fmt.tprintf("+%s", string(stem)))
				}
			}
		}
		row := Search_Row{matches = terms[:]}
		snippet := Search_Snippet{work = shared.work}
		mode := order_next(&r, 3)
		snippet.highlight.on = mode != 0
		snippet.summary.on = mode != 1
		if order_next(&r, 3) == 0 {
			snippet.highlight.tags = [2]string{"[", "]"}
		}
		if order_next(&r, 2) == 0 {
			snippet.summary.fragments = order_next(&r, 5)
		}
		if order_next(&r, 2) == 0 {
			snippet.summary.length = order_next(&r, 26)
		}
		if order_next(&r, 3) == 0 {
			snippet.summary.separator = separators[order_next(&r, len(separators))]
		}
		field := "t" if order_next(&r, 3) != 0 else "s"
		if order_next(&r, 5) == 0 {
			names := make([][]u8, 1, a)
			names[0] = transmute([]u8)(field if order_next(&r, 2) == 0 else "other")
			if order_next(&r, 2) == 0 {
				snippet.highlight.fields = names
			} else {
				snippet.summary.fields = names
			}
		}
		reference := snippet
		reference.work = nil
		order_reference_tokens = 0
		search_work = {}
		want := order_snippet_reference(index, &reference, &row, field, field, value)
		got := search_snippet_value(index, &snippet, &row, field, field, value)
		shared.work = snippet.work
		visited += search_work[.Tokens]
		scanned += order_reference_tokens
		if got != want || search_work[.Tokens] > order_reference_tokens {
			testing.expectf(t, false, "seed %d round %d: field %s terms %v options %v\nvalue %q\nwant %q\ngot  %q", ORDER_TEST_SEED + 3, round, field, terms[:], snippet, value, want, got)
			return
		}
	}
	log.infof("snippet-work tokens visited %d of %d scanned by the whole scan", visited, scanned)
	testing.expect(t, visited < scanned)
	long := strings.builder_make(a)
	strings.write_string(&long, "x x alpha x x")
	for _ in 0 ..< 5000 {
		strings.write_string(&long, " the beta gamma delta")
	}
	row := Search_Row{matches = []string{"alpha"}}
	snippet := Search_Snippet{summary = {on = true, fragments = 1}}
	reference := snippet
	order_reference_tokens = 0
	search_work = {}
	want := order_snippet_reference(index, &reference, &row, "t", "t", strings.to_string(long))
	got := search_snippet_value(index, &snippet, &row, "t", "t", strings.to_string(long))
	testing.expect_value(t, got, want)
	testing.expect_value(t, order_reference_tokens, 20005)
	testing.expect(t, search_work[.Tokens] <= 20)
	search_work = {}
}

@(test)
search_snippets_take_matched_terms_for_the_page :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	c: Conn
	order_setup(t, &c, 400)
	defer order_cleanup(&c)
	r := Order_Random{ORDER_TEST_SEED + 5}
	queries := [?]string{"alpha", "alpha|gamma", "@t:beta", "alpha -delta", "@s:fig", "*", "@g:{t3}", "@n:[5 30] gamma", "alph*", "\"alpha beta\"", "beta gamma", "@t:alpha | @s:fig"}
	snippets := [?][]string{
		{"HIGHLIGHT"},
		{"HIGHLIGHT", "FIELDS", "1", "t", "TAGS", "[", "]"},
		{"SUMMARIZE"},
		{"SUMMARIZE", "FIELDS", "1", "t", "FRAGS", "2", "LEN", "3"},
		{"SUMMARIZE", "FRAGS", "1", "LEN", "1", "SEPARATOR", "|", "HIGHLIGHT"},
		{"HIGHLIGHT", "FIELDS", "2", "t", "s", "SUMMARIZE", "FIELDS", "1", "s", "FRAGS", "0"},
	}
	sorts := [?][]string{{}, {}, {"SORTBY", "n", "ASC"}, {"SORTBY", "s", "DESC"}, {"SORTBY", "k", "ASC"}}
	limits := [?][2]string{{"0", "0"}, {"0", "1"}, {"0", "10"}, {"3", "7"}, {"50", "10"}, {"0", "1000"}, {"390", "20"}}
	marked, answered, passes, rejects := 0, 0, 0, 0
	for round in 0 ..< 700 {
		args := make([dynamic]string, context.temp_allocator)
		index := "ord" if order_next(&r, 3) != 0 else "jord"
		append(&args, "FT.SEARCH", index, queries[order_next(&r, len(queries))])
		if order_next(&r, 3) == 0 {
			append(&args, "WITHSCORES")
			if order_next(&r, 4) == 0 {
				append(&args, "EXPLAINSCORE")
			}
		}
		if order_next(&r, 6) == 0 {
			append(&args, "INKEYS", "6")
			for _ in 0 ..< 6 {
				append(&args, fmt.tprintf("%s:%d", "o" if index == "ord" else "j", order_next(&r, 400)))
			}
		}
		append(&args, ..sorts[order_next(&r, len(sorts))])
		limit := limits[order_next(&r, len(limits))]
		append(&args, "LIMIT", limit[0], limit[1])
		if index == "jord" || order_next(&r, 2) == 0 {
			append(&args, "RETURN", "3", "t", "s", "n")
		} else if order_next(&r, 8) == 0 {
			append(&args, "NOCONTENT")
		}
		append(&args, ..snippets[order_next(&r, len(snippets))])
		if order_next(&r, 4) == 0 {
			append(&args, "DIALECT", "3" if order_next(&r, 2) == 0 else "4")
		}
		whole := order_call(&c, cmd_ft_search, args[:], true)
		part := order_call(&c, cmd_ft_search, args[:], false)
		if whole.reply != part.reply || len(part.reply) == 0 {
			testing.expectf(t, false, "seed %d round %d: replies differ for %v\nwhole: %q\npart:  %q", ORDER_TEST_SEED + 5, round, args[:], whole.reply, part.reply)
			return
		}
		answered += int(part.reply[0] != '-')
		marked += int(strings.contains(part.reply, "<b>") || strings.contains(part.reply, "[alpha]") || strings.contains(part.reply, "[beta]"))
		passes += part.work[.Second_Passes]
		rejects += part.work[.Page_Rejects]
		testing.expect_value(t, whole.work[.Second_Passes], 0)
	}
	log.infof("snippet-replies %d answered, %d with marked terms, %d with a second pass for the page, %d candidates turned away by id in those passes", answered, marked, passes, rejects)
	testing.expect(t, rejects > passes)
	testing.expect(t, answered > 400)
	testing.expect(t, marked > 60)
	testing.expect(t, passes > 100)
}

@(test)
search_pipeline_work_of_the_timed_shapes :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 20}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer {
		set_test_call(&c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "agg"})
		ft_cursor_shutdown()
		db_flush_all()
		stats_reset()
		runtime.heap_free(c.wbuf)
		search_work = {}
		search_work_whole = false
	}
	testing.expect_value(t, set_test_call(&c, cmd_ft_create, []string{"FT.CREATE", "agg", "PREFIX", "1", "b:", "SCHEMA", "title", "TEXT", "tag", "TAG", "SORTABLE", "num", "NUMERIC", "SORTABLE"}), "+OK\r\n")
	n := 3200
	tags := 16
	r := Order_Random{ORDER_TEST_SEED + 6}
	words := [?]string{"amber", "basil", "cedar", "delta", "ember", "fennel", "gamma", "harbor"}
	titled := 0
	for i in 0 ..< n {
		first := words[order_next(&r, len(words))]
		second := words[order_next(&r, len(words))]
		titled += int(first == "amber" || second == "amber")
		set_test_call(&c, cmd_hset, []string{"HSET", fmt.tprintf("b:%d", i), "title", fmt.tprintf("%s %s", first, second), "body", "amber basil cedar delta ember fennel gamma harbor amber basil cedar delta",
			"tag", fmt.tprintf("t%d", i % tags), "num", fmt.tprintf("%d", (i * 7919) % n)})
	}
	half := fmt.tprintf("@num < %d", n / 2)
	most := fmt.tprintf("%d", n)
	shapes := [?]struct{name: string, args: []string}{
		{"group-count", {"FT.AGGREGATE", "agg", "*", "GROUPBY", "1", "@tag", "REDUCE", "COUNT", "0", "AS", "n", "SORTBY", "2", "@tag", "ASC", "LIMIT", "0", "50"}},
		{"group-reducers", {"FT.AGGREGATE", "agg", "@title:amber", "GROUPBY", "1", "@tag", "REDUCE", "SUM", "1", "@num", "AS", "s", "REDUCE", "MIN", "1", "@num", "AS", "lo", "REDUCE", "MAX", "1", "@num", "AS", "hi", "REDUCE", "COUNT_DISTINCT", "1", "@num", "AS", "d", "SORTBY", "2", "@tag", "ASC", "LIMIT", "0", "50"}},
		{"apply-sort", {"FT.AGGREGATE", "agg", "@tag:{t3}", "LOAD", "1", "@num", "APPLY", "@num * 2", "AS", "twice", "SORTBY", "2", "@twice", "DESC", "LIMIT", "0", "10"}},
		{"filter", {"FT.AGGREGATE", "agg", "*", "LOAD", "1", "@num", "FILTER", half, "GROUPBY", "1", "@tag", "REDUCE", "COUNT", "0", "AS", "n", "SORTBY", "2", "@tag", "ASC", "LIMIT", "0", "50"}},
		{"cursor", {"FT.AGGREGATE", "agg", "@tag:{t3}", "LOAD", "1", "@num", "SORTBY", "2", "@num", "ASC", "MAX", most, "WITHCURSOR", "COUNT", "5"}},
	}
	runs: [len(shapes)][2]Order_Run
	for shape, at in shapes {
		for mode in 0 ..< 2 {
			runs[at][mode] = order_call(&c, cmd_ft_aggregate, shape.args, mode == 0)
			ft_cursor_shutdown()
			w := runs[at][mode].work
			log.infof("shape-work %s | documents %d | %s | lookups for rows %d | hash fields read %d | index entries visited %d | cell blocks %d | rows ordered %d of %d offered | comparisons %d | temporary allocations %d | temporary bytes %d",
				shape.name, n, "old paths" if mode == 0 else "new", w[.Documents], w[.Fields], w[.Entries], w[.Cell_Blocks], w[.Ordered], w[.Offered], w[.Compared], runs[at][mode].allocations, runs[at][mode].bytes)
		}
		old_body, _ := order_cursor_id(runs[at][0].reply)
		new_body, _ := order_cursor_id(runs[at][1].reply)
		if shape.name != "cursor" {
			old_body, new_body = runs[at][0].reply, runs[at][1].reply
		}
		testing.expectf(t, old_body == new_body && len(new_body) > 0 && new_body[0] != '-', "%s: replies differ or fail\nold: %q\nnew: %q", shape.name, old_body, new_body)
	}
	tagged := n / tags
	testing.expect_value(t, runs[0][0].work[.Fields], n)
	testing.expect_value(t, runs[0][0].work[.Cell_Blocks], n)
	testing.expect_value(t, runs[1][0].work[.Fields], 2 * titled)
	testing.expect_value(t, runs[2][0].work[.Fields], tagged)
	testing.expect_value(t, runs[3][0].work[.Fields], n + n / 2)
	testing.expect_value(t, runs[4][0].work[.Fields], tagged)
	for &run in runs {
		testing.expect_value(t, run[1].work[.Fields], 0)
		testing.expect_value(t, run[1].work[.Documents], 0)
		testing.expect_value(t, run[1].work[.Entries], 0)
		testing.expect(t, run[1].work[.Cell_Blocks] <= 1)
	}
	testing.expect(t, runs[4][1].work[.Compared] < runs[4][0].work[.Compared] + tagged)
	ordered := []string{"FT.SEARCH", "agg", "@title:amber", "SORTBY", "num", "ASC", "NOCONTENT", "LIMIT", "0", "10"}
	read := order_call(&c, cmd_ft_search, ordered, true)
	held := order_call(&c, cmd_ft_search, ordered, false)
	testing.expect_value(t, held.reply, read.reply)
	testing.expect_value(t, read.work[.Documents], titled)
	testing.expect_value(t, held.work[.Documents], 10)
	testing.expect_value(t, held.work[.Entries], 0)
	log.infof("shape-work search sortby num limit 0 10 | documents %d | matching documents %d | old paths: lookups for rows %d | new: lookups for rows %d, index entries visited %d",
		n, titled, read.work[.Documents], held.work[.Documents], held.work[.Entries])
	marked := []string{"FT.SEARCH", "agg", "@title:amber", "SORTBY", "num", "ASC", "RETURN", "1", "title", "HIGHLIGHT", "FIELDS", "1", "title", "TAGS", "<b>", "</b>", "LIMIT", "0", "10"}
	tracked := order_call(&c, cmd_ft_search, marked, true)
	paged := order_call(&c, cmd_ft_search, marked, false)
	testing.expect_value(t, paged.reply, tracked.reply)
	testing.expect(t, strings.contains(paged.reply, "<b>amber</b>"))
	testing.expect_value(t, paged.work[.Second_Passes], 1)
	testing.expect_value(t, paged.work[.Page_Rejects], titled - 10)
	log.infof("shape-work highlight | documents %d | matching documents %d | old paths: matched terms kept for every match | new: second passes %d, candidates turned away by id %d, rows given their terms 10",
		n, titled, paged.work[.Second_Passes], paged.work[.Page_Rejects])
}

@(private = "file")
order_number_agrees :: proc(t: ^testing.T, text: string) -> bool {
	want, want_ok := fi.number_parse(text)
	got, got_ok := search_text_number(transmute([]u8)text)
	if want_ok != got_ok || transmute(u64)want != transmute(u64)got {
		testing.expectf(t, false, "seed %d: %q parses to %v %v, the whole parser gives %v %v", ORDER_TEST_SEED + 7, text, got, got_ok, want, want_ok)
		return false
	}
	return true
}

@(test)
search_plain_numbers_parse_as_before :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect(t, !search_order_whole())
	fixed := [?]string{"", "-", "0", "-0", "00", "-00", "007", "-007", "999999999999999", "9999999999999999", "-999999999999999", "123456789012345",
		"1234567890123456", "9007199254740993", "1e5", "0x10", " 5", "5 ", "+5", "--5", "5-", "inf", "nan", "1.0", ".5", "12a", "-1", "4294967296"}
	for text in fixed {
		if !order_number_agrees(t, text) {
			return
		}
	}
	r := Order_Random{ORDER_TEST_SEED + 7}
	alphabet := "0123456789012345678901234567890123456789-+.e x"
	for _ in 0 ..< 30000 {
		buffer: [20]u8
		n := order_next(&r, 19)
		for i in 0 ..< n {
			buffer[i] = alphabet[order_next(&r, len(alphabet))]
		}
		if order_next(&r, 4) == 0 && n > 0 {
			buffer[0] = '-'
		}
		if !order_number_agrees(t, string(buffer[:n])) {
			return
		}
	}
	edges := [?]i64{0, 1, -1, 9007199254740991, -9007199254740991, 9007199254740992, -9007199254740992, 9007199254740993, -9007199254740993, max(i64), min(i64)}
	for round in 0 ..< 6000 {
		v := edges[round] if round < len(edges) else i64(order_next(&r, 1 << 30)) << uint(order_next(&r, 34))
		if round >= len(edges) && order_next(&r, 2) == 0 {
			v = -v
		}
		want, want_ok := fi.number_parse(fmt.tprintf("%d", v))
		got, got_ok := search_hash_number(ht.Value{ival = v, is_int = true})
		if want_ok != got_ok || transmute(u64)want != transmute(u64)got {
			testing.expectf(t, false, "seed %d: the integer %d reads as %v %v, the whole parser gives %v %v", ORDER_TEST_SEED + 7, v, got, got_ok, want, want_ok)
			return
		}
	}
}

@(test)
search_snippets_second_pass_keeps_the_first_deadline :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	c: Conn
	order_setup(t, &c, 60)
	defer order_cleanup(&c)
	defer search_deadline_seen = {}
	defer search_deadline_carry = {}
	search_deadline_seen = {}
	reply := set_test_call(&c, cmd_ft_search, []string{"FT.SEARCH", "ord", "alpha", "HIGHLIGHT", "LIMIT", "0", "5", "TIMEOUT", "100000"})
	testing.expectf(t, len(reply) > 0 && reply[0] != '-' && strings.contains(reply, "<b>alpha</b>"), "the highlighted search answered %q", reply)
	testing.expect(t, search_deadline_seen[0] != 0)
	testing.expect_value(t, search_deadline_seen[1], search_deadline_seen[0])
	index := search_find("ord", search_scope())
	if index == nil || index.partitions[search_scope()] == nil {
		testing.expect(t, false, "the index or its partition is missing")
		return
	}
	data := &index.partitions[search_scope()].data
	args := [][]u8{set_test_bytes("HIGHLIGHT"), set_test_bytes("LIMIT"), set_test_bytes("0"), set_test_bytes("5"), set_test_bytes("TIMEOUT"), set_test_bytes("100000")}
	request, problem := search_request_parse(args)
	testing.expect_value(t, problem, "")
	testing.expect(t, request.snippet.started != 0)
	parsed, error := fi.parse(data, "alpha", request.query_options)
	defer fq.parsed_destroy(parsed)
	testing.expect(t, error.code == .None)
	rows := make([dynamic]Search_Row, context.temp_allocator)
	for id in 1 ..= 20 {
		if doc := dt.get(&data.docs, u32(id)); doc != nil {
			append(&rows, Search_Row{key = doc.key, scope = search_scope(), id = u32(id)})
		}
	}
	testing.expect(t, len(rows) > 5)
	request.snippet.parsed = parsed
	request.snippet.deferred = true
	request.snippet.deadline = mono_posix_ns() + 1
	c.wlen, c.wpos = 0, 0
	spent := new(Search_Page_View, context.temp_allocator)
	answered := search_snippet_matches(&c, spent, index, &request, rows[:])
	search_query_view_close(&spent.view)
	late := string(c.wbuf[:c.wlen])
	testing.expectf(t, !answered && len(late) > 0 && late[0] == '-' && strings.contains(late, "Timeout limit was reached"), "a second pass with a spent deadline answered %v %q", answered, late)
	for &row in rows {
		row.matches = nil
	}
	request.snippet.deadline = mono_posix_ns() + 60_000_000_000
	c.wlen, c.wpos = 0, 0
	fresh := new(Search_Page_View, context.temp_allocator)
	answered = search_snippet_matches(&c, fresh, index, &request, rows[:])
	marked := 0
	for &row in rows {
		marked += int(len(row.matches) != 0)
	}
	search_query_view_close(&fresh.view)
	testing.expect(t, answered && c.wlen == 0 && marked > 0)
	search_deadline_carry = {false, 12345}
	search_snippet_deadline(&request)
	testing.expect_value(t, request.snippet.deadline, 12345)
	testing.expect_value(t, search_deadline_carry, Search_Deadline_Carry{})
	request.snippet.started = 7_000_000
	search_deadline_carry = {true, 0}
	search_snippet_deadline(&request)
	testing.expect_value(t, request.snippet.deadline, 7_000_000 + 100_000 * 1_000_000)
	for &row in rows {
		row.matches = nil
	}
	c.wlen, c.wpos = 0, 0
	stale := new(Search_Page_View, context.temp_allocator)
	answered = search_snippet_matches(&c, stale, index, &request, rows[:])
	search_query_view_close(&stale.view)
	testing.expect(t, !answered && strings.contains(string(c.wbuf[:c.wlen]), "Timeout limit was reached"))
	request.timeout_ms = 0
	search_deadline_carry = {false, 12345}
	search_snippet_deadline(&request)
	testing.expect_value(t, request.snippet.deadline, 0)
}

@(private = "file")
order_store_setup :: proc(t: ^testing.T, c: ^Conn, n: int) {
	order_setup(t, c, n)
	testing.expect_value(t, set_test_call(c, cmd_ft_create, []string{"FT.CREATE", "st", "PREFIX", "1", "o:", "SCHEMA", "g", "TAG", "SORTABLE", "g", "AS", "gu", "TAG", "SORTABLE", "UNF", "s", "TEXT", "SORTABLE", "s", "AS", "su", "TEXT", "SORTABLE", "UNF",
		"n", "NUMERIC", "SORTABLE", "k", "AS", "kn", "NUMERIC", "SORTABLE", "NOINDEX", "t", "AS", "tn", "TEXT", "SORTABLE", "NOINDEX", "first", "NUMERIC"}), "+OK\r\n")
	groups := [?]string{"Red", "RED", "red", "", " red", "red,", "red,blue", "Straße", "ÉCOLE", "école", "007", "7"}
	numbers := [?]string{"-0", "0", "0.0", "1e2", "0x10", "inf", "-inf", "007", "3.50", "-7", "12345678901234567890", "1e-3", "+4", ".5"}
	odd := [?]string{"abc", "", "12", "1e", "0x1p3"}
	for value, i in groups {
		set_test_call(c, cmd_hset, []string{"HSET", fmt.tprintf("o:%d", 5 + i * 4), "g", value, "s", value})
		set_test_call(c, cmd_hset, []string{"HSET", fmt.tprintf("o:%d", 6 + i * 4), "g", value})
	}
	for value, i in numbers {
		set_test_call(c, cmd_hset, []string{"HSET", fmt.tprintf("o:%d", 60 + i * 3), "n", value})
	}
	for value, i in odd {
		set_test_call(c, cmd_hset, []string{"HSET", fmt.tprintf("o:%d", 110 + i * 3), "k", value})
		set_test_call(c, cmd_hset, []string{"HSET", fmt.tprintf("o:%d", 111 + i * 3), "s", "12345"})
	}
	for i in 0 ..< n / 25 {
		set_test_call(c, cmd_del, []string{"DEL", fmt.tprintf("o:%d", 130 + i * 9)})
		set_test_call(c, cmd_hdel, []string{"HDEL", fmt.tprintf("o:%d", 131 + i * 9), "g"})
		set_test_call(c, cmd_hdel, []string{"HDEL", fmt.tprintf("o:%d", 132 + i * 9), "n", "s"})
		set_test_call(c, cmd_hset, []string{"HSET", fmt.tprintf("o:%d", 133 + i * 9), "g", fmt.tprintf("T%d", i % 5), "n", fmt.tprintf("%d.5", i)})
		set_test_call(c, cmd_hincrby, []string{"HINCRBY", fmt.tprintf("o:%d", 134 + i * 9), "n", "3"})
		set_test_call(c, cmd_hset, []string{"HSET", fmt.tprintf("o:fresh%d", i), "g", "fresh", "s", "Fresh Words", "n", fmt.tprintf("%d", i)})
	}
}

@(private = "file")
ORDER_STORE_PIPELINES := [?][]string {
	{"GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"},
	{"GROUPBY", "1", "@gu", "REDUCE", "COUNT", "0", "AS", "c", "SORTBY", "2", "@c", "DESC", "MAX", "100"},
	{"GROUPBY", "1", "@s", "REDUCE", "COUNT", "0", "AS", "c", "REDUCE", "SUM", "1", "@n", "AS", "sum", "REDUCE", "AVG", "1", "@kn", "AS", "avg", "REDUCE", "MIN", "1", "@n", "AS", "lo", "REDUCE", "MAX", "1", "@n", "AS", "hi"},
	{"GROUPBY", "1", "@su", "REDUCE", "COUNT_DISTINCT", "1", "@g", "AS", "d", "REDUCE", "TOLIST", "1", "@gu", "AS", "l", "REDUCE", "STDDEV", "1", "@n", "AS", "dev", "REDUCE", "QUANTILE", "2", "@n", "0.5", "AS", "q", "REDUCE", "COUNT_DISTINCTISH", "1", "@s", "AS", "about"},
	{"GROUPBY", "1", "@tn", "REDUCE", "COUNT", "0", "AS", "c"},
	{"GROUPBY", "2", "@g", "@s", "REDUCE", "COUNT", "0", "AS", "c"},
	{"GROUPBY", "1", "@n", "REDUCE", "COUNT", "0", "AS", "c"},
	{"GROUPBY", "1", "@g", "REDUCE", "FIRST_VALUE", "4", "@n", "BY", "@kn", "ASC", "AS", "f"},
	{"GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "g"},
	{"GROUPBY", "1", "@g", "REDUCE", "SUM", "1", "@n", "AS", "c", "REDUCE", "COUNT", "0", "AS", "c"},
	{"LOAD", "4", "@g", "@gu", "@s", "@su", "SORTBY", "2", "@n", "ASC", "MAX", "2000"},
	{"LOAD", "3", "@n", "@kn", "@tn", "LIMIT", "0", "50"},
	{"SORTBY", "4", "@s", "ASC", "@g", "DESC", "MAX", "2000"},
	{"SORTBY", "2", "@su", "DESC", "LIMIT", "0", "30"},
	{"APPLY", "upper(@s)", "AS", "u", "FILTER", "@n > 3", "GROUPBY", "1", "@u", "REDUCE", "COUNT", "0", "AS", "c"},
	{"APPLY", "@n + @kn", "AS", "x", "SORTBY", "2", "@x", "ASC", "MAX", "2000"},
	{"LOAD", "1", "@g", "APPLY", "lower(@g)", "AS", "lg", "GROUPBY", "1", "@lg", "REDUCE", "COUNT", "0", "AS", "c"},
	{"GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c", "LIMIT", "1", "3"},
	{"GROUPBY", "1", "@g", "REDUCE", "SUM", "1", "@first", "AS", "sum"},
	{"GROUPBY", "1", "@g", "REDUCE", "SUM", "1", "@n", "AS", "sum", "SORTBY", "2", "@sum", "DESC", "LIMIT", "0", "4"},
	{"GROUPBY", "1", "@g"},
	{"GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c", "FILTER", "@c > 2", "APPLY", "@c * 2", "AS", "twice"},
	{"FILTER", "exists(@s) && exists(@n)", "APPLY", "upper(@s)", "AS", "u", "APPLY", "@n * 3", "AS", "x", "GROUPBY", "1", "@u", "REDUCE", "SUM", "1", "@x", "AS", "sum"},
	{"LOAD", "1", "@n", "FILTER", "exists(@n) && @n < 12", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"},
	{"LOAD", "1", "@g", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"},
	{"FILTER", "exists(@n) && exists(@kn) && @n > 3 && @kn < 100", "GROUPBY", "1", "@su", "REDUCE", "SUM", "1", "@n", "AS", "sum", "REDUCE", "TOLIST", "1", "@g", "AS", "l"},
	{"LOAD", "4", "@g", "AS", "alias", "@n", "FILTER", "exists(@alias)", "GROUPBY", "1", "@alias", "REDUCE", "MAX", "1", "@n", "AS", "m"},
	{"LOAD", "1", "@s", "FILTER", "exists(@s) && lower(@s) == 'fig'", "LOAD", "1", "@gu", "GROUPBY", "1", "@gu", "REDUCE", "COUNT", "0", "AS", "c", "REDUCE", "COUNT_DISTINCT", "1", "@s", "AS", "d"},
	{"FILTER", "exists(@g)", "LOAD", "1", "@g", "GROUPBY", "1", "@g", "REDUCE", "AVG", "1", "@n", "AS", "mean"},
	{"LOAD", "2", "@n", "@g", "FILTER", "@n < 12", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"},
	{"LOAD", "3", "@s", "AS", "g", "FILTER", "exists(@n)", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"},
	{"LOAD", "6", "@g", "AS", "x", "@s", "AS", "x", "GROUPBY", "1", "@x", "REDUCE", "COUNT", "0", "AS", "c"},
	{"FILTER", "@n < 12", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"},
	{"LOAD", "1", "@first", "FILTER", "exists(@first) && @first > 1", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"},
}

@(private = "file")
order_store_compare :: proc(t: ^testing.T, c: ^Conn, index: string, queries: []string, label: string) -> bool {
	for query in queries {
		for pipeline, which in ORDER_STORE_PIPELINES {
			args := make([dynamic]string, context.temp_allocator)
			append(&args, "FT.AGGREGATE", index, query)
			append(&args, ..pipeline)
			whole := order_call(c, cmd_ft_aggregate, args[:], true)
			part := order_call(c, cmd_ft_aggregate, args[:], false)
			if whole.reply != part.reply || len(part.reply) == 0 || (part.reply[0] == '-' && which != 14 && which != 15 && which != 16 && which != 29 && which != 32) {
				testing.expectf(t, false, "seed %d, %s: replies differ or fail for %v\nwhole: %q\npart:  %q", ORDER_TEST_SEED, label, args[:], whole.reply, part.reply)
				return false
			}
			if which % 4 == 0 {
				cursor := make([dynamic]string, context.temp_allocator)
				append(&cursor, ..args[:])
				append(&cursor, "WITHCURSOR", "COUNT", "7")
				if order_cursor_pages(c, cursor[:], true) != order_cursor_pages(c, cursor[:], false) {
					testing.expectf(t, false, "seed %d, %s: cursor pages differ for %v", ORDER_TEST_SEED, label, cursor[:])
					return false
				}
			}
		}
	}
	return true
}

@(test)
search_pipeline_values_come_from_the_store :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	c: Conn
	n := 700
	order_store_setup(t, &c, n)
	defer {
		set_test_call(&c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "st"})
		set_test_call(&c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "sf"})
		order_cleanup(&c)
		ft_direct_work = {}
	}
	queries := [?]string{"*", "@s:fig|@s:apple", "@g:{t3}", "@n:[5 20]", "-alpha"}
	if !order_store_compare(t, &c, "st", queries[:], "fresh") {
		return
	}
	testing.expect_value(t, set_test_call(&c, cmd_ft_create, []string{"FT.CREATE", "sf", "PREFIX", "1", "q:", "SCHEMA", "g", "TAG", "SORTABLE", "g", "AS", "gu", "TAG", "SORTABLE", "UNF", "s", "TEXT", "SORTABLE", "s", "AS", "su", "TEXT", "SORTABLE", "UNF",
		"n", "NUMERIC", "SORTABLE", "k", "AS", "kn", "NUMERIC", "SORTABLE", "NOINDEX", "t", "AS", "tn", "TEXT", "SORTABLE", "NOINDEX", "first", "NUMERIC"}), "+OK\r\n")
	full_groups := [?]string{"Red", "RED", "red", "blue", "Blue", "t3", "t2", "Straße", "ÉCOLE", "école"}
	full_words := [?]string{"pear", "Pear", "fig", "apple pie", "12345", "Fig"}
	full_numbers := [?]string{"0", "-0", "7", "3.50", "12", "19.25", "1e2", "40", "5", "11"}
	m := 400
	for i in 0 ..< m {
		set_test_call(&c, cmd_hset, []string{"HSET", fmt.tprintf("q:%d", i), "t", "alpha beta", "g", full_groups[(i * 7) % len(full_groups)], "s", full_words[(i * 5) % len(full_words)],
			"n", full_numbers[(i * 3) % len(full_numbers)], "k", fmt.tprintf("%d", i % 9), "first", fmt.tprintf("%d", i % 4)})
	}
	for i in 0 ..< m / 20 {
		set_test_call(&c, cmd_del, []string{"DEL", fmt.tprintf("q:%d", 3 + i * 17)})
		set_test_call(&c, cmd_hset, []string{"HSET", fmt.tprintf("q:%d", 4 + i * 17), "g", "Fresh", "n", fmt.tprintf("%d.5", i)})
	}
	if !order_store_compare(t, &c, "sf", queries[:], "every field present") {
		return
	}
	ft_direct_work = {}
	counted := order_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "sf", "*", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"}, false)
	log.infof("store-work * groupby g count | lookups %d fields %d | counted from references %d, slots read %d, hits read %d | allocations %d bytes %d",
		counted.work[.Documents], counted.work[.Fields], ft_direct_work[.Counted], ft_direct_work[.Slots], ft_direct_work[.Hits], counted.allocations, counted.bytes)
	testing.expect_value(t, counted.work[.Documents], 0)
	testing.expect_value(t, counted.work[.Fields], 0)
	testing.expect_value(t, counted.work[.Rows], 0)
	testing.expect_value(t, ft_direct_work[.Counted], 1)
	testing.expect_value(t, ft_direct_work[.Hits], 0)
	testing.expect(t, ft_direct_work[.Slots] > 0 && ft_direct_work[.Slots] <= 2 * m)
	ft_direct_work = {}
	summed := order_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "sf", "@n:[0 30]", "GROUPBY", "1", "@g", "REDUCE", "SUM", "1", "@n", "AS", "sum", "REDUCE", "COUNT", "0", "AS", "c"}, false)
	log.infof("store-work range groupby g sum n | lookups %d fields %d rows %d | grouped from hits %d, hits read %d | allocations %d bytes %d",
		summed.work[.Documents], summed.work[.Fields], summed.work[.Rows], ft_direct_work[.Grouped], ft_direct_work[.Hits], summed.allocations, summed.bytes)
	testing.expect_value(t, summed.work[.Documents], 0)
	testing.expect_value(t, summed.work[.Fields], 0)
	testing.expect_value(t, summed.work[.Rows], 0)
	testing.expect_value(t, ft_direct_work[.Grouped], 1)
	testing.expect(t, ft_direct_work[.Hits] > m / 4)
	ft_direct_work = {}
	loaded := order_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "sf", "*", "LOAD", "3", "@g", "@s", "@n", "FILTER", "exists(@n) && @n > 3", "GROUPBY", "1", "@su", "REDUCE", "COUNT", "0", "AS", "c"}, false)
	log.infof("store-work * load filter groupby su count | lookups %d fields %d rows %d | grouped from hits %d, hits read %d, passed the filter %d | allocations %d bytes %d",
		loaded.work[.Documents], loaded.work[.Fields], loaded.work[.Rows], ft_direct_work[.Grouped], ft_direct_work[.Hits], ft_direct_work[.Passed], loaded.allocations, loaded.bytes)
	testing.expect_value(t, loaded.work[.Documents], 0)
	testing.expect_value(t, loaded.work[.Fields], 0)
	testing.expect_value(t, loaded.work[.Rows], 0)
	testing.expect_value(t, ft_direct_work[.Grouped], 1)
	testing.expect(t, ft_direct_work[.Passed] > 0 && ft_direct_work[.Passed] < ft_direct_work[.Hits])
	ft_direct_work = {}
	for comparison in ([?]string{"@n < 12", "@n <= 12", "@n > 12", "@n >= 12", "@n == 12", "@n != 12", "12 > @n", "12 == @n", "@n < 0", "@n >= 0", "@n < 1e300", "@n == 100"}) {
		args := []string{"FT.AGGREGATE", "sf", "@n:[-inf inf]", "LOAD", "1", "@n", "FILTER", comparison, "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c", "REDUCE", "SUM", "1", "@n", "AS", "sum"}
		whole := order_call(&c, cmd_ft_aggregate, args, true)
		part := order_call(&c, cmd_ft_aggregate, args, false)
		testing.expectf(t, whole.reply == part.reply && len(part.reply) > 0 && part.reply[0] != '-', "seed %d: %s differs or fails\nwhole: %q\npart:  %q", ORDER_TEST_SEED, comparison, whole.reply, part.reply)
	}
	log.infof("store-work twelve comparisons over the number column | grouped from hits %d, hits read %d, compared without the evaluator %d, passed %d",
		ft_direct_work[.Grouped], ft_direct_work[.Hits], ft_direct_work[.Quick], ft_direct_work[.Passed])
	testing.expect_value(t, ft_direct_work[.Grouped], 12)
	testing.expect(t, ft_direct_work[.Quick] > 0)
	testing.expect_value(t, ft_direct_work[.Quick], ft_direct_work[.Hits])
	ft_direct_work = {}
	applied := order_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "sf", "*", "LOAD", "1", "@n", "APPLY", "@n * 2", "AS", "twice", "FILTER", "exists(@n)", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"}, false)
	testing.expect_value(t, applied.work[.Documents], 0)
	testing.expect_value(t, ft_direct_work[.Planned], 0)
	ft_direct_work = {}
	plain := order_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "sf", "*", "GROUPBY", "1", "@g", "REDUCE", "SUM", "1", "@first", "AS", "sum"}, false)
	testing.expect(t, plain.work[.Entries] > 0)
	testing.expect_value(t, ft_direct_work[.Planned], 0)
	ft_direct_work = {}
	sparse := order_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "st", "*", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"}, false)
	log.infof("store-work * groupby g count with documents that lack g | lookups %d fields %d | planned %d", sparse.work[.Documents], sparse.work[.Fields], ft_direct_work[.Planned])
	testing.expect_value(t, ft_direct_work[.Planned], 0)
	testing.expect(t, sparse.work[.Documents] > 0 && sparse.work[.Documents] < n / 4)
	testing.expect_value(t, sparse.work[.Fields], sparse.work[.Documents])
	long := strings.repeat("w", fi.SORTED_TEXT_MAX + 1, context.temp_allocator)
	set_test_call(&c, cmd_hset, []string{"HSET", "o:long", "g", long, "s", long, "n", "5"})
	set_test_call(&c, cmd_hset, []string{"HSET", "o:edge", "g", long[1:], "s", long[1:], "n", "6"})
	set_test_call(&c, cmd_hset, []string{"HSET", "q:long", "t", "alpha", "g", long, "s", "pear", "n", "5", "k", "1", "first", "1"})
	set_test_call(&c, cmd_hset, []string{"HSET", "q:edge", "t", "alpha", "g", long[1:], "s", "pear", "n", "6", "k", "1", "first", "1"})
	if !order_store_compare(t, &c, "st", queries[:2], "with a long value") || !order_store_compare(t, &c, "sf", queries[:2], "every field present, with a long value") {
		return
	}
	ft_direct_work = {}
	held := order_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "sf", "*", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"}, false)
	testing.expect_value(t, held.work[.Documents], 1)
	testing.expect_value(t, held.work[.Fields], 1)
	testing.expect_value(t, ft_direct_work[.Planned], 0)
	set_test_call(&c, cmd_del, []string{"DEL", "q:long"})
	ft_direct_work = {}
	order_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "sf", "*", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"}, false)
	testing.expect_value(t, ft_direct_work[.Counted], 1)
	set_test_call(&c, cmd_hdel, []string{"HDEL", "q:7", "g"})
	ft_direct_work = {}
	lacking := order_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "sf", "*", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"}, false)
	testing.expect_value(t, ft_direct_work[.Planned], 0)
	testing.expect_value(t, lacking.work[.Documents], 1)
	if !order_store_compare(t, &c, "sf", queries[:3], "every field present but one") {
		return
	}
	testing.expect_value(t, set_test_call(&c, cmd_ft_alter, []string{"FT.ALTER", "st", "SCHEMA", "ADD", "p", "AS", "extra", "TAG", "SORTABLE"}), "+OK\r\n")
	for i in 0 ..< 30 {
		set_test_call(&c, cmd_hset, []string{"HSET", fmt.tprintf("o:%d", 200 + i * 5), "p", fmt.tprintf("P%d", i % 4)})
	}
	extra := [?][]string {
		{"FT.AGGREGATE", "st", "*", "GROUPBY", "1", "@extra", "REDUCE", "COUNT", "0", "AS", "c", "SORTBY", "2", "@extra", "ASC", "MAX", "2000"},
		{"FT.AGGREGATE", "st", "*", "LOAD", "2", "@extra", "@g", "SORTBY", "4", "@extra", "ASC", "@n", "DESC", "MAX", "2000"},
		{"FT.AGGREGATE", "st", "alpha", "GROUPBY", "1", "@g", "REDUCE", "COUNT_DISTINCT", "1", "@extra", "AS", "d"},
	}
	for args in extra {
		whole := order_call(&c, cmd_ft_aggregate, args, true)
		part := order_call(&c, cmd_ft_aggregate, args, false)
		if whole.reply != part.reply || len(part.reply) == 0 || part.reply[0] == '-' {
			testing.expectf(t, false, "seed %d: after FT.ALTER replies differ or fail for %v\nwhole: %q\npart:  %q", ORDER_TEST_SEED, args, whole.reply, part.reply)
			return
		}
	}
	if !order_store_compare(t, &c, "st", queries[:3], "after FT.ALTER") {
		return
	}
	for i in 0 ..< 40 {
		set_test_call(&c, cmd_hpexpire, []string{"HPEXPIRE", fmt.tprintf("o:%d", i * 11), "100000000", "FIELDS", "3", "n", "g", "s"})
	}
	testing.expect_value(t, set_test_call(&c, cmd_pexpire, []string{"PEXPIRE", "o:6", "100000000"}), ":1\r\n")
	if !order_store_compare(t, &c, "st", queries[:3], "with deadlines set") {
		return
	}
	saved_now := srv.now_ms
	defer srv.now_ms = saved_now
	srv.now_ms = 5_000_000
	for i in 0 ..< 60 {
		set_test_call(&c, cmd_hpexpire, []string{"HPEXPIRE", fmt.tprintf("o:%d", 3 + i * 13), "1000", "FIELDS", "2", "n", "g"})
	}
	for i in 0 ..< 20 {
		set_test_call(&c, cmd_pexpire, []string{"PEXPIRE", fmt.tprintf("o:%d", 7 + i * 17), "1000"})
	}
	srv.now_ms = 5_500_000
	if !order_store_compare(t, &c, "st", queries[:3], "with deadlines passed") {
		return
	}
	testing.expect_value(t, ft_cursor_count, 0)
}

@(test)
search_pipeline_reads_a_field_that_came_back :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 20}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	saved_now := srv.now_ms
	defer {
		srv.now_ms = saved_now
		set_test_call(&c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "rv"})
		ft_cursor_shutdown()
		db_flush_all()
		stats_reset()
		runtime.heap_free(c.wbuf)
		search_work = {}
		search_work_whole = false
		ft_direct_work = {}
	}
	testing.expect_value(t, set_test_call(&c, cmd_ft_create, []string{"FT.CREATE", "rv", "PREFIX", "1", "r:", "SCHEMA", "f", "TAG", "SORTABLE", "n", "NUMERIC", "SORTABLE", "g", "TAG", "s", "TEXT", "SORTABLE"}), "+OK\r\n")
	srv.now_ms = 7_000_000
	set_test_call(&c, cmd_hset, []string{"HSET", "r:1", "f", "Xval", "n", "5", "g", "a", "s", "Hello"})
	set_test_call(&c, cmd_hset, []string{"HSET", "r:2", "f", "Yval", "n", "7", "g", "a", "s", "World"})
	for i in 3 ..< 9 {
		set_test_call(&c, cmd_hset, []string{"HSET", fmt.tprintf("r:%d", i), "f", fmt.tprintf("v%d", i % 3), "n", fmt.tprintf("%d", i), "g", "a", "s", "Other"})
	}
	shapes := [?][]string {
		{"FT.AGGREGATE", "rv", "*", "LOAD", "3", "@f", "@n", "@s"},
		{"FT.AGGREGATE", "rv", "*", "GROUPBY", "1", "@f", "REDUCE", "COUNT", "0", "AS", "c"},
		{"FT.AGGREGATE", "rv", "*", "SORTBY", "2", "@n", "DESC", "MAX", "20"},
		{"FT.AGGREGATE", "rv", "*", "GROUPBY", "1", "@s", "REDUCE", "SUM", "1", "@n", "AS", "sum"},
		{"FT.AGGREGATE", "rv", "*", "LOAD", "1", "@n", "FILTER", "exists(@n) && @n > 4", "GROUPBY", "1", "@f", "REDUCE", "COUNT", "0", "AS", "c"},
		{"FT.AGGREGATE", "rv", "*", "APPLY", "exists(@f)", "AS", "has", "GROUPBY", "1", "@has", "REDUCE", "COUNT", "0", "AS", "c"},
	}
	compare :: proc(t: ^testing.T, c: ^Conn, shapes: [][]string, label: string) -> (first, second: string) {
		for args, at in shapes {
			whole := order_call(c, cmd_ft_aggregate, args, true)
			part := order_call(c, cmd_ft_aggregate, args, false)
			testing.expectf(t, whole.reply == part.reply && len(part.reply) > 0 && part.reply[0] != '-', "%s: replies differ or fail for %v\nwhole: %q\npart:  %q", label, args, whole.reply, part.reply)
			if at == 0 {
				first = part.reply
			}
			if at == 1 {
				second = part.reply
			}
		}
		return
	}
	ft_direct_work = {}
	compare(t, &c, shapes[:], "every field live")
	testing.expect(t, ft_direct_work[.Planned] > 0)
	testing.expect_value(t, set_test_call(&c, cmd_hpexpire, []string{"HPEXPIRE", "r:1", "100", "FIELDS", "3", "f", "n", "s"}), "*3\r\n:1\r\n:1\r\n:1\r\n")
	srv.now_ms = 7_000_400
	compare(t, &c, shapes[:], "three fields past their deadline")
	set_test_call(&c, cmd_hset, []string{"HSET", "r:1", "g", "b"})
	gone, _ := compare(t, &c, shapes[:], "indexed again while the fields are past their deadline")
	testing.expect(t, !strings.contains(gone, "Xval"))
	testing.expect_value(t, set_test_call(&c, cmd_hpexpire, []string{"HPEXPIRE", "r:1", "1000000", "FIELDS", "3", "f", "n", "s"}), "*3\r\n:1\r\n:1\r\n:1\r\n")
	ft_direct_work = {}
	back, grouped := compare(t, &c, shapes[:], "the three fields given a new deadline")
	testing.expect(t, strings.contains(back, "Xval") && strings.contains(back, "Hello"))
	testing.expect(t, strings.contains(grouped, "xval"))
	testing.expect_value(t, ft_direct_work[.Planned], 0)
	srv.now_ms = 8_000_000
	testing.expect_value(t, set_test_call(&c, cmd_hpexpire, []string{"HPEXPIRE", "r:2", "100", "FIELDS", "2", "f", "n"}), "*2\r\n:1\r\n:1\r\n")
	srv.now_ms = 8_000_400
	set_test_call(&c, cmd_hset, []string{"HSET", "r:2", "g", "c"})
	lapsed, _ := compare(t, &c, shapes[:], "a second document indexed again past its deadline")
	testing.expect(t, !strings.contains(lapsed, "Yval"))
	srv.now_ms = 8_000_050
	early, counted := compare(t, &c, shapes[:], "the clock moved back before the deadline")
	testing.expect(t, strings.contains(early, "Yval"))
	testing.expect(t, strings.contains(counted, "yval"))
	testing.expect_value(t, ft_cursor_count, 0)
}
