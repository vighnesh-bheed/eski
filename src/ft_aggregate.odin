package main

import "base:runtime"
import "core:fmt"
import fi "ftindex"
import fq "ftquery"

FT_Aggregate_Prepared :: struct {
	allocator: runtime.Allocator,
	view:      Search_Query_View,
	index:     ^Search_Index,
	pipeline:  FT_Pipeline,
	parsed:    ^fq.Parsed,
	data:      ^fi.Index,
	known:     map[string]bool,
	knn:       ^fq.Vector_Query,
	options:   fi.Execute_Options,
	direct:    FT_Direct,
	single:    bool,
	planned:   bool,
}

ft_aggregate_unscored :: proc(pipeline: ^FT_Pipeline, knn: bool) -> bool {
	return !knn && !pipeline.add_scores && !labels_on && !search_order_whole()
}

cmd_ft_aggregate :: proc(c: ^Conn, argv: [][]u8) {
	if compute_threads == 0 || !search_threaded(FT_Aggregate_Prepared, c, argv, ft_aggregate_prepare, ft_aggregate_facts, ft_aggregate_finish, ft_aggregate_close) {
		ft_aggregate_command(c, argv, nil)
	}
}

ft_aggregate_facts :: proc(p: ^FT_Aggregate_Prepared) -> Search_Job_Facts {
	return {view = &p.view, scorer = p.options.scorer_kind, parsed = p.parsed, field = -1, timeout_ms = p.pipeline.search.timeout_ms}
}

ft_aggregate_command :: proc(c: ^Conn, argv: [][]u8, walker: ^Search_Walker, plan: ^Search_Walk_Plan = nil) {
	p: FT_Aggregate_Prepared
	defer ft_aggregate_close(&p)
	if ft_aggregate_prepare(c, argv, &p, plan) {
		ft_aggregate_finish(c, &p, walker)
	}
}

ft_aggregate_close :: proc(p: ^FT_Aggregate_Prepared) {
	fq.parsed_destroy(p.parsed)
	search_query_view_close(&p.view)
}

ft_aggregate_prepare :: proc(c: ^Conn, argv: [][]u8, p: ^FT_Aggregate_Prepared, plan: ^Search_Walk_Plan) -> bool {
	reader := search_scope()
	p.index = search_query_index(c, string(argv[1]), reader)
	if p.index == nil {
		return false
	}
	index := p.index
	pipeline := &p.pipeline
	if err := ft_pipeline_parse(argv[3:], false, pipeline, on_json = index.spec.on_json); err != "" {
		reply_error(c, err)
		return false
	}
	if pipeline.expand {
		if reason := search_expand_error(c, pipeline.search.query_options.dialect, index.spec.on_json); reason != "" {
			reply_error(c, reason)
			return false
		}
	}
	view := &p.view
	if !search_query_view_open(view, index, reader, pipeline.search.timeout_ms, pipeline.search.in_keys) {
		reply_error(c, SEARCH_OUT_OF_MEMORY)
		return false
	}
	if pipeline.search.has_in_keys && view.state.keys == nil {
		view.state.keys = make(map[string]bool, 1, context.temp_allocator)
	}
	p.data = view.view.indexes[0]
	error: fq.Error
	p.parsed, error = fi.parse(p.data, string(argv[2]), pipeline.search.query_options, p.allocator if p.allocator.procedure != nil else context.allocator)
	parsed := p.parsed
	if error.code == .None && len(view.snapshots) == 0 {
		error = search_validate_empty_vectors(parsed, p.data)
	}
	if error.code != .None {
		reply_error(c, fq.error_reply(error, context.temp_allocator))
		return false
	}
	search_note_dialect(index, pipeline.search.query_options.dialect)
	p.known = make(map[string]bool, context.temp_allocator)
	p.knn = search_knn(parsed)
	knn := p.knn
	for node in parsed.query.nodes {
		if node.kind == .Vector && node.vector.score_alias != "" {
			p.known[node.vector.score_alias] = true
		}
	}
	if knn != nil && knn.score_alias == "" {
		knn.score_alias = fmt.tprintf("__%s_score", index.spec.definition.fields[knn.field].name)
		p.known[knn.score_alias] = true
	}
	if pipeline.add_scores {
		p.known["__score"] = true
	}
	p.options = pipeline.search.execute_options
	p.options.unscored_wildcard = pipeline.search.has_in_keys
	if !labels_on && !search_order_whole() {
		when !SEARCH_LIVENESS_AUDIT {
			if view.state.judged && view.state.keys == nil {
				view.view.accept = nil
			}
		}
		if ft_aggregate_unscored(pipeline, knn != nil) {
			p.options.unscored = true
			search_plain_note(.Unscored)
		}
	}
	when ODIN_TEST {
		search_route_note(c, view, p.options.scorer_kind, parsed)
	}
	p.single = len(view.view.indexes) == 1 && !labels_on
	if p.single && knn == nil && c.search_profile == nil {
		p.direct, p.planned = ft_direct_plan(index, pipeline, p.data, &p.options, p.known)
	}
	if plan != nil {
		ft_aggregate_plan(p, plan)
	}
	return true
}

