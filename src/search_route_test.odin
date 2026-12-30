package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import fi "ftindex"
import fq "ftquery"
import ow "owner"

@(private = "file")
Route_Test :: struct {
	c:       Conn,
	now:     i64,
	threads: i64,
}

@(private = "file")
route_words := [?]string{"alpha", "alpha beta", "beta gamma", "gamma alpha delta"}

@(private = "file")
route_run :: proc(c: ^Conn, args: []string) -> string {
	cmd := lookup_command(transmute([]u8)args[0])
	if cmd == nil {
		return "-no such command\r\n"
	}
	db_cur = c.db
	reply := strings.clone(set_test_call(c, cmd.handler, args), context.temp_allocator)
	if c.compute == nil {
		return reply
	}
	return search_test_publish(c) if len(reply) == 0 else "-a job was answered at admission\r\n"
}

@(private = "file")
route_vector :: proc(i: int) -> string {
	v := [4]f32{f32(i % 7) / 7, f32(i % 5) / 5, f32(i % 3) / 3, f32(i % 11) / 11}
	return strings.clone(string(([^]u8)(&v)[:16]), context.temp_allocator)
}

@(private = "file")
route_add :: proc(c: ^Conn, i: int) {
	blob := route_vector(i)
	route_run(c, []string{"HSET", fmt.tprintf("rt:%d", i), "t", route_words[i % len(route_words)], "g", fmt.tprintf("t%d", i % 4), "n", fmt.tprintf("%d", i % 50), "flat", blob, "graph", blob})
}

@(private = "file")
route_notes :: proc() -> int {
	total := 0
	for n in search_route_work {
		total += n
	}
	return total
}

@(private = "file")
route_open :: proc(t: ^testing.T, r: ^Route_Test, documents: int) {
	if len(dbs) == 0 {
		db_init()
	}
	r.now = srv.now_ms
	r.threads = compute_threads
	srv.now_ms = 1_800_000_000_000
	db_cur = &dbs[0]
	db_flush_all()
	r.c = Conn{fd = 7, id = 9420, db = db_cur, resp = 2, wcap = 1 << 22}
	r.c.wbuf = cast([^]u8)runtime.heap_alloc(r.c.wcap)
	schema := []string{"FT.CREATE", "rt", "PREFIX", "1", "rt:", "SCHEMA", "t", "TEXT", "g", "TAG", "n", "NUMERIC", "SORTABLE", "flat", "VECTOR", "FLAT", "6", "TYPE", "FLOAT32", "DIM", "4", "DISTANCE_METRIC", "L2", "graph", "VECTOR", "HNSW", "6", "TYPE", "FLOAT32", "DIM", "4", "DISTANCE_METRIC", "L2"}
	testing.expect_value(t, route_run(&r.c, schema), "+OK\r\n")
	for i in 0 ..< documents {
		route_add(&r.c, i)
	}
	compute_threads = 2
	search_route_work = {}
}

@(private = "file")
route_close :: proc(r: ^Route_Test) {
	r.c.fd = 7
	r.c.db = &dbs[0]
	route_run(&r.c, []string{"FT.DROPINDEX", "rt"})
	ft_cursor_shutdown()
	db_flush_all()
	stats_reset()
	runtime.heap_free(r.c.wbuf)
	srv.now_ms = r.now
	compute_threads = r.threads
	search_route_work = {}
	search_route_last = .Eligible
}

