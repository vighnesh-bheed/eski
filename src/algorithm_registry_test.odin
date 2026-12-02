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

@(test)
algorithm_registry_end_to_end :: proc(t: ^testing.T) {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	search_definitions_clear()
	registry_test_counts = {}
	{
		c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 65536}
		c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
		defer runtime.heap_free(c.wbuf)
		testing.expect_value(t, set_test_call(&c, cmd_ft_create, []string{"FT.CREATE", "early", "LANGUAGE", "german", "SCHEMA", "t", "TEXT"}), "+OK\r\n")
		testing.expect_value(t, set_test_call(&c, cmd_ft_search, []string{"FT.SEARCH", "early", "haus", "LANGUAGE", "german"}),
			"-SEARCH_OPTION_INVALID LANGUAGE german is not supported\r\n")
		testing.expect_value(t, set_test_call(&c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "early"}), "+OK\r\n")
	}
	if !registry_test_register(t) {
		registry_test_unregister()
		return
	}
	defer registry_test_unregister()
	defer search_definitions_clear()
	defer db_flush_all()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 20}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer runtime.heap_free(c.wbuf)
	unknown := set_test_call(&c, cmd_ft_search, []string{"FT.SEARCH", "none", "x", "SCORER", "NOSUCH"})
	testing.expect(t, strings.has_prefix(unknown, "-"))
	created := set_test_call(&c, cmd_ft_create, []string{
		"FT.CREATE", "reg", "ON", "HASH", "PREFIX", "1", "reg:", "SCHEMA", "t", "TEXT",
		"v", "VECTOR", "testflat", "8", "TYPE", "FLOAT32", "DIM", "2", "DISTANCE_METRIC", "L2", "BLOCK_SIZE", "64",
	})
	testing.expect_value(t, created, "+OK\r\n")
	cosine := set_test_call(&c, cmd_ft_create, []string{
		"FT.CREATE", "reg2", "SCHEMA", "v", "VECTOR", "TESTFLAT", "6", "TYPE", "FLOAT32", "DIM", "2", "DISTANCE_METRIC", "COSINE",
	})
	testing.expect_value(t, cosine, "-SEARCH_PARSE_ARGS Bad arguments for vector similarity TESTFLAT index `DISTANCE_METRIC`: Unknown argument\r\n")
	int8 := set_test_call(&c, cmd_ft_create, []string{
		"FT.CREATE", "reg2", "SCHEMA", "v", "VECTOR", "TESTFLAT", "6", "TYPE", "INT8", "DIM", "2", "DISTANCE_METRIC", "L2",
	})
	testing.expect_value(t, int8, "-SEARCH_PARSE_ARGS Bad arguments for vector similarity TESTFLAT index `TYPE`: Unknown argument\r\n")
	hnsw_only := set_test_call(&c, cmd_ft_create, []string{
		"FT.CREATE", "reg2", "SCHEMA", "v", "VECTOR", "TESTFLAT", "8", "TYPE", "FLOAT32", "DIM", "2", "DISTANCE_METRIC", "L2", "M", "4",
	})
	testing.expect_value(t, hnsw_only, "-SEARCH_PARSE_ARGS Bad arguments for algorithm TESTFLAT: M\r\n")
	one := "\x00\x00\x80?\x00\x00\x00\x00"
	two := "\x00\x00\x00\x00\x00\x00\x80?"
	testing.expect_value(t, set_test_call(&c, cmd_hset, []string{"HSET", "reg:1", "t", "hello hello world", "v", one}), ":2\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_hset, []string{"HSET", "reg:2", "t", "other words", "v", two}), ":2\r\n")
	testing.expect(t, registry_test_counts.sources >= 1 && registry_test_counts.adds >= 2)
	info := set_test_call(&c, cmd_ft_info, []string{"FT.INFO", "reg"})
	registry_test_has(t, info, "+algorithm\r\n+TESTFLAT\r\n")
	knn := set_test_call(&c, cmd_ft_search, []string{"FT.SEARCH", "reg", "*=>[KNN 1 @v $q]", "PARAMS", "2", "q", one, "RETURN", "0", "DIALECT", "2"})
	testing.expect_value(t, knn, "*2\r\n:1\r\n$5\r\nreg:1\r\n")
	testing.expect(t, registry_test_counts.searches >= 1)
	scored := set_test_call(&c, cmd_ft_search, []string{"FT.SEARCH", "reg", "hello", "SCORER", "TESTSCORE", "WITHSCORES", "NOCONTENT"})
	testing.expect_value(t, scored, "*3\r\n:1\r\n$5\r\nreg:1\r\n$2\r\n14\r\n")
	hybrid := set_test_call(&c, cmd_ft_hybrid, []string{
		"FT.HYBRID", "reg", "SEARCH", "hello", "VSIM", "@v", "$q", "COMBINE", "testsum", "0", "PARAMS", "2", "q", one,
	})
	registry_test_has(t, hybrid, "$5\r\nreg:1\r\n$7\r\n__score\r\n$3\r\n110\r\n")
	registry_test_has(t, hybrid, "$5\r\nreg:2\r\n$7\r\n__score\r\n$2\r\n10\r\n")
	explained := set_test_call(&c, cmd_ft_hybrid, []string{
		"FT.HYBRID", "reg", "SEARCH", "hello", "VSIM", "@v", "$q", "COMBINE", "TESTSUM", "0", "EXPLAINSCORE", "PARAMS", "2", "q", one,
	})
	registry_test_has(t, explained, "final score: text 100 + vector 10 = 110")
	registry_test_has(t, explained, "Hybrid score (TESTSUM)")
	refused := set_test_call(&c, cmd_ft_hybrid, []string{
		"FT.HYBRID", "reg", "SEARCH", "hello", "VSIM", "@v", "$q", "COMBINE", "TESTSUM", "2", "CONSTANT", "1", "PARAMS", "2", "q", one,
	})
	testing.expect_value(t, refused, "-SEARCH_PARSE_ARGS CONSTANT: Unknown argument\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "reg"}), "+OK\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_ft_create, []string{"FT.CREATE", "de", "ON", "HASH", "PREFIX", "1", "de:", "LANGUAGE", "german", "SCHEMA", "t", "TEXT"}), "+OK\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_hset, []string{"HSET", "de:1", "t", "hauser"}), ":1\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_hset, []string{"HSET", "de:2", "t", "garten"}), ":1\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_ft_search, []string{"FT.SEARCH", "de", "haus", "LANGUAGE", "german", "NOCONTENT"}), "*2\r\n:1\r\n$4\r\nde:1\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_ft_search, []string{"FT.SEARCH", "de", "haus", "NOCONTENT"}), "*2\r\n:1\r\n$4\r\nde:1\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "de"}), "+OK\r\n")
}