@(private = "file")
ft_aggregate_plan :: proc(p: ^FT_Aggregate_Prepared, plan: ^Search_Walk_Plan) {
	search_walk_plan_begin(plan, p.index, &p.view, &p.pipeline.search.query_options)
	walked := search_collect_options(&p.view, p.options)
	if !p.planned {
		for data, i in p.view.view.indexes {
			search_walk_plan_add(plan, .Query, i, &p.view, p.parsed, walked, search_knn_k(data, p.knn))
		}
		return
	}
	probing := ft_direct_probes(&p.direct, p.parsed)
	if probing {
		probe := walked
		probe.limit = 0
		search_walk_plan_add(plan, .Probe, 0, &p.view, p.parsed, probe, 0)
	}
	search_walk_plan_add(plan, .Direct, 0, &p.view, p.parsed, walked, 0, optional = probing)
}

ft_aggregate_finish :: proc(c: ^Conn, p: ^FT_Aggregate_Prepared, walker: ^Search_Walker) {
	index := p.index
	view := &p.view
	pipeline := &p.pipeline
	parsed := p.parsed
	knn := p.knn
	result: FT_Pipeline_Result
	truncated: bool
	docs: []Search_Row
	direct := FT_Direct_Status.Declined
	if p.planned {
		result, truncated, direct = ft_direct_run(c, index, view, pipeline, parsed, p.options, p.data, &p.direct, walker)
		if direct == .Replied {
			return
		}
	}
	if direct == .Declined {
		good: bool
		docs, _, truncated, good = search_collect(c, view, parsed, p.options, knn, walker, knn == nil)
		if !good {
			return
		}
		order := Search_Sort{kind = .Id, scoped = labels_on}
		keep := len(docs)
		if knn != nil {
			order.kind = .Distance
			for &doc in docs {
				doc.sort = {true, doc.nearest, ""}
			}
			keep = int(min(knn.k, u64(len(docs))))
		}
		ascending := knn == nil && p.single && !search_order_whole()
		for at := 1; ascending && at < len(docs); at += 1 {
			ascending = docs[at - 1].id < docs[at].id
		}
		if !ascending {
			search_rows_first(docs, keep, &order)
		}
		docs = docs[:keep]
		reach := len(docs)
		if c.search_profile == nil && !search_order_whole() {
			reach = min(reach, ft_pipeline_reach(pipeline.steps[:]))
		}
		rows := ft_pipeline_rows(docs[:reach], pipeline.add_scores, ft_pipeline_cells(pipeline, int(knn != nil)))
		err: string
		result, err = ft_pipeline_run(index, pipeline, rows, p.known, &view.state, false, c.search_profile, p.data if p.single else nil, len(docs))
		if err != "" {
			reply_error(c, err)
			return
		}
	}
	result.warn = truncated
	if search_deadline_reached(&view.state) {
		search_execution_error(c, .Timeout, {})
		return
	}
	if index.uses < max(i64) {
		index.uses += 1
	}
	search_profile_note(c, &parsed.query, len(result.rows), len(docs), result.warn, knn != nil, result.loaded)
	if pipeline.cursor.enabled {
		ft_cursor_reply_start(c, index, &view.state, pipeline.cursor, result, docs)
		return
	}
	total := result.total
	if result.streamed && c.resp >= RESP3 {
		total = result.skipped + len(result.rows)
	}
	ft_reply_aggregate(c, result.rows, total, result.warn, result.expand)
}
