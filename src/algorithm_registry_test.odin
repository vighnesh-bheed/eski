package main

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import fi "ftindex"
import "retrieve"

REGISTRY_TEST_VECTOR :: fi.Vector_Method(200)

REGISTRY_TEST_SCORER :: fi.Scorer_Kind(200)

REGISTRY_TEST_FUSION :: fi.Fusion_Kind(200)

Registry_Test_Source :: struct {
	inner:     fi.Vector_Source,
	allocator: runtime.Allocator,
}

Registry_Test_Counts :: struct {
	sources, adds, searches: int,
}

registry_test_counts: Registry_Test_Counts

registry_test_vector_make :: proc(ctx: rawptr, field: ^fi.Field, allocator: runtime.Allocator) -> (fi.Vector_Source, fi.Error) {
	inner, err := fi.flat_source_make(field, allocator)
	if err != .None {
		return {}, err
	}
	w := new(Registry_Test_Source, allocator)
	w.inner, w.allocator = inner, allocator
	registry_test_counts.sources += 1
	return fi.Vector_Source {
			ctx = w,
			add = proc(ctx: rawptr, id: u32, blob: []u8) -> fi.Error {
				w := (^Registry_Test_Source)(ctx)
				registry_test_counts.adds += 1
				return w.inner.add(w.inner.ctx, id, blob)
			},
			remove = proc(ctx: rawptr, id: u32) {
				w := (^Registry_Test_Source)(ctx)
				w.inner.remove(w.inner.ctx, id)
			},
			count = proc(ctx: rawptr) -> int {
				w := (^Registry_Test_Source)(ctx)
				return w.inner.count(w.inner.ctx)
			},
			nearest = proc(ctx: rawptr, q: ^fi.Vector_Query, out: ^[dynamic]fi.Vector_Hit) -> fi.Error {
				w := (^Registry_Test_Source)(ctx)
				registry_test_counts.searches += 1
				return w.inner.nearest(w.inner.ctx, q, out)
			},
			within = proc(ctx: rawptr, q: ^fi.Vector_Query, out: ^[dynamic]fi.Vector_Hit) -> fi.Error {
				w := (^Registry_Test_Source)(ctx)
				registry_test_counts.searches += 1
				return w.inner.within(w.inner.ctx, q, out)
			},
			destroy = proc(ctx: rawptr) {
				w := (^Registry_Test_Source)(ctx)
				w.inner.destroy(w.inner.ctx)
				free(w, w.allocator)
			},
		},
		.None
}

registry_test_scorer_make :: proc(factor: f64, allocator: mem.Allocator) -> retrieve.Scorer {
	return retrieve.Scorer {
		term = proc(ctx: rawptr, leaf: ^retrieve.Leaf, hit: retrieve.Hit, doc: ^retrieve.Document) -> f64 {
			return 7 * f64(hit.frequency)
		},
	}
}

registry_test_contribution :: proc(s: ^fi.Fusion_Settings, branch: int, rank: int, score: f64) -> f64 {
	return 100 if branch == 0 else 10
}

registry_test_explain :: proc(s: ^fi.Fusion_Settings, hit: ^fi.Fusion_Hit) -> retrieve.Explanation {
	return fi.fusion_final(hit, "text 100" if hit.text_rank != 0 else "0", "vector 10" if hit.vector_rank != 0 else "0",
		fi.fusion_explanation("Hybrid score (TESTSUM)"))
}

registry_test_stem :: proc "contextless" (word: []u8, out: []u8) -> (stem: []u8, ok: bool) {
	if len(out) < len(word) {
		return nil, false
	}
	n := copy(out, word)
	if n > 4 && out[n - 2] == 'e' && out[n - 1] == 'r' {
		n -= 2
	}
	return out[:n], true
}

registry_test_register :: proc(t: ^testing.T) -> bool {
	vector_ok := fi.vector_algorithm_register(fi.Vector_Algorithm {
		name = "TESTFLAT",
		id = REGISTRY_TEST_VECTOR,
		params = {.Block_Size},
		elems = {.F32, .F64},
		metrics = {.L2, .IP},
		features = {.Ranges, .Filters, .Exhaustive},
		query = .Flat,
		saved = []fi.Vector_Param{.Block_Size},
		make = registry_test_vector_make,
	})
	scorer_ok := fi.scorer_register(fi.Scorer_Descriptor{name = "TESTSCORE", id = REGISTRY_TEST_SCORER, make = registry_test_scorer_make})
	fusion_ok := fi.fusion_register(fi.Fusion_Method {
		name = "TESTSUM",
		id = REGISTRY_TEST_FUSION,
		contribution = registry_test_contribution,
		explain = registry_test_explain,
		merger = "Test Merger",
	})
	stemmer_ok := fi.stemmer_register(fi.Stemmer_Descriptor{language = .German, stem = registry_test_stem})
	testing.expect(t, vector_ok && scorer_ok && fusion_ok && stemmer_ok)
	return vector_ok && scorer_ok && fusion_ok && stemmer_ok
}

registry_test_unregister :: proc() {
	fi.vector_algorithm_unregister(REGISTRY_TEST_VECTOR)
	fi.scorer_unregister(REGISTRY_TEST_SCORER)
	fi.fusion_unregister(REGISTRY_TEST_FUSION)
	fi.stemmer_unregister(.German)
}

registry_test_has :: proc(t: ^testing.T, reply, part: string, loc := #caller_location) {
	testing.expectf(t, strings.contains(reply, part), "reply %q lacks %q", reply, part, loc = loc)
}

@(test)
algorithm_registry_refuses_duplicates_and_forgets :: proc(t: ^testing.T) {
	testing.expect(t, !fi.vector_algorithm_register(fi.Vector_Algorithm{name = "hnsw", id = REGISTRY_TEST_VECTOR, make = registry_test_vector_make}))
	testing.expect(t, !fi.vector_algorithm_register(fi.Vector_Algorithm{name = "OTHER", id = .Flat, make = registry_test_vector_make}))
	testing.expect(t, !fi.vector_algorithm_register(fi.Vector_Algorithm{name = "OTHER", id = REGISTRY_TEST_VECTOR}))
	testing.expect(t, !fi.scorer_register(fi.Scorer_Descriptor{name = "BM25STD", id = REGISTRY_TEST_SCORER, make = registry_test_scorer_make}))
	testing.expect(t, !fi.fusion_register(fi.Fusion_Method{name = "rrf", id = REGISTRY_TEST_FUSION, contribution = registry_test_contribution, explain = registry_test_explain}))
	testing.expect(t, !fi.stemmer_register(fi.Stemmer_Descriptor{language = .English, stem = registry_test_stem}))
	testing.expect(t, !fi.language_supported(.German) && fi.language_supported(.English))
	if !registry_test_register(t) {
		registry_test_unregister()
		return
	}
	testing.expect(t, fi.vector_algorithm_named("testflat") != nil)
	testing.expect(t, fi.scorer_named("testscore") == nil && fi.scorer_named("TESTSCORE") != nil)
	testing.expect(t, fi.fusion_method_named("TestSum") != nil)
	registry_test_unregister()
	testing.expect(t, fi.vector_algorithm_named("TESTFLAT") == nil)
	testing.expect(t, fi.scorer_named("TESTSCORE") == nil)
	testing.expect(t, fi.fusion_method_named("TESTSUM") == nil)
	testing.expect(t, !fi.language_supported(.German))
	testing.expect(t, fi.vector_algorithm(.Svs_Vamana) != nil && fi.vector_algorithm(.Svs_Vamana).refused)
}
