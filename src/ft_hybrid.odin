package main

import "retrieve"
import "core:slice"
import fi "ftindex"

FT_Hybrid_Hit :: struct {
	doc: Search_Row,
	text_rank, vector_rank: int,
	text_score, vector_score: f64,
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