@(test)
search_route_sends_every_search_command_to_a_job :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	r: Route_Test
	route_open(t, &r, SEARCH_THREAD_MIN_DOCUMENTS + 36)
	defer route_close(&r)
	blob := route_vector(3)
	forms := [][]string{
		{"FT.SEARCH", "rt", "alpha"},
		{"FT.SEARCH", "rt", "@g:{t1}", "SORTBY", "n", "DESC", "LIMIT", "0", "5"},
		{"FT.SEARCH", "rt", "*", "LIMIT", "0", "0"},
		{"FT.SEARCH", "rt", "alpha", "WITHSCORES", "EXPLAINSCORE", "LIMIT", "0", "2"},
		{"FT.SEARCH", "rt", "beta", "INKEYS", "2", "rt:1", "rt:2"},
		{"FT.SEARCH", "rt", "gamma", "HIGHLIGHT", "FIELDS", "1", "t", "DIALECT", "4", "LIMIT", "0", "3"},
		{"FT.SEARCH", "rt", "*=>[KNN 3 @flat $q AS d]", "PARAMS", "2", "q", blob, "SORTBY", "d", "DIALECT", "2"},
		{"FT.SEARCH", "rt", "*=>[KNN 3 @graph $q AS d]", "PARAMS", "2", "q", blob, "SORTBY", "d", "DIALECT", "2"},
		{"FT.SEARCH", "rt", "@flat:[VECTOR_RANGE 0.5 $q]", "PARAMS", "2", "q", blob, "NOCONTENT", "DIALECT", "2"},
		{"FT.AGGREGATE", "rt", "*", "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"},
		{"FT.AGGREGATE", "rt", "alpha", "LOAD", "1", "@n", "SORTBY", "2", "@n", "ASC", "WITHCURSOR", "COUNT", "4"},
		{"FT.HYBRID", "rt", "SEARCH", "alpha", "VSIM", "@flat", "$q", "PARAMS", "2", "q", blob},
		{"FT.HYBRID", "rt", "SEARCH", "beta", "VSIM", "@graph", "$q", "KNN", "2", "K", "4", "PARAMS", "2", "q", blob},
		{"FT.HYBRID", "rt", "SEARCH", "gamma", "VSIM", "@flat", "$q", "RANGE", "2", "RADIUS", "0.5", "FILTER", "@g:{t2}", "PARAMS", "2", "q", blob},
		{"FT.HYBRID", "rt", "SEARCH", "alpha", "VSIM", "@flat", "$q", "WITHCURSOR", "COUNT", "2", "PARAMS", "2", "q", blob},
	}
	for form in forms {
		noted, eligible := route_notes(), search_route_work[.Eligible]
		submitted := compute_submitted
		reply := route_run(&r.c, form)
		testing.expectf(t, len(reply) > 0 && reply[0] != '-', "%v answered %q", form[:3], reply)
		testing.expectf(t, route_notes() == noted + 2 && search_route_work[.Eligible] == eligible + 2, "%v was noted as %v", form[:3], search_route_last)
		testing.expectf(t, r.c.compute == nil && compute_submitted == submitted + 1, "%v became %d jobs", form[:3], compute_submitted - submitted)
	}
	compute_threads = 0
	route_run(&r.c, forms[0])
	testing.expect_value(t, search_route_last, Search_Route.Disabled)
}

@(test)
search_route_counts_a_small_view_as_small :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	r: Route_Test
	route_open(t, &r, 0)
	defer route_close(&r)
	query := []string{"FT.SEARCH", "rt", "*", "LIMIT", "0", "3"}
	route_run(&r.c, query)
	testing.expect_value(t, search_route_last, Search_Route.Empty)
	for i in 0 ..< SEARCH_THREAD_MIN_DOCUMENTS - 1 {
		route_add(&r.c, i)
	}
	route_run(&r.c, query)
	testing.expect_value(t, search_route_last, Search_Route.Small)
	route_add(&r.c, SEARCH_THREAD_MIN_DOCUMENTS - 1)
	route_run(&r.c, query)
	testing.expect_value(t, search_route_last, Search_Route.Eligible)
	route_run(&r.c, []string{"FT.AGGREGATE", "rt", "*", "LIMIT", "0", "3"})
	testing.expect_value(t, search_route_last, Search_Route.Eligible)
	route_run(&r.c, []string{"DEL", "rt:0"})
	route_run(&r.c, query)
	testing.expect_value(t, search_route_last, Search_Route.Small)
	route_run(&r.c, []string{"FT.HYBRID", "rt", "SEARCH", "alpha", "VSIM", "@flat", "$q", "PARAMS", "2", "q", route_vector(1)})
	testing.expect_value(t, search_route_last, Search_Route.Small)
}

