package ftindex

import "core:slice"
import "core:testing"
import "../hnsw"
import "../vmath"

POLICY_DOCS :: 3000
POLICY_DIM :: 8
POLICY_CLUSTERS :: 16
POLICY_K :: 10

@(thread_local, private = "file")
policy_kernel: vmath.Distance_Proc

@(thread_local, private = "file")
policy_batch: vmath.Batch_Proc

@(thread_local, private = "file")
policy_distances: int

@(private = "file")
policy_counted :: proc "contextless" (a: [^]u8, aux_a: f32, b: [^]u8, aux_b: f32, dim: int) -> f32 {
	policy_distances += 1
	return policy_kernel(a, aux_a, b, aux_b, dim)
}

@(private = "file")
policy_counted_batch :: proc "contextless" (a: ^vmath.Arena, q: ^vmath.Query, slots: []u32, out: []f32) {
	policy_distances += min(len(slots), len(out))
	policy_batch(a, q, slots, out)
}

@(private = "file")
Policy_Filter :: struct {
	docs:   []u32,
	all:    bool,
	checks: int,
}

@(private = "file")
policy_accept :: proc(ctx: rawptr, id: u32) -> bool {
	f := (^Policy_Filter)(ctx)
	f.checks += 1
	if f.all {
		return true
	}
	_, found := slice.binary_search(f.docs, id)
	return found
}

@(private = "file")
policy_stop :: proc(ctx: rawptr) -> bool {
	return true
}

@(private = "file")
Policy_Data :: struct {
	vectors: [POLICY_DOCS][POLICY_DIM]f32,
	cluster: [POLICY_DOCS]int,
	centers: [POLICY_CLUSTERS][POLICY_DIM]f32,
	r:       Rng,
}

@(private = "file")
policy_point :: proc(d: ^Policy_Data, c: int) -> (v: [POLICY_DIM]f32) {
	for j in 0 ..< POLICY_DIM {
		v[j] = d.centers[c][j] + f32(rng_below(&d.r, 2001) - 1000) / 1000
	}
	return
}

@(private = "file")
policy_data :: proc() -> ^Policy_Data {
	d := new(Policy_Data)
	d.r = Rng{0x417}
	for &c in d.centers {
		for &x in c {
			x = f32(rng_below(&d.r, 8001) - 4000) / 1000
		}
	}
	for i in 0 ..< POLICY_DOCS {
		d.cluster[i] = rng_below(&d.r, POLICY_CLUSTERS)
		d.vectors[i] = policy_point(d, d.cluster[i])
	}
	return d
}

@(private = "file")
policy_source :: proc(t: ^testing.T, d: ^Policy_Data, multi: bool) -> (src: Vector_Source, h: ^Hnsw_Source) {
	field := Field{name = "v", source = "v", kind = .Vector, weight = 1, vector = {method = .Hnsw, elem = .F32, metric = .L2, dim = POLICY_DIM}}
	err: Error
	if multi {
		src, err = multi_vector_factory(nil, &field, context.allocator)
	} else {
		src, err = default_factory(nil, &field, context.allocator)
	}
	testing.expect_value(t, err, Error.None)
	for &v, i in d.vectors {
		testing.expect_value(t, src.add(src.ctx, u32(i + 1), ([^]u8)(&v)[:size_of(v)]), Error.None)
	}
	h = (^Hnsw_Source)((^Multi_Vector_Source)(src.ctx).source.ctx) if multi else (^Hnsw_Source)(src.ctx)
	policy_kernel, policy_batch = h.arena.distance, h.arena.batch
	h.arena.distance, h.arena.batch = policy_counted, policy_counted_batch
	return
}

@(private = "file")
policy_query :: proc(v: ^[POLICY_DIM]f32, f: ^Policy_Filter, policy: Hybrid_Policy) -> Vector_Query {
	q := Vector_Query{blob = ([^]u8)(v)[:size_of(v^)], k = POLICY_K, policy = policy, accept = policy_accept, accept_ctx = f, accepted = -1, planned = true}
	if !f.all {
		q.ids, q.restricted, q.accepted = f.docs, true, len(f.docs)
	}
	return q
}

