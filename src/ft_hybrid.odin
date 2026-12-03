package main

import "retrieve"
import "core:slice"
import dt "doctable"
import fi "ftindex"

FT_Hybrid_Hit :: struct {
	doc: Search_Row,
	text_rank, vector_rank: int,
	text_score, vector_score: f64,
}

ft_hybrid_collect_vector :: proc(c: ^Conn, view: ^Search_Query_View, req: ^FT_Hybrid_Request, opts: fi.Execute_Options) -> ([]Search_Row, bool) {
	local_opts := opts
	out := make([dynamic]Search_Row, context.temp_allocator)
	for data in view.view.indexes {
		found := make([dynamic]fi.Vector_Hit, context.temp_allocator)
		vector := req.vector
		if labels_on && !vector.range && fi.vector_has(data.definition.fields[vector.field].vector, .Exhaustive) {
			vector.k = max(vector.k, fi.vector_count(data, vector.field))
		}
		err, problem := fi.vector_branch(data, &vector, &local_opts, &found)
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
				key = doc.key, scope = view.state.scopes[data], id = hit.doc,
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

ft_hybrid_explanation :: proc(req: ^FT_Hybrid_Request, hit: ^FT_Hybrid_Hit) -> retrieve.Explanation {
	details := fi.Fusion_Hit{
		text_rank = hit.text_rank, vector_rank = hit.vector_rank, text_score = hit.text_score, vector_score = hit.vector_score,
		score = hit.doc.score, ranged = req.vector.range, scorer = fi.scorer_name(req.pipeline.search.execute_options.scorer_kind),
		text = hit.doc.explanation,
	}
	return fi.fusion_explain(&req.fusion, &details)
}