@(test)
search_route_keeps_transactions_scripts_tracking_and_socketless_requests_inline :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	r: Route_Test
	route_open(t, &r, SEARCH_THREAD_MIN_DOCUMENTS)
	defer route_close(&r)
	kept_exec, kept_lua, kept_child := tx_exec_conn, lua_active, pst.in_child
	defer {
		tx_exec_conn = kept_exec
		lua_active = kept_lua
		pst.in_child = kept_child
	}
	query := []string{"FT.SEARCH", "rt", "alpha", "LIMIT", "0", "3"}
	tx_exec_conn = &r.c
	route_run(&r.c, query)
	testing.expect_value(t, search_route_last, Search_Route.Transaction)
	tx_exec_conn = nil
	script: Lua_Invocation
	lua_active = &script
	route_run(&r.c, query)
	testing.expect_value(t, search_route_last, Search_Route.Script)
	lua_active = nil
	pst.in_child = true
	route_run(&r.c, query)
	testing.expect_value(t, search_route_last, Search_Route.Socketless)
	pst.in_child = false
	r.c.fd = -1
	route_run(&r.c, query)
	testing.expect_value(t, search_route_last, Search_Route.Socketless)
	r.c.fd = 7
	r.c.ps += {.Tracking}
	route_run(&r.c, query)
	testing.expect_value(t, search_route_last, Search_Route.Tracking)
	r.c.ps -= {.Tracking}
	profiles := [][]string{
		{"FT.PROFILE", "rt", "SEARCH", "QUERY", "alpha", "LIMIT", "0", "3"},
		{"FT.PROFILE", "rt", "AGGREGATE", "QUERY", "alpha", "LIMIT", "0", "3"},
		{"FT.PROFILE", "rt", "HYBRID", "QUERY", "SEARCH", "alpha", "VSIM", "@flat", "$q", "PARAMS", "2", "q", route_vector(1)},
	}
	for form in profiles {
		search_route_last = .Eligible
		profile := route_run(&r.c, form)
		testing.expectf(t, len(profile) > 0 && profile[0] != '-', "%v answered %q", form[:3], profile)
		testing.expect_value(t, search_route_last, Search_Route.Socketless)
	}
	route_run(&r.c, query)
	testing.expect_value(t, search_route_last, Search_Route.Eligible)
}

@(test)
search_route_keeps_hamming_labelled_graphs_and_lapsed_views_inline :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	r: Route_Test
	route_open(t, &r, SEARCH_THREAD_MIN_DOCUMENTS + 8)
	defer route_close(&r)
	route_run(&r.c, []string{"FT.SEARCH", "rt", "alpha", "SCORER", "HAMMING", "LIMIT", "0", "3"})
	testing.expect_value(t, search_route_last, Search_Route.Hamming)
	route_run(&r.c, []string{"FT.AGGREGATE", "rt", "alpha", "SCORER", "HAMMING", "ADDSCORES", "LIMIT", "0", "3"})
	testing.expect_value(t, search_route_last, Search_Route.Hamming)
	route_run(&r.c, []string{"FT.HYBRID", "rt", "SEARCH", "alpha", "SCORER", "HAMMING", "VSIM", "@flat", "$q", "PARAMS", "2", "q", route_vector(1)})
	testing.expect_value(t, search_route_last, Search_Route.Hamming)
	index := search_find("rt", ow.SHARED_BOTTOM)
	testing.expect(t, index != nil)
	if index == nil {
		return
	}
	part := index.partitions[ow.SHARED_BOTTOM]
	testing.expect(t, part != nil)
	if part == nil {
		return
	}
	data := &part.data
	params := []fq.Param{{name = "q", value = route_vector(2)}}
	options := fi.Query_Options{dialect = 2, params = params}
	graph, graph_error := fi.parse(data, "*=>[KNN 3 @graph $q AS d]", options)
	defer fq.parsed_destroy(graph)
	ranged, ranged_error := fi.parse(data, "@graph:[VECTOR_RANGE 0.5 $q]", options)
	defer fq.parsed_destroy(ranged)
	flat, flat_error := fi.parse(data, "@g:{t1}=>[KNN 3 @flat $q AS d]", options)
	defer fq.parsed_destroy(flat)
	testing.expect(t, graph_error.code == .None && ranged_error.code == .None && flat_error.code == .None)
	if graph == nil || ranged == nil || flat == nil {
		return
	}
	graph_field, _ := fi.field_index(data, "graph")
	flat_field, _ := fi.field_index(data, "flat")
	kept_labels := labels_on
	defer labels_on = kept_labels
	labels_on = false
	testing.expect_value(t, search_route_clauses(data, graph), Search_Route.Eligible)
	testing.expect_value(t, search_route_clauses(data, ranged), Search_Route.Eligible)
	testing.expect_value(t, search_route_clauses(data, nil, nil, graph_field), Search_Route.Eligible)
	labels_on = true
	testing.expect_value(t, search_route_clauses(data, graph), Search_Route.Labelled_Graph)
	testing.expect_value(t, search_route_clauses(data, ranged), Search_Route.Labelled_Graph)
	testing.expect_value(t, search_route_clauses(data, flat, graph), Search_Route.Labelled_Graph)
	testing.expect_value(t, search_route_clauses(data, nil, nil, graph_field), Search_Route.Labelled_Graph)
	testing.expect_value(t, search_route_clauses(data, flat), Search_Route.Eligible)
	testing.expect_value(t, search_route_clauses(data, flat, nil, flat_field), Search_Route.Eligible)
	labels_on = kept_labels
	view: Search_Query_View
	testing.expect(t, search_query_view_open(&view, index, ow.SHARED_BOTTOM, nil))
	testing.expect_value(t, search_route_of(&r.c, &view, .Bm25std, .Labelled_Graph), Search_Route.Labelled_Graph)
	testing.expect_value(t, search_route_of(&r.c, &view, .Bm25std, .Labelled_Nested), Search_Route.Labelled_Nested)
	testing.expect_value(t, search_route_of(&r.c, &view, .Bm25std, .Eligible), Search_Route.Eligible)
	labels_on = true
	search_route_note(&r.c, &view, .Bm25std, graph)
	testing.expect_value(t, search_route_last, Search_Route.Labelled_Graph)
	view.state.judged = false
	testing.expect_value(t, search_route_of(&r.c, &view, .Bm25std, .Eligible), Search_Route.Eligible)
	labels_on = kept_labels
	testing.expect_value(t, search_route_of(&r.c, &view, .Bm25std, .Eligible), Search_Route.Unjudged)
	search_query_view_close(&view)
	route_run(&r.c, []string{"PEXPIRE", "rt:3", "5000"})
	route_run(&r.c, []string{"FT.SEARCH", "rt", "alpha", "LIMIT", "0", "3"})
	testing.expect_value(t, search_route_last, Search_Route.Eligible)
	srv.now_ms += 6000
	route_run(&r.c, []string{"FT.SEARCH", "rt", "alpha", "LIMIT", "0", "3"})
	testing.expect_value(t, search_route_last, Search_Route.Lapsed)
}

