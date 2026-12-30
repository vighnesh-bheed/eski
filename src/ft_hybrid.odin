package main

import "base:runtime"
import "core:fmt"
import "retrieve"
import "core:slice"
import dt "doctable"
import fi "ftindex"
import fq "ftquery"

FT_Hybrid_Hit :: struct {
	doc: Search_Row,
	text_rank, vector_rank: int,
	text_score, vector_score: f64,
}

FT_Hybrid_Prepared :: struct {
	allocator: runtime.Allocator,
	view:      Search_Query_View,
	index:     ^Search_Index,
	req:       FT_Hybrid_Request,
	parsed:    ^fq.Parsed,
	exec:      fi.Execute_Options,
	started:   u64,
}

cmd_ft_hybrid :: proc(c: ^Conn, argv: [][]u8) {
	if compute_threads == 0 || !search_threaded(FT_Hybrid_Prepared, c, argv, ft_hybrid_prepare, ft_hybrid_facts, ft_hybrid_finish, ft_hybrid_close) {
		ft_hybrid_command(c, argv, nil)
	}
}

ft_hybrid_facts :: proc(p: ^FT_Hybrid_Prepared) -> Search_Job_Facts {
	return {view = &p.view, scorer = p.exec.scorer_kind, parsed = p.parsed, filter = p.req.vector.filter, field = p.req.vector.field, timeout_ms = p.req.pipeline.search.timeout_ms}
}

ft_hybrid_command :: proc(c: ^Conn, argv: [][]u8, walker: ^Search_Walker, plan: ^Search_Walk_Plan = nil) {
	p: FT_Hybrid_Prepared
	defer ft_hybrid_close(&p)
	if ft_hybrid_prepare(c, argv, &p, plan) {
		ft_hybrid_finish(c, &p, walker)
	}
}

ft_hybrid_close :: proc(p: ^FT_Hybrid_Prepared) {
	fq.parsed_destroy(p.req.vector.filter)
	fq.parsed_destroy(p.parsed)
	search_query_view_close(&p.view)
}

ft_hybrid_prepare :: proc(c: ^Conn, argv: [][]u8, p: ^FT_Hybrid_Prepared, plan: ^Search_Walk_Plan) -> bool {
	p.started = mono_posix_ns()
	allocator := p.allocator if p.allocator.procedure != nil else context.allocator
	reader := search_scope()
	p.index = search_query_index(c, string(argv[1]), reader)
	if p.index == nil {
		return false
	}
	index := p.index
	req := &p.req
	if err := ft_hybrid_parse(argv[2:], req); err != "" {
		reply_error(c, err)
		return false
	}
	view := &p.view
	if !search_query_view_open(view, index, reader, req.pipeline.search.timeout_ms) {
		reply_error(c, SEARCH_OUT_OF_MEMORY)
		return false
	}
	data := view.view.indexes[0]
	field, found := fi.field_index(data, req.field)
	if !found {
		reply_error(c, ft_error("SEARCH_SYNTAX Unknown field `", req.field, "`"))
		return false
	}
	vector_field := &data.definition.fields[field]
	if vector_field.kind != .Vector {
		reply_error(c, ft_error("SEARCH_SYNTAX Expected a VECTOR field `", req.field, "`"))
		return false
	}
	opts := req.pipeline.search.query_options
	found = false
	for param in opts.params {
		if param.name == req.parameter {
			req.vector.blob = transmute([]u8)param.value
			found = true
			break
		}
	}
	if !found {
		reply_error(c, ft_error("SEARCH_PARAM_NOT_FOUND Parameter not found `", req.parameter, "`"))
		return false
	}
	if count, expected := len(req.vector.blob), fi.field_vector_bytes(data, field); count != expected {
		reply_error(c, fmt.tprintf("SEARCH_QUERY_BAD Error parsing vector similarity query: query vector blob size (%d) does not match index's expected size (%d).", count, expected))
		return false
	}
	if !fi.vector_query_accepts(vector_field.vector, req.vector.ef_runtime != 0, req.vector.epsilon != 0) {
		reply_error(c, "SEARCH_OPTION_INVALID Invalid option (Error parsing vector similarity parameters)")
		return false
	}
	req.vector.field = field
	problem: fq.Error
	p.parsed, problem = fi.parse(data, req.query, opts, allocator)
	if problem.code != .None {
		reply_error(c, fq.error_reply(problem, context.temp_allocator))
		return false
	}
	if search_knn(p.parsed) != nil {
		reply_error(c, "SEARCH_OPTION_INVALID Query is not supported")
		return false
	}
	if req.has_filter {
		req.vector.filter, problem = fi.parse(data, req.filter, opts, allocator)
		if problem.code != .None {
			reply_error(c, fq.error_reply(problem, context.temp_allocator))
			return false
		}
	}
	search_note_dialect(index, opts.dialect)
	exec := &p.exec
	exec^ = req.pipeline.search.execute_options
	exec.view = &view.view
	exec.builtin_patterns = true
	exec.unscored_tags = true
	exec.explain_scores = req.explain
	if !labels_on && !req.pipeline.cursor.enabled && !fi.scorer_needs(exec.scorer_kind, .Normalised) {
		exec.limit = req.fusion.window
	}
	when ODIN_TEST {
		search_route_note(c, view, exec.scorer_kind, p.parsed, req.vector.filter, req.vector.field)
	}
	if plan != nil {
		search_walk_plan_begin(plan, index, view, &req.pipeline.search.query_options)
		walked := search_collect_options(view, exec^)
		for _, i in view.view.indexes {
			search_walk_plan_add(plan, .Query, i, view, p.parsed, walked, 0)
		}
		for part, i in view.view.indexes {
			vector := req.vector
			ft_hybrid_vector_widen(part, &vector)
			search_walk_plan_add(plan, .Vector, i, view, vector.filter, exec^, 0, &vector)
		}
	}
	return true
}

