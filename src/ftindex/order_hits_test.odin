package ftindex

import "core:fmt"
import "core:math"
import "core:slice"
import "core:testing"
import "../doctable"
import ftq "../ftquery"
import "../numindex"

ORDER_HITS_SEED :: 20261222

@(private = "file")
Order_Row :: struct {
	id:      u32,
	value:   f64,
	present: bool,
}

@(private = "file")
Order_Test :: struct {
	ix:      Index,
	rows:    [dynamic]Order_Row,
	refused: []bool,
	late:    bool,
}

@(private = "file")
order_open :: proc(t: ^testing.T, s: ^Order_Test) {
	fields := [?]Field{field_default("t", .Text), field_default("g", .Tag), field_default("n", .Numeric)}
	testing.expect_value(t, init(&s.ix, definition_default(fields[:]), scoped = true), Error.None)
	s.rows = make([dynamic]Order_Row, 1, context.temp_allocator)
}

@(private = "file")
order_add :: proc(t: ^testing.T, s: ^Order_Test, at: int, number: string) {
	values := [3]Value{{"t", "alpha" if at % 2 == 0 else "beta"}, {"g", fmt.tprintf("t%d", at % 3)}, {"n", number}}
	count := 3 if number != "" else 2
	added, problem := add(&s.ix, fmt.tprintf("d%d", at), values[:count])
	testing.expect_value(t, problem, Error.None)
	if int(added.id) >= len(s.rows) {
		resize(&s.rows, int(added.id) + 1)
	}
	value, present := number_parse(number)
	s.rows[added.id] = {added.id, numindex.canonical(value), present}
}

@(private = "file")
order_accept :: proc(ctx: rawptr, ix: ^Index, id: u32, key: string) -> bool {
	s := (^Order_Test)(ctx)
	return int(id) >= len(s.refused) || !s.refused[id]
}

@(private = "file")
order_late :: proc(ctx: rawptr) -> bool {
	return (^Order_Test)(ctx).late
}

@(private = "file")
order_run :: proc(t: ^testing.T, s: ^Order_Test, query: string, view: ^Execution_View, options: Execute_Options) -> (result: Result, work: [Execute_Work]int) {
	opts := options
	opts.view, opts.unscored = view, true
	execute_work = {}
	problem: Error
	result, problem = view_test_run(t, &s.ix, query, nil, opts)
	work = execute_work
	testing.expectf(t, problem == .None, "%s: %v", query, problem)
	return
}

@(private = "file")
order_same :: proc(a, b: []Hit) -> bool {
	if len(a) != len(b) {
		return false
	}
	for hit, at in a {
		if hit.doc != b[at].doc || hit.score != b[at].score || !math.is_nan(hit.distance) || !math.is_nan(b[at].distance) {
			return false
		}
	}
	return true
}

@(private = "file")
order_check :: proc(t: ^testing.T, s: ^Order_Test, query: string, options: Execute_Options, loc := #caller_location) -> bool {
	view := Execution_View{ctx = s, accept = order_accept, timed_out = order_late, screened = true}
	plain, _ := order_run(t, s, query, &view, {})
	defer result_destroy(&plain)
	found, work := order_run(t, s, query, &view, options)
	defer result_destroy(&found)
	rows := make([dynamic]Order_Row, context.temp_allocator)
	for hit in plain.hits {
		if row := s.rows[hit.doc]; row.present {
			append(&rows, row)
		}
	}
	slice.sort_by(rows[:], proc(a, b: Order_Row) -> bool {
		return a.value < b.value || (a.value == b.value && a.id < b.id)
	})
	if options.order_desc {
		slice.reverse(rows[:])
	}
	limit, total := options.limit.? or_else 0, len(plain.hits)
	want := min(limit, total)
	size := min(want, len(rows))
	for size > 0 && size < len(rows) && rows[size].value == rows[size - 1].value {
		size += 1
	}
	budget := ORDER_WALK_SLACK + ORDER_WALK_SHARE * total
	answers := want > 0 && len(rows) >= want && total * ORDER_MARK_SHARE >= int(doctable.max_id(&s.ix.docs))
	name := fmt.tprintf("seed %d: %s, limit %d, descending %v, %d of %d candidates with a value", ORDER_HITS_SEED, query, limit, options.order_desc, len(rows), total)
	testing.expectf(t, plain.total == total && found.total == total && !plain.ordered, "%s: counted %d and %d", name, plain.total, found.total, loc = loc)
	testing.expectf(t, work[.Walked] < budget + numindex.LEAF_MAX, "%s: %d entries were walked", name, work[.Walked], loc = loc)
	testing.expectf(t, answers || !found.ordered, "%s: the walk answered", name, loc = loc)
	testing.expectf(t, found.ordered || !answers || numindex.count(s.ix.slots[2].numbers) >= budget, "%s: the walk did not answer", name, loc = loc)
	if !found.ordered {
		testing.expectf(t, order_same(found.hits[:], plain.hits[:]), "%s: the candidates changed", name, loc = loc)
	} else if testing.expectf(t, len(found.hits) == size, "%s: %d hits instead of %d", name, len(found.hits), size, loc = loc) {
		for hit, at in found.hits {
			testing.expectf(t, hit.doc == rows[at].id && hit.score == rows[at].value && math.is_nan(hit.distance), "%s: place %d holds %v instead of %v", name, at, hit, rows[at], loc = loc)
		}
	}
	parsed, refused := parse(&s.ix, query, Query_Options{dialect = 2, verbatim = true})
	defer ftq.parsed_destroy(parsed)
	testing.expectf(t, refused.code == .None, "%s: %v", name, refused, loc = loc)
	opts := options
	opts.view, opts.unscored = &view, true
	problem := order_hits(&s.ix, parsed, &opts, &plain, context.temp_allocator)
	testing.expectf(t, problem == .None && plain.ordered == found.ordered && order_same(plain.hits[:], found.hits[:]), "%s: a recorded list was ordered differently", name, loc = loc)
	return found.ordered
}

