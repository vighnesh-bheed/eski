package ftindex

import "core:fmt"
import "core:log"
import "core:testing"
import "../flatindex"
import ftq "../ftquery"

WORK_DOCS :: 3000

work_index :: proc(t: ^testing.T, ix: ^Index, multi: bool) {
	fields := [?]Field {
		{name = "f", source = "f", kind = .Vector, weight = 1, separator = ',', vector = {method = .Flat, elem = .F32, metric = .L2, dim = 8}},
		{name = "g", source = "g", kind = .Tag, weight = 1, separator = ','},
	}
	factory: Vector_Factory = multi_vector_factory if multi else test_factory
	testing.expect_value(t, init(ix, definition_default(fields[:]), factory), Error.None)
	r := Rng{0x51_0A7}
	for i in 0 ..< WORK_DOCS {
		vec: [8]f32
		for &x in vec {
			x = f32(rng_below(&r, 2001) - 1000) / 1000
		}
		blob := string(([^]u8)(&vec)[:32])
		group := "rare" if i % 50 == 7 else ("even" if i % 2 == 0 else "odd")
		add(ix, fmt.tprintf("v%d", i), []Value{{"f", blob}, {"g", group}})
	}
}

@(test)
flat_queries_measure_the_filter_set_and_accept_what_can_enter :: proc(t: ^testing.T) {
	plain: Index
	multi: Index
	work_index(t, &plain, false)
	work_index(t, &multi, true)
	defer destroy(&plain)
	defer destroy(&multi)
	rare := WORK_DOCS / 50
	even := WORK_DOCS / 2
	r := Rng{0x77_19}
	Form :: struct {
		query:    string,
		plain:    int,
		multi:    int,
		all_pass: bool,
	}
	forms := [?]Form {
		{"*=>[KNN 10 @f $q AS d]", WORK_DOCS, WORK_DOCS, false},
		{"(@g:{rare})=>[KNN 10 @f $q AS d]", rare, rare, false},
		{"(@g:{even})=>[KNN 10 @f $q AS d]", even, WORK_DOCS, false},
		{"(@g:{rare | even})=>[KNN 300 @f $q AS d]", rare + even, WORK_DOCS, false},
		{"@f:[VECTOR_RANGE 0.5 $q]=>{$YIELD_DISTANCE_AS: d}", WORK_DOCS, WORK_DOCS, true},
		{"@g:{rare} @f:[VECTOR_RANGE 2 $q]=>{$YIELD_DISTANCE_AS: d}", WORK_DOCS, WORK_DOCS, true},
	}
	for round in 0 ..< 8 {
		qv: [8]f32
		for &x in qv {
			x = f32(rng_below(&r, 2001) - 1000) / 1000
		}
		params := []ftq.Param{{name = "q", value = string(([^]u8)(&qv)[:32])}}
		for form in forms {
			pp, _ := parse(&plain, form.query, Query_Options{dialect = 2, params = params})
			pm, _ := parse(&multi, form.query, Query_Options{dialect = 2, params = params})
			flatindex.work = {}
			a, ae, _ := execute(&plain, pp, {})
			wa := flatindex.work
			flatindex.work = {}
			b, be, _ := execute(&multi, pm, {})
			wb := flatindex.work
			testing.expect(t, ae == .None && be == .None)
			testing.expectf(t, wa[.Distances] == form.plain, "%s: %d distances on one vector per document, %d expected", form.query, wa[.Distances], form.plain)
			testing.expectf(t, wb[.Distances] == form.multi, "%s: %d distances behind the document map, %d expected", form.query, wb[.Distances], form.multi)
			testing.expectf(t, wa[.Accepts] <= wa[.Distances] && wb[.Accepts] <= wb[.Distances], "%s: more accepts than distances", form.query)
			if form.all_pass {
				testing.expectf(t, wa[.Accepts] == wa[.Entered] && wb[.Accepts] == wb[.Entered], "%s: %d and %d accepts for %d and %d rows inside", form.query, wa[.Accepts], wb[.Accepts], wa[.Entered], wb[.Entered])
			} else if form.plain == WORK_DOCS {
				testing.expectf(t, wa[.Accepts] == wa[.Entered] && wa[.Accepts] < WORK_DOCS / 4, "%s: %d accepts, %d entered", form.query, wa[.Accepts], wa[.Entered])
				testing.expectf(t, wb[.Accepts] == wb[.Entered] && wb[.Accepts] < WORK_DOCS / 4, "%s: %d accepts behind the document map, %d entered", form.query, wb[.Accepts], wb[.Entered])
			}
			testing.expectf(t, a.total == b.total && len(a.hits) == len(b.hits), "%s: %d and %d rows", form.query, a.total, b.total)
			for h, i in a.hits {
				if i >= len(b.hits) {
					break
				}
				da, _ := hit_distance(&plain, &a, "d", h.doc)
				db, _ := hit_distance(&multi, &b, "d", b.hits[i].doc)
				testing.expectf(t, h.doc == b.hits[i].doc && da == db, "%s row %d: %d %v and %d %v", form.query, i, h.doc, da, b.hits[i].doc, db)
			}
			if round == 0 {
				log.infof("%s: one vector per document: %d distances, %d accepts, %d entered; behind the document map: %d distances, %d accepts, %d entered; %d rows", form.query, wa[.Distances], wa[.Accepts], wa[.Entered], wb[.Distances], wb[.Accepts], wb[.Entered], a.total)
			}
			result_destroy(&a)
			result_destroy(&b)
			ftq.parsed_destroy(pp)
			ftq.parsed_destroy(pm)
		}
		free_all(context.temp_allocator)
	}
}

