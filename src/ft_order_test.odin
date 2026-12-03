package main

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import fi "ftindex"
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
order_setup :: proc(t: ^testing.T, c: ^Conn, n: int) {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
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
