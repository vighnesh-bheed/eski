package ftindex

import "core:math"
import "core:testing"
import "../retrieve"
import "../text"
import "../vmath"

@(test)
registry_builtin_vector_algorithms :: proc(t: ^testing.T) {
	flat, hnsw, svs := vector_algorithm(.Flat), vector_algorithm(.Hnsw), vector_algorithm(.Svs_Vamana)
	testing.expect(t, flat != nil && hnsw != nil && svs != nil)
	if flat == nil || hnsw == nil || svs == nil {
		return
	}
	testing.expect_value(t, u8(Vector_Method.Flat), 0)
	testing.expect_value(t, u8(Vector_Method.Hnsw), 1)
	testing.expect_value(t, u8(Vector_Method.Svs_Vamana), 2)
	testing.expect(t, vector_algorithm_named("flat") == flat && vector_algorithm_named("Hnsw") == hnsw && vector_algorithm_named("svs-vamana") == svs)
	testing.expect(t, vector_algorithm_named("IVF") == nil && vector_algorithm_named("") == nil)
	testing.expect(t, svs.refused && svs.make == nil && svs.elems == {.F32, .F16})
	testing.expect(t, !flat.refused && !hnsw.refused && flat.elems == VECTOR_ELEMS_SEARCH && hnsw.elems == VECTOR_ELEMS_SEARCH)
	testing.expect(t, vector_has({method = .Flat}, .Exhaustive) && !vector_has({method = .Hnsw}, .Exhaustive))
	testing.expect(t, vector_has({method = .Hnsw}, .Graph) && !vector_has({method = .Flat}, .Graph))
	testing.expect(t, vector_query_accepts({method = .Flat}, false, false) && !vector_query_accepts({method = .Flat}, true, false))
	testing.expect(t, !vector_query_accepts({method = .Flat}, false, true) && vector_query_accepts({method = .Hnsw}, true, true))
	testing.expect(t, vector_query_method({method = .Hnsw}) == .Hnsw && vector_query_method({method = .Flat}) == .Flat)
	testing.expect_value(t, vector_name({method = .Svs_Vamana}), "SVS-VAMANA")
	testing.expect_value(t, len(hnsw.described), 3)
	testing.expect_value(t, len(hnsw.saved), 4)
	field := field_default("v", .Vector)
	field.vector = Vector_Options{method = .Svs_Vamana, elem = .F32, metric = .L2, dim = 2}
	_, refused := default_factory(nil, &field, context.allocator)
	testing.expect_value(t, refused, Error.Unsupported)
	field.vector.method = Vector_Method(77)
	_, unknown := default_factory(nil, &field, context.allocator)
	testing.expect_value(t, unknown, Error.Unsupported)
	testing.expect(t, vmath.family_supports(.Search, .U8, .IP) && !vmath.family_supports(.Search, .Bin, .L2))
}

@(test)
registry_builtin_scorers :: proc(t: ^testing.T) {
	names := [9]string{"BM25STD", "BM25", "BM25STD.NORM", "BM25STD.TANH", "TFIDF", "TFIDF.DOCNORM", "DISMAX", "DOCSCORE", "HAMMING"}
	for name, i in names {
		kind, known := scorer_kind(name)
		testing.expect(t, known && u8(kind) == u8(i) && scorer_name(kind) == name)
	}
	kind, known := scorer_kind("")
	testing.expect(t, known && kind == .Bm25std)
	_, known = scorer_kind("bm25std")
	testing.expect(t, !known)
	testing.expect(t, legacy_scorer(.Bm25) && legacy_scorer(.Tfidf) && legacy_scorer(.Tfidf_Docnorm) && !legacy_scorer(.Bm25std))
	testing.expect(t, scorer_needs(.Norm, .Normalised) && !scorer_needs(.Tanh, .Normalised) && scorer_needs(.Hamming, .Payloads))
	testing.expect(t, scorer_custom(.Bm25std) == nil && scorer_name(Scorer_Kind(90)) == "")
	testing.expect_value(t, scorer_normalised_text(.Norm, 0.5, 1, 2), "Final BM25STD.NORM: 0.50 = Original Score: 1.00 / Max Score: 2.00")
}