@(test)
search_route_keeps_a_vector_clause_below_another_clause_inline_with_labels :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	r: Route_Test
	route_open(t, &r, SEARCH_THREAD_MIN_DOCUMENTS)
	defer route_close(&r)
	index := search_find("rt", ow.SHARED_BOTTOM)
	testing.expect(t, index != nil && index.partitions[ow.SHARED_BOTTOM] != nil)
	if index == nil || index.partitions[ow.SHARED_BOTTOM] == nil {
		return
	}
	data := &index.partitions[ow.SHARED_BOTTOM].data
	params := []fq.Param{{name = "q", value = route_vector(2)}}
	kept_labels := labels_on
	defer labels_on = kept_labels
	cases := []struct {
		query:           string,
		alone, filtered: Search_Route,
	}{
		{"alpha @g:{t1} -@n:[0 9]", .Eligible, .Eligible},
		{"@flat:[VECTOR_RANGE 0.5 $q]", .Eligible, .Eligible},
		{"@flat:[VECTOR_RANGE 0.5 $q]=>{$yield_distance_as: near}", .Eligible, .Eligible},
		{"@g:{t1}=>[KNN 3 @flat $q AS d]", .Eligible, .Labelled_Nested},
		{"*=>[KNN 3 @flat $q AS d]", .Eligible, .Labelled_Nested},
		{"@g:{t1} @flat:[VECTOR_RANGE 0.5 $q]", .Labelled_Nested, .Labelled_Nested},
		{"@g:{t1} | @flat:[VECTOR_RANGE 0.5 $q]", .Labelled_Nested, .Labelled_Nested},
		{"-@flat:[VECTOR_RANGE 0.5 $q]", .Labelled_Nested, .Labelled_Nested},
		{"~@flat:[VECTOR_RANGE 0.5 $q]", .Labelled_Nested, .Labelled_Nested},
		{"(@flat:[VECTOR_RANGE 0.5 $q])=>[KNN 3 @flat $q AS d]", .Labelled_Nested, .Labelled_Nested},
		{"@g:{t1} @graph:[VECTOR_RANGE 0.5 $q]", .Labelled_Graph, .Labelled_Graph},
	}
	plain, plain_error := fi.parse(data, "alpha", fi.Query_Options{dialect = 2})
	defer fq.parsed_destroy(plain)
	testing.expect(t, plain_error.code == .None)
	for example in cases {
		parsed, problem := fi.parse(data, example.query, fi.Query_Options{dialect = 2, params = params})
		testing.expectf(t, problem.code == .None, "%s: %v", example.query, problem)
		labels_on = true
		alone, filtered := search_route_clauses(data, parsed), search_route_clauses(data, plain, parsed)
		labels_on = false
		open := search_route_clauses(data, parsed)
		labels_on = kept_labels
		testing.expectf(t, alone == example.alone && filtered == example.filtered, "%s is %v alone and %v as a filter", example.query, alone, filtered)
		testing.expectf(t, open == .Eligible, "%s is %v without labels", example.query, open)
		fq.parsed_destroy(parsed)
	}
}