@(test)
order_hits_answer_as_a_sort_of_every_entry :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r := Rng{ORDER_HITS_SEED}
	queries := [?]string{"*", "alpha", "@g:{t1}", "@n:[3 9]", "@n:[(3 +inf]", "alpha @n:[-inf 5]", "@n:[2 4] @g:{t2}", "-beta", "@n:[5 5]", "nothing"}
	answered, left := 0, 0
	for n in ([]int{1, 30, 700, 2400}) {
		s: Order_Test
		order_open(t, &s)
		for at in 0 ..< n + n / 8 {
			key := at if at < n else rng_below(&r, n)
			number := ""
			switch rng_below(&r, 10) {
			case 0:
			case 1:
				number = "-0"
			case 2, 3, 4, 5:
				number = "5"
			case:
				number = fmt.tprintf("%d", rng_below(&r, 12) - 2)
			}
			order_add(t, &s, key, number)
			if at >= n && rng_below(&r, 2) == 0 {
				_, removed := remove(&s.ix, fmt.tprintf("d%d", key))
				testing.expect(t, removed)
			}
		}
		wants := [?]int{1, 2, 10, max(n / 2, 1), n, n + 5}
		for round in 0 ..< 160 {
			if round % 16 == 0 {
				share := 1 + rng_below(&r, 6)
				s.refused = make([]bool, len(s.rows), context.temp_allocator)
				for &refused in s.refused {
					refused = rng_below(&r, share) != 0
				}
			}
			options := Execute_Options{ordered = true, order_field = 2, order_ties = true, order_desc = rng_below(&r, 2) == 0}
			options.limit = wants[rng_below(&r, len(wants))]
			if order_check(t, &s, queries[rng_below(&r, len(queries))], options) {
				answered += 1
			} else {
				left += 1
			}
		}
		destroy(&s.ix)
	}
	testing.expectf(t, answered > 200 && left > 50, "%d lists were ordered and %d were left alone", answered, left)
}

@(test)
order_hits_are_left_alone_when_the_budget_ends_inside_a_run_of_ties :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Order_Test
	order_open(t, &s)
	defer destroy(&s.ix)
	for at in 0 ..< 4000 {
		order_add(t, &s, at, "5")
	}
	order_add(t, &s, 4000, "9")
	view := Execution_View{ctx = &s, accept = order_accept, timed_out = order_late, screened = true}
	cases := []struct {
		shown:   [5]u32,
		limit:   int,
		desc:    bool,
		ties:    bool,
		ordered: bool,
		hits:    int,
	}{
		{{1, 2, 3, 4000, 4001}, 2, false, true, false, 5},
		{{1, 2, 3, 4000, 4001}, 2, false, false, true, 2},
		{{1, 2, 3, 900, 1000}, 2, false, true, true, 5},
		{{1, 2, 3, 4000, 4001}, 1, true, true, true, 1},
		{{1, 2, 3, 4000, 4001}, 2, true, true, false, 5},
	}
	for example in cases {
		s.refused = make([]bool, len(s.rows), context.temp_allocator)
		for &refused in s.refused {
			refused = true
		}
		for id in example.shown {
			s.refused[id] = false
		}
		options := Execute_Options{ordered = true, order_field = 2, order_ties = example.ties, order_desc = example.desc, limit = example.limit}
		found, work := order_run(t, &s, "*", &view, options)
		budget := ORDER_WALK_SLACK + ORDER_WALK_SHARE * len(example.shown)
		testing.expectf(t, found.total == 5 && found.ordered == example.ordered && len(found.hits) == example.hits, "%v: ordered %v, %d hits of %d", example, found.ordered, len(found.hits), found.total)
		testing.expectf(t, work[.Marked] == 5 && work[.Ordered] == int(example.ordered) && work[.Unordered] == int(!example.ordered), "%v: %v", example, work)
		testing.expectf(t, (work[.Walked] < budget) == example.ordered, "%v: %d entries were walked with a budget of %d", example, work[.Walked], budget)
		result_destroy(&found)
	}
	s.refused = nil
	plain, _ := order_run(t, &s, "*", &view, {})
	defer result_destroy(&plain)
	parsed, refused := parse(&s.ix, "*", Query_Options{dialect = 2, verbatim = true})
	defer ftq.parsed_destroy(parsed)
	testing.expect(t, refused.code == .None)
	options := Execute_Options{unscored = true, ordered = true, order_field = 2, order_ties = true, limit = 10, view = &view}
	s.late = true
	testing.expect_value(t, order_hits(&s.ix, parsed, &options, &plain, context.temp_allocator), Error.Timeout)
	testing.expect(t, len(plain.hits) == 4001 && !plain.ordered, "a walk that ran out of time changed the candidates")
}