ft_hybrid_finish :: proc(c: ^Conn, p: ^FT_Hybrid_Prepared, walker: ^Search_Walker) {
	index := p.index
	req := &p.req
	view := &p.view
	text_docs, _, warn, good := search_collect(c, view, p.parsed, p.exec, nil, walker)
	if !good {
		return
	}
	sort := Search_Sort{kind = .Score, scoped = labels_on}
	for &doc in text_docs {
		doc.sort = {true, doc.score, ""}
	}
	search_rows_first(text_docs, len(text_docs) if req.pipeline.cursor.enabled else req.fusion.window, &sort)
	vectors, valid := ft_hybrid_collect_vector(c, view, req, p.exec, walker)
	if !valid {
		return
	}
	if req.pipeline.cursor.enabled {
		if ft_hybrid_start_cursors(c, index, req, text_docs, vectors, &view.state, warn) && index.uses < max(i64) {
			index.uses += 1
		}
		return
	}
	fused := ft_hybrid_fuse(req, text_docs, vectors)
	ordered := !req.pipeline.no_sort || ft_pipeline_has_limit(&req.pipeline)
	if ordered {
		ft_hybrid_sort(fused)
	}
	known := make(map[string]bool, context.temp_allocator)
	rows, err := ft_hybrid_rows(index, req, fused, &known, view.state.now)
	if err != "" {
		reply_error(c, err)
		return
	}
	result, pipeline_error := ft_pipeline_run(index, &req.pipeline, rows, known, &view.state, true, c.search_profile)
	if pipeline_error != "" {
		reply_error(c, pipeline_error)
		return
	}
	if search_deadline_reached(&view.state) {
		search_execution_error(c, .Timeout, {})
		return
	}
	if index.uses < max(i64) {
		index.uses += 1
	}
	search_profile_note(c, &p.parsed.query, min(req.fusion.window, len(text_docs)), len(text_docs), warn, false, result.loaded)
	elapsed := f64(mono_posix_ns() - p.started + search_job_ns(walker)) / 1e6 if !labels_on || access.top else 0
	profile := c.search_profile
	if c.resp < RESP3 && profile != nil {
		reply_array(c, 9)
	} else {
		reply_map(c, 4 + int(profile != nil))
	}
	reply_simple(c, "total_results")
	reply_int(c, i64(result.total))
	reply_simple(c, "results")
	reply_array(c, len(result.rows))
	for &row in result.rows {
		reply_map(c, len(row.cells) + int(row.doc.explanation.text != ""))
		if row.doc.explanation.text != "" {
			reply_simple(c, "score")
			search_reply_score(c, row.doc.score, &row.doc.explanation, true)
		}
		for field in row.cells {
			reply_bulk_str(c, field.name)
			ft_reply_value(c, field.value)
		}
	}
	reply_simple(c, "warnings")
	ft_reply_warnings(c, warn)
	reply_simple(c, "execution_time")
	reply_double(c, elapsed)
	if profile != nil {
		profile.vector_count = len(vectors)
		profile.fused_count = len(fused)
		profile.ranged = req.vector.range
		if c.resp >= RESP3 {
			reply_simple(c, "Profile")
		}
		search_profile_hybrid(c, profile, elapsed, ordered, fi.fusion_merger(&req.fusion))
	}
}

ft_hybrid_vector_widen :: #force_inline proc(data: ^fi.Index, vector: ^fi.Hybrid_Vector) {
	if labels_on && !vector.range && fi.vector_has(data.definition.fields[vector.field].vector, .Exhaustive) {
		vector.k = max(vector.k, fi.vector_count(data, vector.field))
	}
}