@(private = "file")
policy_nearest :: proc(t: ^testing.T, src: Vector_Source, v: ^[POLICY_DIM]f32, f: ^Policy_Filter, policy: Hybrid_Policy, stop: Vector_Stop = nil) -> (docs: []u32, distances: int) {
	q := policy_query(v, f, policy)
	q.stop = stop
	hits := make([dynamic]Vector_Hit, context.temp_allocator)
	f.checks = 0
	policy_distances = 0
	testing.expect_value(t, src.nearest(src.ctx, &q, &hits), Error.None)
	distances = policy_distances - len(hits)
	docs = make([]u32, len(hits), context.temp_allocator)
	for hit, i in hits {
		docs[i] = hit.doc
	}
	slice.sort(docs)
	return
}

@(private = "file")
policy_exact :: proc(h: ^Hnsw_Source, v: ^[POLICY_DIM]f32, f: ^Policy_Filter) -> []u32 {
	encoded, _ := vmath.query_encode_blob(&h.arena, ([^]u8)(v)[:size_of(v^)], h.query)
	found := make([dynamic]hnsw.Candidate, context.temp_allocator)
	for doc, slot in h.slot_doc {
		if doc != 0 && (f.all || slice.contains(f.docs, doc)) {
			a := h.slot_arena[slot]
			append(&found, hnsw.Candidate{policy_kernel(encoded.data, encoded.aux, raw_data(vmath.arena_bytes(&h.arena, a)), vmath.arena_aux(&h.arena, a), POLICY_DIM), u32(slot)})
		}
	}
	slice.sort_by(found[:], hnsw.candidate_less)
	docs := make([]u32, min(POLICY_K, len(found)), context.temp_allocator)
	for &doc, i in docs {
		doc = h.slot_doc[found[i].id]
	}
	slice.sort(docs)
	return docs
}

@(private = "file")
policy_walk_then_scan :: proc(h: ^Hnsw_Source, v: ^[POLICY_DIM]f32, f: ^Policy_Filter) -> []u32 {
	q := policy_query(v, f, .Batches)
	hnsw_encode(h, &q)
	defer h.user = nil
	want := min(POLICY_K, h.docs.count)
	if !f.all {
		want = min(want, len(f.docs))
	}
	s: hnsw.Scratch
	hnsw.scratch_init(&s, context.allocator)
	defer hnsw.scratch_destroy(&s)
	out := make([]hnsw.Candidate, want, context.temp_allocator)
	n, _, _ := hnsw.search_filtered(&h.graph, &s, hnsw_query_distance, h, want, max(h.ef_runtime, want), hnsw_accept, h, 0, out, hnsw_query_distances)
	if n < want {
		n, _ = hnsw.brute_force(&h.graph, &s, hnsw_query_distance, h, want, out, hnsw_accept, h, hnsw_query_distances)
	}
	docs := make([]u32, n, context.temp_allocator)
	for &doc, i in docs {
		doc = h.slot_doc[out[i].id]
	}
	slice.sort(docs)
	return docs
}

@(private = "file")
policy_overlap :: proc(a, b: []u32) -> int {
	n := 0
	for x in a {
		if slice.contains(b, x) {
			n += 1
		}
	}
	return n
}

@(test)
hnsw_auto_policy_answers_a_selective_filter_by_an_exact_pass :: proc(t: ^testing.T) {
	d := policy_data()
	defer free(d)
	docs := make([dynamic]u32)
	defer delete(docs)
	for doc in 1 ..= u32(POLICY_DOCS) {
		if doc % 199 == 3 {
			append(&docs, doc)
		}
	}
	for multi in ([]bool{false, true}) {
		src, h := policy_source(t, d, multi)
		defer src.destroy(src.ctx)
		for round in 0 ..< 30 {
			v := policy_point(d, round % POLICY_CLUSTERS)
			f := Policy_Filter{docs = docs[:]}
			exact := policy_exact(h, &v, &f)
			got, distances := policy_nearest(t, src, &v, &f, .Auto)
			testing.expectf(t, slice.equal(got, exact), "multi %v round %d: %v, exact %v", multi, round, got, exact)
			testing.expectf(t, distances == len(docs), "multi %v round %d: %d distances for %d listed documents", multi, round, distances, len(docs))
			testing.expectf(t, f.checks <= len(docs), "multi %v round %d: %d filter checks for %d listed documents", multi, round, f.checks, len(docs))
			_, walked := policy_nearest(t, src, &v, &f, .Batches)
			testing.expectf(t, walked > distances, "multi %v round %d: the explicit graph walk took %d distances", multi, round, walked)
			free_all(context.temp_allocator)
		}
		v := d.vectors[0]
		f := Policy_Filter{docs = docs[:]}
		stopped, _ := policy_nearest(t, src, &v, &f, .Auto, policy_stop)
		testing.expectf(t, len(stopped) == 0, "multi %v: a stopped query kept %d hits", multi, len(stopped))
		free_all(context.temp_allocator)
	}
}