@(private = "file")
order_unscreened :: proc(t: ^testing.T, s: ^Order_Test, query: string, options: Execute_Options, total, hits: int, first, last: u32, want: [Execute_Work]int, loc := #caller_location) {
	found, work := order_run(t, s, query, nil, options)
	defer result_destroy(&found)
	testing.expectf(t, found.ordered == (want[.Ordered] == 1) && found.total == total, "%s: ordered %v, counted %d", query, found.ordered, found.total, loc = loc)
	if testing.expectf(t, len(found.hits) == hits, "%s: %d hits instead of %d", query, len(found.hits), hits, loc = loc) {
		testing.expectf(t, found.hits[0].doc == first && found.hits[hits - 1].doc == last, "%s: from %v to %v", query, found.hits[0], found.hits[hits - 1], loc = loc)
	}
	testing.expectf(t, work == want, "%s: %v instead of %v", query, work, want, loc = loc)
}

@(test)
an_unscreened_order_walk_keeps_its_results_and_its_work :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	apart, some, level: Order_Test
	for s in ([]^Order_Test{&apart, &some, &level}) {
		order_open(t, s)
	}
	defer for s in ([]^Order_Test{&apart, &some, &level}) {
		destroy(&s.ix)
	}
	for at in 0 ..< 1000 {
		order_add(t, &apart, at, fmt.tprintf("%d", at))
	}
	for at in 0 ..< 200 {
		order_add(t, &some, at, fmt.tprintf("%d", at) if at < 100 else "")
	}
	for at in 0 ..< 300 {
		order_add(t, &level, at, "7")
	}
	numbers := apart.ix.slots[2].numbers
	low, high := len(numbers.leaves[0].entries), len(numbers.leaves[len(numbers.leaves) - 1].entries)
	span := range_span(numbers, numindex.inclusive(100), numindex.inclusive(299))
	testing.expect(t, low >= 20 && high >= 10 && span < 1000)
	ascending := Execute_Options{ordered = true, order_field = 2, limit = 10}
	order_unscreened(t, &apart, "*", ascending, 1000, 10, 1, 10, #partial [Execute_Work]int{.Counted = 1000, .Walked = low, .Ordered = 1})
	order_unscreened(t, &apart, "alpha", ascending, 500, 10, 1, 19, #partial [Execute_Work]int{.Marked = 500, .Walked = low, .Ordered = 1})
	order_unscreened(t, &apart, "@n:[100 299]", ascending, 200, 10, 101, 110, #partial [Execute_Work]int{.Counted = 1000, .Walked = span, .Ordered = 1, .Ranged = 1})
	descending := ascending
	descending.order_desc, descending.order_skip = true, 5
	order_unscreened(t, &apart, "*", descending, 1000, 5, 995, 991, #partial [Execute_Work]int{.Counted = 1000, .Walked = high, .Ordered = 1})
	many := ascending
	many.limit = 150
	order_unscreened(t, &some, "*", many, 200, 200, 1, 200, #partial [Execute_Work]int{.Counted = 200, .Walked = 100, .Unordered = 1})
	order_unscreened(t, &level, "*", ascending, 300, 10, 1, 10, #partial [Execute_Work]int{.Counted = 300, .Walked = len(level.ix.slots[2].numbers.leaves[0].entries), .Ordered = 1})
}