ft_hybrid_collect_vector :: proc(c: ^Conn, view: ^Search_Query_View, req: ^FT_Hybrid_Request, opts: fi.Execute_Options, walker: ^Search_Walker) -> ([]Search_Row, bool) {
	local_opts := opts
	out := make([dynamic]Search_Row, context.temp_allocator)
	for data, ordinal in view.view.indexes {
		found := make([dynamic]fi.Vector_Hit, context.temp_allocator)
		vector := req.vector
		ft_hybrid_vector_widen(data, &vector)
		err, problem := search_walk_vector(walker, view, ordinal, &vector, &local_opts, &found)
		if err == .None && search_deadline_reached(&view.state) {
			err = .Timeout
		}
		if err != .None {
			search_execution_error(c, err, problem)
			return nil, false
		}
		metric := data.definition.fields[vector.field].vector.metric
		for hit in found {
			doc := dt.get(&data.docs, hit.doc)
			append(&out, Search_Row{
				key = doc.key, scope = view.state.scopes[data], id = hit.doc, part = u32(ordinal),
				nearest = hit.distance, score = fi.vector_similarity(metric, hit.distance), sort = {true, hit.distance, ""},
			})
		}
	}
	sort := Search_Sort{kind = .Distance, scoped = labels_on}
	search_rows_first(out[:], len(out) if req.vector.range else req.vector.k, &sort)
	if !req.vector.range && len(out) > req.vector.k {
		return out[:req.vector.k], true
	}
	return out[:], true
}

ft_hybrid_fuse :: proc(req: ^FT_Hybrid_Request, terms, vectors: []Search_Row) -> []FT_Hybrid_Hit {
	a := context.temp_allocator
	text_hits := terms[:min(len(terms), req.fusion.window)]
	vector_hits := vectors[:min(len(vectors), req.fusion.window)]
	result := make([dynamic]FT_Hybrid_Hit, 0, len(text_hits) + len(vector_hits), a)
	ids := make(map[string]int, a)
	text_ranked := make([]retrieve.Ranked, len(text_hits), a)
	vector_ranked := make([]retrieve.Ranked, len(vector_hits), a)
	for doc, rank in text_hits {
		ids[doc.key] = len(result)
		text_ranked[rank] = retrieve.Ranked{doc = u32(len(result)), score = doc.score}
		append(&result, FT_Hybrid_Hit{doc = doc, text_rank = rank + 1, text_score = doc.score})
	}
	for doc, rank in vector_hits {
		pos, exists := ids[doc.key]
		if !exists {
			pos = len(result)
			append(&result, FT_Hybrid_Hit{doc = doc})
		}
		vector_ranked[rank] = retrieve.Ranked{doc = u32(pos), score = doc.score}
		row := &result[pos]
		row.vector_rank, row.vector_score = rank + 1, doc.score
	}
	fusion := fi.fusion_make(&req.fusion)
	fused := make([dynamic]retrieve.Ranked, 0, len(result), a)
	branches := [2][]retrieve.Ranked{text_ranked, vector_ranked}
	if retrieve.fuse(&fusion, branches[:], &fused) != .None || len(fused) != len(result) {
		return nil
	}
	for entry in fused {
		result[entry.doc].doc.score = entry.score
	}
	return result[:]
}

ft_hybrid_sort :: proc(hits: []FT_Hybrid_Hit) {
	sort := Search_Sort{kind = .Score, scoped = labels_on}
	slice.sort_by_with_data(hits, proc(a, b: FT_Hybrid_Hit, order: rawptr) -> bool {
		left, right := a.doc, b.doc
		left.sort, right.sort = {true, left.score, ""}, {true, right.score, ""}
		return search_row_before(left, right, order)
	}, &sort)
}