Work_Deadline :: struct {
	calls: int,
	after: int,
}

work_deadline :: proc(ctx: rawptr) -> bool {
	state := (^Work_Deadline)(ctx)
	state.calls += 1
	return state.calls > state.after
}

@(test)
a_flat_scan_stops_between_chunks_once_the_deadline_has_passed :: proc(t: ^testing.T) {
	for multi in ([]bool{false, true}) {
		ix: Index
		work_index(t, &ix, multi)
		qv := [8]f32{0.25, -0.5, 0.125, 0.75, -0.25, 0.5, -0.75, 0}
		params := []ftq.Param{{name = "q", value = string(([^]u8)(&qv)[:32])}}
		for query in ([]string{"*=>[KNN 10 @f $q AS d]", "@f:[VECTOR_RANGE 0.5 $q]=>{$YIELD_DISTANCE_AS: d}", "(@g:{even})=>[KNN 10 @f $q AS d]"}) {
			parsed, _ := parse(&ix, query, Query_Options{dialect = 2, params = params})
			never := Work_Deadline{after = max(int)}
			view := Execution_View{ctx = &never, timed_out = work_deadline}
			flatindex.work = {}
			done, done_error, _ := execute(&ix, parsed, Execute_Options{view = &view})
			testing.expect_value(t, done_error, Error.None)
			whole := flatindex.work[.Distances]
			testing.expectf(t, flatindex.work[.Stop_Checks] >= whole / flatindex.CHUNK && whole > 0, "%s: %d stop checks for %d distances", query, flatindex.work[.Stop_Checks], whole)
			result_destroy(&done)
			cut_short, refused := 0, 0
			step := max(1, never.calls / 160)
			for after := 0; after < never.calls; after += step {
				late := Work_Deadline{after = after}
				view.ctx = &late
				flatindex.work = {}
				part, part_error, _ := execute(&ix, parsed, Execute_Options{view = &view})
				testing.expectf(t, part_error == .Timeout, "%s: deadline after %d checks gave %v", query, after, part_error)
				testing.expect(t, flatindex.work[.Distances] <= whole)
				if part_error == .Timeout {
					refused += 1
				}
				if flatindex.work[.Distances] > 0 && flatindex.work[.Distances] < whole {
					cut_short += 1
				}
				result_destroy(&part)
			}
			testing.expectf(t, cut_short > 0, "%s (%v): no scan was cut short in %d refused runs", query, multi, refused)
			ftq.parsed_destroy(parsed)
			free_all(context.temp_allocator)
		}
		destroy(&ix)
	}
}

Work_Clock :: struct {
	sampled: int,
	now:     int,
}

work_clock_sampled :: proc(ctx: rawptr) -> bool {
	(^Work_Clock)(ctx).sampled += 1
	return false
}

work_clock_now :: proc(ctx: rawptr) -> bool {
	(^Work_Clock)(ctx).now += 1
	return false
}

