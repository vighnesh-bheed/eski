package main

import "core:fmt"
import fi "ftindex"
import fq "ftquery"

ft_aggregate_unscored :: proc(pipeline: ^FT_Pipeline, knn: bool) -> bool {
	return !knn && !pipeline.add_scores && !labels_on && !search_order_whole()
}

cmd_ft_aggregate :: proc(c: ^Conn, argv: [][]u8) {
	reader := search_scope()
	index := search_query_index(c, string(argv[1]), reader)
	if index == nil {
		return
	}
	pipeline: FT_Pipeline
	if err := ft_pipeline_parse(argv[3:], false, &pipeline, on_json = index.spec.on_json); err != "" {
		reply_error(c, err)
		return
	}
	if pipeline.expand {
		if reason := search_expand_error(c, pipeline.search.query_options.dialect, index.spec.on_json); reason != "" {
			reply_error(c, reason)
			return
		}
	}
	view: Search_Query_View
	defer search_query_view_close(&view)
	if !search_query_view_open(&view, index, reader, pipeline.search.timeout_ms, pipeline.search.in_keys) {
		reply_error(c, SEARCH_OUT_OF_MEMORY)
		return
	}
	if pipeline.search.has_in_keys && view.state.keys == nil {
		view.state.keys = make(map[string]bool, 1, context.temp_allocator)
	}
	data := view.view.indexes[0]
	parsed, error := fi.parse(data, string(argv[2]), pipeline.search.query_options)
	defer fq.parsed_destroy(parsed)
	if error.code == .None && len(view.snapshots) == 0 {
		error = search_validate_empty_vectors(parsed, data)
	}
	if error.code != .None {
		reply_error(c, fq.error_reply(error, context.temp_allocator))
		return
	}
	search_note_dialect(index, pipeline.search.query_options.dialect)
	known := make(map[string]bool, context.temp_allocator)
	knn := search_knn(parsed)
	for node in parsed.query.nodes {
		if node.kind == .Vector && node.vector.score_alias != "" {
			known[node.vector.score_alias] = true
		}
	}
	if knn != nil && knn.score_alias == "" {
		knn.score_alias = fmt.tprintf("__%s_score", index.spec.definition.fields[knn.field].name)
		known[knn.score_alias] = true
	}
	if pipeline.add_scores {
		known["__score"] = true
	}
	options := pipeline.search.execute_options
	options.unscored_wildcard = pipeline.search.has_in_keys
	if !labels_on && !search_order_whole() {
		when !SEARCH_LIVENESS_AUDIT {
			if view.state.judged && view.state.keys == nil {
				view.view.accept = nil
			}
		}
		if ft_aggregate_unscored(&pipeline, knn != nil) {
			options.unscored = true
			search_plain_note(.Unscored)
		}
	}
	when ODIN_TEST {
		search_route_note(c, &view, options.scorer_kind, parsed)
	}
	single := len(view.view.indexes) == 1 && !labels_on
	result: FT_Pipeline_Result
	truncated: bool
	docs: []Search_Row
	direct := FT_Direct_Status.Declined
	if single && knn == nil && c.search_profile == nil {
		if plan, planned := ft_direct_plan(index, &pipeline, data, &options, known); planned {
			result, truncated, direct = ft_direct_run(c, index, &view, &pipeline, parsed, options, data, &plan)
			if direct == .Replied {
				return
			}
		}
	}
	if direct == .Declined {
		good: bool
		docs, _, truncated, good = search_collect(c, &view, parsed, options, knn, knn == nil)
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
		ascending := knn == nil && single && !search_order_whole()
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
		rows := ft_pipeline_rows(docs[:reach], pipeline.add_scores, ft_pipeline_cells(&pipeline, int(knn != nil)))
		err: string
		result, err = ft_pipeline_run(index, &pipeline, rows, known, &view.state, false, c.search_profile, data if single else nil, len(docs))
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