ft_hybrid_rows :: proc(index: ^Search_Index, req: ^FT_Hybrid_Request, hits: []FT_Hybrid_Hit, known: ^map[string]bool, now: u64) -> ([]FT_Row, string) {
	rows := make([]FT_Row, len(hits), context.temp_allocator)
	fused_name := req.fused_alias if req.fused_alias != "" else "__score"
	load := false
	for step in req.pipeline.steps {
		load = load || step.kind == .Load
	}
	if req.fused_alias != "" &&
	   (req.fused_alias == req.text_alias || req.fused_alias == req.vector_alias || (!load && req.fused_alias == "__key")) {
		return nil, ft_error("SEARCH_FIELD_DUP Could not create score alias, name already exists in query, score alias: ", req.fused_alias)
	}
	if req.text_alias != "" { known^[req.text_alias] = true }
	if req.vector_alias != "" { known^[req.vector_alias] = true }
	if !load || req.fused_alias != "" { known^[fused_name] = true }
	if !load { known^["__key"] = true }
	for &hit, i in hits {
		row := &rows[i]
		row.doc, row.order = hit.doc, i
		row.doc.explanation = {}
		if req.explain {
			row.doc.explanation = ft_hybrid_explanation(req, &hit)
		}
		row.doc.values = nil
		if req.text_alias != "" && hit.text_rank != 0 {
			ft_set_cell(row, req.text_alias, hit.text_score)
		}
		if !load {
			ft_set_cell(row, "__key", hit.doc.key)
			if req.fused_alias == "" {
				ft_set_cell(row, fused_name, hit.doc.score)
			}
		} else {
			search_add_distance(&row.doc, fused_name, hit.doc.score)
			if req.vector_alias != "" && req.vector_alias != fused_name && hit.vector_rank != 0 {
				search_add_distance(&row.doc, req.vector_alias, hit.vector_score)
			}
		}
	}
	schema := ft_schema_columns(index, false)
	for &step in req.pipeline.steps {
		if step.kind != .Load {
			continue
		}
		if req.fused_alias != "" {
			for field in step.fields {
				if field.name == req.fused_alias {
					return nil, ft_error("SEARCH_FIELD_DUP Could not create score alias, name already exists in query, score alias: ", req.fused_alias)
				}
			}
		}
		ft_pipeline_load(rows, &step, schema, known, now, index.spec.on_json, req.pipeline.search.query_options.dialect)
	}
	for hit, i in hits {
		row := &rows[i]
		if req.vector_alias != "" && req.vector_alias != fused_name && hit.vector_rank != 0 {
			ft_set_cell(row, req.vector_alias, hit.vector_score)
		}
		if req.fused_alias != "" {
			ft_set_cell(row, fused_name, hit.doc.score)
		}
	}
	return rows, ""
}

ft_hybrid_cursor_result :: proc(index: ^Search_Index, req: ^FT_Hybrid_Request, docs: []Search_Row, alias: string, now: u64, warn: bool) -> FT_Pipeline_Result {
	rows := ft_pipeline_rows(docs, false)
	known := make(map[string]bool, context.temp_allocator)
	schema := ft_schema_columns(index, false)
	loaded := false
	for &row in rows {
		if alias != "" {
			ft_set_cell(&row, alias, row.doc.score)
		}
	}
	for &step in req.pipeline.steps {
		if step.kind == .Load {
			loaded = true
			ft_pipeline_load(rows, &step, schema, &known, now, index.spec.on_json, req.pipeline.search.query_options.dialect)
		}
	}
	if !loaded {
		for &row in rows {
			ft_set_cell(&row, "__key", row.doc.key)
		}
	}
	return FT_Pipeline_Result{rows = rows, total = len(rows), buffered = true, warn = warn}
}

ft_hybrid_start_cursors :: proc(c: ^Conn, index: ^Search_Index, req: ^FT_Hybrid_Request, text_docs, vectors: []Search_Row, state: ^Search_Query_State, warn: bool) -> bool {
	text_result := ft_hybrid_cursor_result(index, req, text_docs, req.text_alias, state.now, warn)
	vector_result := ft_hybrid_cursor_result(index, req, vectors, req.vector_alias, state.now, false)
	text_cursor := ft_cursor_store(c, index, state, req.pipeline.cursor, text_result, 0, text_docs, true)
	if text_cursor == nil {
		reply_error(c, ft_cursor_full())
		return false
	}
	vector_cursor := ft_cursor_store(c, index, state, req.pipeline.cursor, vector_result, 0, vectors, true)
	if vector_cursor == nil {
		ft_cursor_delete(text_cursor)
		reply_error(c, ft_cursor_full())
		return false
	}
	reply_map(c, 3)
	reply_simple(c, "SEARCH")
	reply_int(c, text_cursor.id)
	reply_simple(c, "VSIM")
	reply_int(c, vector_cursor.id)
	reply_simple(c, "warnings")
	ft_reply_warnings(c, warn)
	return true
}

ft_hybrid_explanation :: proc(req: ^FT_Hybrid_Request, hit: ^FT_Hybrid_Hit) -> retrieve.Explanation {
	details := fi.Fusion_Hit{
		text_rank = hit.text_rank, vector_rank = hit.vector_rank, text_score = hit.text_score, vector_score = hit.vector_score,
		score = hit.doc.score, ranged = req.vector.range, scorer = fi.scorer_name(req.pipeline.search.execute_options.scorer_kind),
		text = hit.doc.explanation,
	}
	return fi.fusion_explain(&req.fusion, &details)
}