@(test)
registry_fusion_assigns_first_branch_and_adds_the_rest :: proc(t: ^testing.T) {
	rrf_settings := fusion_default()
	testing.expect(t, rrf_settings.method == fusion_method(.Rrf) && fusion_method_named("rrf") == rrf_settings.method)
	testing.expect(t, fusion_method_named("Linear") == fusion_method(.Linear) && fusion_method_named("MAX") == nil)
	testing.expect(t, fusion_accepts(&rrf_settings, .Constant) && !fusion_accepts(&rrf_settings, .Alpha) && fusion_accepts(&rrf_settings, .Window))
	text_branch := []retrieve.Ranked{{doc = 0, score = 3}, {doc = 1, score = 2}, {doc = 2, score = 1}}
	vector_branch := []retrieve.Ranked{{doc = 1, score = 0.5}, {doc = 3, score = 0.25}, {doc = 4, score = 0.125}}
	branches := [2][]retrieve.Ranked{text_branch, vector_branch}
	fusion := fusion_make(&rrf_settings)
	out := make([dynamic]retrieve.Ranked, context.temp_allocator)
	testing.expect_value(t, retrieve.fuse(&fusion, branches[:], &out), retrieve.Error.None)
	c := f64(60)
	r1, r2, r3 := f64(1), f64(2), f64(3)
	second := 1 / (c + r2)
	second += 1 / (c + r1)
	want := [5]f64{1 / (c + r1), second, 1 / (c + r3), 0 + 1 / (c + r2), 0 + 1 / (c + r3)}
	testing.expect_value(t, len(out), 5)
	for entry, i in out {
		testing.expect(t, entry.doc == u32(i) && entry.score == want[i])
	}
	linear_settings := fusion_default()
	linear_settings.method = fusion_method(.Linear)
	testing.expect_value(t, fusion_check(&linear_settings), "")
	fusion_set(&linear_settings, .Alpha, 2)
	testing.expect_value(t, fusion_check(&linear_settings), "SEARCH_SYNTAX Missing value for BETA")
	fusion_set(&linear_settings, .Beta, -1)
	testing.expect_value(t, fusion_check(&linear_settings), "")
	zero := []retrieve.Ranked{{doc = 0, score = 0}}
	only_vector := [2][]retrieve.Ranked{{}, zero}
	fusion = fusion_make(&linear_settings)
	clear(&out)
	testing.expect_value(t, retrieve.fuse(&fusion, only_vector[:], &out), retrieve.Error.None)
	testing.expect(t, len(out) == 1 && out[0].score == 0 && !math.sign_bit(out[0].score))
	only_text := [2][]retrieve.Ranked{{{doc = 0, score = 0}}, {}}
	linear_settings.weights.alpha = -1
	clear(&out)
	testing.expect_value(t, retrieve.fuse(&fusion, only_text[:], &out), retrieve.Error.None)
	testing.expect(t, len(out) == 1 && math.sign_bit(out[0].score))
	testing.expect_value(t, fusion_merger(&linear_settings), "Hybrid Merger")
}

@(test)
registry_stemmers_cover_english_only :: proc(t: ^testing.T) {
	stemmers: text.Stemmers
	install_stemmers(&stemmers)
	for language in text.Language {
		testing.expect_value(t, stemmers[language] != nil, language == .English)
		testing.expect_value(t, language_supported(language), language == .English)
	}
	testing.expect(t, !stemmer_register(Stemmer_Descriptor{language = .English, stem = stemmers[.English]}))
	testing.expect(t, !stemmer_register(Stemmer_Descriptor{language = .German}))
	testing.expect(t, !stemmer_unregister(.English))
}