@(test)
hnsw_auto_policy_bounds_the_walk_for_a_filter_far_from_the_query :: proc(t: ^testing.T) {
	d := policy_data()
	defer free(d)
	src, h := policy_source(t, d, false)
	defer src.destroy(src.ctx)
	docs := make([dynamic]u32)
	defer delete(docs)
	Far :: struct {
		gap:     f32,
		cluster: int,
	}
	for round in 0 ..< 32 {
		near := round % POLICY_CLUSTERS
		order: [POLICY_CLUSTERS]Far
		for c in 0 ..< POLICY_CLUSTERS {
			for j in 0 ..< POLICY_DIM {
				x := d.centers[c][j] - d.centers[near][j]
				order[c].gap += x * x
			}
			order[c].cluster = c
		}
		slice.sort_by(order[:], proc(a, b: Far) -> bool {
			return a.gap > b.gap
		})
		clear(&docs)
		for c, i in d.cluster {
			if c == order[0].cluster || c == order[1].cluster || c == order[2].cluster {
				append(&docs, u32(i + 1))
			}
		}
		v := policy_point(d, near)
		f := Policy_Filter{docs = docs[:]}
		exact := policy_exact(h, &v, &f)
		got, distances := policy_nearest(t, src, &v, &f, .Auto)
		checks := f.checks
		_, walked := policy_nearest(t, src, &v, &f, .Batches)
		testing.expectf(t, slice.equal(got, exact), "round %d: %v, exact %v", round, got, exact)
		testing.expectf(t, checks <= 2 * len(docs), "round %d: %d filter checks for %d listed documents", round, checks, len(docs))
		testing.expectf(t, distances <= 3 * len(docs), "round %d: %d distances for %d listed documents, the explicit graph walk took %d", round, distances, len(docs), walked)
		free_all(context.temp_allocator)
	}
}

@(test)
hnsw_auto_policy_never_answers_worse_than_the_graph_walk :: proc(t: ^testing.T) {
	d := policy_data()
	defer free(d)
	src, h := policy_source(t, d, false)
	defer src.destroy(src.ctx)
	docs := make([dynamic]u32)
	defer delete(docs)
	r := Rng{0xF100}
	for share in ([]int{0, 100, 10, 2}) {
		clear(&docs)
		for doc in 1 ..= u32(POLICY_DOCS) {
			if share > 0 && rng_below(&r, share) == 0 {
				append(&docs, doc)
			}
		}
		found, total := 0, 0
		for round in 0 ..< 30 {
			v := policy_point(d, rng_below(&r, POLICY_CLUSTERS))
			f := Policy_Filter{docs = docs[:], all = share == 0}
			exact := policy_exact(h, &v, &f)
			auto, _ := policy_nearest(t, src, &v, &f, .Auto)
			batches, _ := policy_nearest(t, src, &v, &f, .Batches)
			adhoc, _ := policy_nearest(t, src, &v, &f, .Adhoc_Bf)
			old := policy_walk_then_scan(h, &v, &f)
			testing.expectf(t, slice.equal(batches, old), "share %d round %d: BATCHES %v, the graph walk %v", share, round, batches, old)
			testing.expectf(t, slice.equal(adhoc, exact), "share %d round %d: ADHOC_BF %v, exact %v", share, round, adhoc, exact)
			testing.expectf(t, slice.equal(auto, batches) || slice.equal(auto, exact), "share %d round %d: automatic %v, graph walk %v, exact %v", share, round, auto, batches, exact)
			if share == 0 {
				testing.expectf(t, slice.equal(auto, batches), "round %d: an unfiltered query left the graph walk", round)
			}
			found += policy_overlap(auto, exact)
			total += len(exact)
			free_all(context.temp_allocator)
		}
		testing.expectf(t, f64(found) >= 0.95 * f64(total), "share %d: recall %d of %d", share, found, total)
	}
}