@(test)
the_stop_of_a_flat_scan_asks_the_unsampled_deadline_once_per_chunk :: proc(t: ^testing.T) {
	for multi in ([]bool{false, true}) {
		ix: Index
		work_index(t, &ix, multi)
		qv := [8]f32{0.25, -0.5, 0.125, 0.75, -0.25, 0.5, -0.75, 0}
		params := []ftq.Param{{name = "q", value = string(([^]u8)(&qv)[:32])}}
		for query in ([]string{"*=>[KNN 10 @f $q AS d]", "@f:[VECTOR_RANGE 0.5 $q]=>{$YIELD_DISTANCE_AS: d}"}) {
			parsed, _ := parse(&ix, query, Query_Options{dialect = 2, params = params})
			clock: Work_Clock
			view := Execution_View{ctx = &clock, timed_out = work_clock_sampled, timed_out_now = work_clock_now}
			flatindex.work = {}
			res, err, _ := execute(&ix, parsed, Execute_Options{view = &view})
			testing.expect_value(t, err, Error.None)
			chunks := flatindex.work[.Stop_Checks]
			testing.expectf(t, chunks >= WORK_DOCS / flatindex.CHUNK, "%s: %d stop checks", query, chunks)
			testing.expectf(t, clock.now == chunks, "%s: %d unsampled checks for %d chunks", query, clock.now, chunks)
			result_destroy(&res)
			only := Work_Clock{}
			view = Execution_View{ctx = &only, timed_out = work_clock_sampled}
			flatindex.work = {}
			res, err, _ = execute(&ix, parsed, Execute_Options{view = &view})
			testing.expect_value(t, err, Error.None)
			testing.expectf(t, only.now == 0 && only.sampled >= flatindex.work[.Stop_Checks], "%s: without the unsampled check %d sampled checks for %d chunks", query, only.sampled, flatindex.work[.Stop_Checks])
			result_destroy(&res)
			ftq.parsed_destroy(parsed)
			free_all(context.temp_allocator)
		}
		destroy(&ix)
	}
}

@(test)
a_screened_range_scan_accepts_every_live_vector_before_it_is_measured :: proc(t: ^testing.T) {
	l: Labelled_Index
	labelled_setup(&l)
	defer labelled_teardown(&l)
	for multi in ([]bool{false, true}) {
		fields := [?]Field {
			{name = "f", source = "f", kind = .Vector, weight = 1, separator = ',', vector = {method = .Flat, elem = .F32, metric = .L2, dim = 8}},
			{name = "g", source = "g", kind = .Tag, weight = 1, separator = ','},
		}
		factory: Vector_Factory = multi_vector_factory if multi else test_factory
		ix: Index
		testing.expect_value(t, init(&ix, definition_default(fields[:]), factory), Error.None)
		r := Rng{0x5C_EE4}
		docs, seen := 1500, 0
		for i in 0 ..< docs {
			vec: [8]f32
			for &x in vec {
				x = f32(rng_below(&r, 2001) - 1000) / 1000
			}
			hidden := i % 3 == 1
			if !hidden {
				seen += 1
			}
			add(&ix, fmt.tprintf("v%d", i), []Value{{"f", string(([^]u8)(&vec)[:32])}, {"g", "x"}}, l.secret if hidden else l.open)
		}
		qv := [8]f32{0.1, -0.2, 0.3, -0.4, 0.5, -0.6, 0.7, -0.8}
		params := []ftq.Param{{name = "q", value = string(([^]u8)(&qv)[:32])}}
		parsed, _ := parse(&ix, "@f:[VECTOR_RANGE 1.2 $q]=>{$YIELD_DISTANCE_AS: d}", Query_Options{dialect = 2, params = params})
		flatindex.work = {}
		open, open_error, _ := execute(&ix, parsed, {})
		testing.expect_value(t, open_error, Error.None)
		testing.expectf(t, flatindex.work[.Distances] == docs && flatindex.work[.Accepts] == open.total && open.total < docs / 2, "unscreened (%v): %d distances, %d accepts, %d rows", multi, flatindex.work[.Distances], flatindex.work[.Accepts], open.total)
		flatindex.work = {}
		labelled, labelled_error, _ := execute(&ix, parsed, Execute_Options{visibility = &l.reader})
		testing.expect_value(t, labelled_error, Error.None)
		testing.expectf(t, flatindex.work[.Accepts] == docs, "label visibility (%v): %d accepts for %d live vectors", multi, flatindex.work[.Accepts], docs)
		testing.expectf(t, flatindex.work[.Distances] == seen, "label visibility (%v): %d distances for %d visible vectors", multi, flatindex.work[.Distances], seen)
		testing.expect(t, labelled.total > 0 && labelled.total < open.total)
		for h in labelled.hits {
			testing.expectf(t, visible_doc(&ix, &l.reader, h.doc), "hidden %s returned", doc_key(&ix, h.doc))
		}
		view := Execution_View{screened = true}
		flatindex.work = {}
		screened, screened_error, _ := execute(&ix, parsed, Execute_Options{view = &view})
		testing.expect_value(t, screened_error, Error.None)
		testing.expectf(t, flatindex.work[.Accepts] == docs && flatindex.work[.Distances] == docs, "screened view (%v): %d accepts, %d distances", multi, flatindex.work[.Accepts], flatindex.work[.Distances])
		testing.expect_value(t, screened.total, open.total)
		result_destroy(&open)
		result_destroy(&labelled)
		result_destroy(&screened)
		ftq.parsed_destroy(parsed)
		destroy(&ix)
		free_all(context.temp_allocator)
	}
}
