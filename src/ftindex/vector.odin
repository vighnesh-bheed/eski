package ftindex

import "base:runtime"
import "core:math"
import "core:slice"
import "../hnsw"
import "../vmath"

Vector_Hit :: struct {
	doc:      u32,
	distance: f64,
}

Vector_Accept :: #type proc(ctx: rawptr, id: u32) -> bool

Hybrid_Policy :: enum u8 {
	Auto,
	Batches,
	Adhoc_Bf,
}

Vector_Stop :: #type proc(ctx: rawptr) -> bool

Vector_Query :: struct {
	blob:       []u8,
	k:          int,
	radius:     f64,
	ef_runtime: int,
	epsilon:    f64,
	policy:     Hybrid_Policy,
	batch_size: int,
	accept:     Vector_Accept,
	accept_ctx: rawptr,
	accepted:   int,
	ids:        []u32,
	restricted: bool,
	planned:    bool,
	screened:   bool,
	stop:       Vector_Stop,
	stop_ctx:   rawptr,
}

filter_set_stop :: proc(ctx: rawptr) -> bool {
	f := (^Filter_Set)(ctx)
	if f.timed_out || execution_timed_out_now(f.opts) {
		f.timed_out = true
	}
	return f.timed_out
}

vector_query_plan :: proc(q: ^Vector_Query) {
	if q.planned {
		return
	}
	q.planned = true
	if q.accept != filter_accept || q.accept_ctx == nil {
		return
	}
	f := (^Filter_Set)(q.accept_ctx)
	if f.opts == nil {
		return
	}
	q.stop, q.stop_ctx = filter_set_stop, f
	q.screened = execution_screened(f.opts)
	if !f.all {
		q.ids = f.docs[:]
		q.restricted = true
	}
}

Vector_Add_Proc :: #type proc(ctx: rawptr, id: u32, blob: []u8) -> Error

Vector_Remove_Proc :: #type proc(ctx: rawptr, id: u32)

Vector_Count_Proc :: #type proc(ctx: rawptr) -> int

Vector_Search_Proc :: #type proc(ctx: rawptr, q: ^Vector_Query, out: ^[dynamic]Vector_Hit) -> Error

Vector_Destroy_Proc :: #type proc(ctx: rawptr)

Vector_Source :: struct {
	ctx:     rawptr,
	add:     Vector_Add_Proc,
	remove:  Vector_Remove_Proc,
	count:   Vector_Count_Proc,
	nearest: Vector_Search_Proc,
	within:  Vector_Search_Proc,
	destroy: Vector_Destroy_Proc,
}

vector_elem_size :: proc "contextless" (elem: vmath.Elem) -> int {
	return vmath.elem_size(elem)
}

hit_before :: proc(a, b: Vector_Hit) -> bool {
	da, db := a.distance, b.distance
	na, nb := da != da, db != db
	if na != nb {
		return nb
	}
	if !na && da != db {
		return da < db
	}
	return a.doc < b.doc
}

sort_hits :: proc(hits: []Vector_Hit) {
	slice.sort_by(hits, hit_before)
}

default_factory :: proc(ctx: rawptr, field: ^Field, allocator: runtime.Allocator) -> (Vector_Source, Error) {
	a := vector_algorithm(field.vector.method)
	if a == nil || a.refused || a.make == nil {
		return {}, .Unsupported
	}
	return a.make(ctx, field, allocator)
}

Hnsw_Source :: struct {
	arena:      vmath.Arena,
	graph:      hnsw.Index,
	scratch:    hnsw.Scratch,
	slot_doc:   [dynamic]u32,
	slot_arena: [dynamic]u32,
	docs:       Id_Map(u32),
	stranded:   int,
	query:      []u8,
	ef_runtime: int,
	epsilon:    f64,
	encoded:    vmath.Query,
	user:       ^Vector_Query,
	allocator:  runtime.Allocator,
}

hnsw_distance :: proc(ctx: rawptr, a, b: u32) -> f32 {
	h := (^Hnsw_Source)(ctx)
	return vmath.arena_distance(&h.arena, h.slot_arena[a], h.slot_arena[b])
}

hnsw_query_distance :: proc(ctx: rawptr, slot: u32) -> f32 {
	h := (^Hnsw_Source)(ctx)
	return vmath.arena_query_distance(&h.arena, h.encoded, h.slot_arena[slot])
}

HNSW_QUERY_BATCH :: 64

HNSW_QUERY_SCRATCH_KEEP :: 8 << 20

hnsw_query_distances :: proc(ctx: rawptr, slots: []u32, out: []f32) {
	h := (^Hnsw_Source)(ctx)
	n := min(len(slots), len(out))
	mapped: [HNSW_QUERY_BATCH]u32 = ---
	for start := 0; start < n; start += HNSW_QUERY_BATCH {
		count := min(HNSW_QUERY_BATCH, n - start)
		for i in 0 ..< count {
			mapped[i] = h.slot_arena[slots[start + i]]
		}
		vmath.arena_query_distances(&h.arena, &h.encoded, mapped[:count], out[start:start + count])
	}
}

@(thread_local)
hnsw_query_scratch: hnsw.Scratch

@(thread_local)
hnsw_query_scratch_ready: bool

@(thread_local)
hnsw_query_scratch_busy: bool

Hnsw_Query_Scratch :: struct {
	scratch: ^hnsw.Scratch,
	local:   hnsw.Scratch,
	shared:  bool,
}

hnsw_query_scratch_take :: proc(q: ^Hnsw_Query_Scratch) {
	if hnsw_query_scratch_busy {
		hnsw.scratch_init(&q.local, context.temp_allocator)
		q.scratch = &q.local
		return
	}
	if !hnsw_query_scratch_ready {
		hnsw.scratch_init(&hnsw_query_scratch, runtime.heap_allocator())
		hnsw_query_scratch_ready = true
	}
	hnsw_query_scratch_busy = true
	q.scratch = &hnsw_query_scratch
	q.shared = true
}

hnsw_query_scratch_give :: proc(q: ^Hnsw_Query_Scratch) {
	if !q.shared {
		hnsw.scratch_destroy(&q.local)
		return
	}
	hnsw_query_scratch_busy = false
	if hnsw.scratch_memory(&hnsw_query_scratch) > HNSW_QUERY_SCRATCH_KEEP {
		hnsw.scratch_destroy(&hnsw_query_scratch)
		hnsw_query_scratch_ready = false
	}
}

hnsw_accept :: proc(ctx: rawptr, slot: u32) -> bool {
	h := (^Hnsw_Source)(ctx)
	q := h.user
	if int(slot) >= len(h.slot_doc) || h.slot_doc[slot] == 0 {
		return false
	}
	return q.accept == nil || q.accept(q.accept_ctx, h.slot_doc[slot])
}

hnsw_source_make :: proc(field: ^Field, allocator: runtime.Allocator) -> (Vector_Source, Error) {
	h, ne := new(Hnsw_Source, allocator)
	if ne != nil {
		return {}, .Out_Of_Memory
	}
	h.allocator = allocator
	v := field.vector
	if vmath.arena_init(&h.arena, v.elem, v.metric, v.dim, allocator, 0, .Search) != nil {
		free(h, allocator)
		return {}, .Invalid_Definition
	}
	p := hnsw.params_default()
	p.m = clamp(v.m if v.m > 0 else HNSW_M_DEFAULT, hnsw.M_MIN, hnsw.M_MAX)
	p.ef_construction = v.ef_construction if v.ef_construction > 0 else HNSW_EF_CONSTRUCTION_DEFAULT
	p.level_law = .Inverse_Log_M
	if hnsw.init(&h.graph, p, hnsw_distance, h, allocator) != .None {
		vmath.arena_destroy(&h.arena)
		free(h, allocator)
		return {}, .Invalid_Definition
	}
	hnsw.scratch_init(&h.scratch, allocator)
	h.slot_doc = make([dynamic]u32, allocator)
	h.slot_arena = make([dynamic]u32, allocator)
	id_map_init(&h.docs, allocator)
	q, qe := vmath.query_alloc(&h.arena, allocator)
	if qe != nil {
		hnsw_source_destroy(h)
		return {}, .Out_Of_Memory
	}
	h.query = q
	h.ef_runtime = v.ef_runtime if v.ef_runtime > 0 else HNSW_EF_RUNTIME_DEFAULT
	h.epsilon = v.epsilon if v.epsilon > 0 else HNSW_EPSILON_DEFAULT
	return Vector_Source {
			ctx = h,
			add = hnsw_source_add,
			remove = hnsw_source_remove,
			count = hnsw_source_count,
			nearest = hnsw_source_nearest,
			within = hnsw_source_within,
			destroy = proc(ctx: rawptr) {
				hnsw_source_destroy((^Hnsw_Source)(ctx))
			},
		},
		.None
}

hnsw_source_destroy :: proc(h: ^Hnsw_Source) {
	a := h.allocator
	hnsw.destroy(&h.graph)
	hnsw.scratch_destroy(&h.scratch)
	vmath.arena_destroy(&h.arena)
	delete(h.slot_doc)
	delete(h.slot_arena)
	id_map_destroy(&h.docs)
	if h.query != nil {
		runtime.mem_free(raw_data(h.query), a)
	}
	free(h, a)
}

hnsw_source_add :: proc(ctx: rawptr, id: u32, blob: []u8) -> Error {
	h := (^Hnsw_Source)(ctx)
	if id == 0 {
		return .Vector_Source
	}
	hnsw_source_remove(ctx, id)
	if !id_map_reserve(&h.docs) {
		return .Out_Of_Memory
	}
	aslot, ae := vmath.arena_insert_blob(&h.arena, blob)
	if ae != nil {
		return .Vector_Source
	}
	slot, re := hnsw.reserve(&h.graph)
	if re != .None {
		vmath.arena_free(&h.arena, aslot)
		return .Out_Of_Memory
	}
	for int(slot) >= len(h.slot_doc) {
		_, de := append(&h.slot_doc, 0)
		_, se := append(&h.slot_arena, vmath.NIL_SLOT)
		if de != nil || se != nil {
			resize(&h.slot_doc, min(len(h.slot_doc), len(h.slot_arena)))
			resize(&h.slot_arena, len(h.slot_doc))
			hnsw.release(&h.graph, slot)
			vmath.arena_free(&h.arena, aslot)
			return .Out_Of_Memory
		}
	}
	h.slot_doc[slot] = id
	h.slot_arena[slot] = aslot
	h.encoded = vmath.Query{data = raw_data(vmath.arena_bytes(&h.arena, aslot)), aux = vmath.arena_aux(&h.arena, aslot)}
	inserted := hnsw.insert(&h.graph, &h.scratch, slot, 0, hnsw_query_distance, h, hnsw_query_distances)
	h.encoded = {}
	if inserted != .None {
		h.slot_doc[slot] = 0
		if hnsw.release(&h.graph, slot) == .None {
			vmath.arena_free(&h.arena, aslot)
			h.slot_arena[slot] = vmath.NIL_SLOT
		} else if !hnsw_unlink(h, slot) {
			h.stranded += 1
		}
		return .Out_Of_Memory
	}
	id_map_set(&h.docs, id, slot)
	return .None
}

hnsw_unlink :: proc(h: ^Hnsw_Source, slot: u32) -> bool {
	if hnsw.remove(&h.graph, &h.scratch, slot) != .None && hnsw.is_live(&h.graph, slot) {
		return false
	}
	vmath.arena_free(&h.arena, h.slot_arena[slot])
	h.slot_arena[slot] = vmath.NIL_SLOT
	return true
}

hnsw_source_remove :: proc(ctx: rawptr, id: u32) {
	h := (^Hnsw_Source)(ctx)
	for i := 0; h.stranded > 0 && i < len(h.slot_doc); i += 1 {
		if h.slot_doc[i] == 0 && h.slot_arena[i] != vmath.NIL_SLOT && hnsw.is_live(&h.graph, u32(i)) {
			if !hnsw_unlink(h, u32(i)) {
				break
			}
			h.stranded -= 1
		}
	}
	slot, had := id_map_get(&h.docs, id)
	if !had {
		return
	}
	id_map_remove(&h.docs, id)
	h.slot_doc[slot] = 0
	if !hnsw_unlink(h, slot) {
		h.stranded += 1
	}
}

hnsw_source_count :: proc(ctx: rawptr) -> int {
	return (^Hnsw_Source)(ctx).docs.count
}

hnsw_encode :: proc(h: ^Hnsw_Source, q: ^Vector_Query) -> bool {
	encoded, ok := vmath.query_encode_blob(&h.arena, q.blob, h.query)
	h.encoded = encoded
	h.user = q
	return ok
}

hnsw_emit :: proc(h: ^Hnsw_Source, found: []hnsw.Candidate, out: ^[dynamic]Vector_Hit, radius := -1.0) -> Error {
	start := len(out)
	for c in found {
		doc := h.slot_doc[c.id]
		if doc == 0 {
			continue
		}
		d := vmath.arena_query_score(&h.arena, h.encoded, h.slot_arena[c.id])
		if radius >= 0 && !(d <= radius) {
			continue
		}
		if _, e := append(out, Vector_Hit{doc = doc, distance = d}); e != nil {
			return .Out_Of_Memory
		}
	}
	sort_hits(out[start:])
	return .None
}

HNSW_EXACT_FACTOR :: 2

hnsw_exact_cheaper :: proc "contextless" (listed, ef, vectors: int) -> bool {
	return f64(listed) * f64(listed) <= HNSW_EXACT_FACTOR * f64(ef) * f64(vectors)
}

hnsw_exact :: proc(h: ^Hnsw_Source, s: ^hnsw.Scratch, q: ^Vector_Query, want: int, out: []hnsw.Candidate) -> (int, hnsw.Error) {
	hnsw.max_heap_clear(&s.results)
	slots: [HNSW_QUERY_BATCH]u32 = ---
	dists: [HNSW_QUERY_BATCH]f32 = ---
	for start := 0; start < len(q.ids); start += HNSW_QUERY_BATCH {
		if q.stop != nil && q.stop(q.stop_ctx) {
			return 0, .None
		}
		count := 0
		for id in q.ids[start:min(start + HNSW_QUERY_BATCH, len(q.ids))] {
			if slot, found := id_map_get(&h.docs, id); found {
				slots[count] = slot
				count += 1
			}
		}
		hnsw_query_distances(h, slots[:count], dists[:count])
		for i in 0 ..< count {
			c := hnsw.Candidate{dists[i], slots[i]}
			if hnsw.max_heap_len(&s.results) >= want && !hnsw.closer(c, hnsw.max_heap_top(&s.results)) {
				continue
			}
			if hnsw_accept(h, c.id) {
				hnsw.push_result(s, c, want)
			}
		}
	}
	n := hnsw.results_take(s, want, out)
	if s.oom {
		s.oom = false
		return n, .Out_Of_Memory
	}
	return n, .None
}

hnsw_restricted :: proc(h: ^Hnsw_Source, s: ^hnsw.Scratch, q: ^Vector_Query, want, ef: int, out: []hnsw.Candidate) -> (int, hnsw.Error) {
	budget := len(q.ids)
	if !hnsw_exact_cheaper(budget, ef, h.docs.count) {
		n, inspected, err := hnsw.search_filtered(&h.graph, s, hnsw_query_distance, h, want, ef, hnsw_accept, h, budget, out, hnsw_query_distances)
		if err != .None || n >= want && inspected < budget {
			return n, err
		}
	}
	return hnsw_exact(h, s, q, want, out)
}

hnsw_source_nearest :: proc(ctx: rawptr, q: ^Vector_Query, out: ^[dynamic]Vector_Hit) -> Error {
	h := (^Hnsw_Source)(ctx)
	if q.k <= 0 || h.docs.count == 0 {
		return .None
	}
	defer h.user = nil
	if !hnsw_encode(h, q) {
		return .Vector_Source
	}
	vector_query_plan(q)
	want := q.k
	if q.accept != nil && q.accepted >= 0 {
		want = min(want, q.accepted)
	}
	want = min(want, h.docs.count)
	if want <= 0 {
		return .None
	}
	candidates := make([]hnsw.Candidate, want, context.temp_allocator)
	held: Hnsw_Query_Scratch
	hnsw_query_scratch_take(&held)
	defer hnsw_query_scratch_give(&held)
	scratch := held.scratch
	ef := max(q.ef_runtime if q.ef_runtime > 0 else h.ef_runtime, want)
	n: int
	err: hnsw.Error
	if q.accept == nil && h.stranded == 0 {
		n, err = hnsw.search(&h.graph, scratch, hnsw_query_distance, h, want, ef, candidates, hnsw_query_distances)
	} else if q.policy == .Adhoc_Bf {
		n, err = hnsw.brute_force(&h.graph, scratch, hnsw_query_distance, h, want, candidates, hnsw_accept, h, hnsw_query_distances)
	} else if q.policy == .Auto && q.restricted {
		n, err = hnsw_restricted(h, scratch, q, want, ef, candidates)
	} else {
		n, _, err = hnsw.search_filtered(&h.graph, scratch, hnsw_query_distance, h, want, ef, hnsw_accept, h, 0, candidates, hnsw_query_distances)
		if err == .None && n < want {
			n, err = hnsw.brute_force(&h.graph, scratch, hnsw_query_distance, h, want, candidates, hnsw_accept, h, hnsw_query_distances)
		}
	}
	if err != .None {
		return .Out_Of_Memory
	}
	return hnsw_emit(h, candidates[:n], out)
}

hnsw_source_within :: proc(ctx: rawptr, q: ^Vector_Query, out: ^[dynamic]Vector_Hit) -> Error {
	h := (^Hnsw_Source)(ctx)
	if h.docs.count == 0 {
		return .None
	}
	defer h.user = nil
	if !hnsw_encode(h, q) {
		return .Vector_Source
	}
	epsilon := q.epsilon if q.epsilon > 0 else h.epsilon
	radius := f32(q.radius)
	if f64(radius) < q.radius {
		radius = math.nextafter_f32(radius, math.inf_f32(1))
	}
	r := hnsw.Range{radius = radius, epsilon = f32(epsilon), inclusive = true}
	found := make([dynamic]hnsw.Candidate, context.temp_allocator)
	held: Hnsw_Query_Scratch
	hnsw_query_scratch_take(&held)
	defer hnsw_query_scratch_give(&held)
	accept: hnsw.Accept_Proc = hnsw_accept if q.accept != nil else nil
	ef := q.ef_runtime if q.ef_runtime > 0 else h.ef_runtime
	_, err := hnsw.search_range(&h.graph, held.scratch, hnsw_query_distance, h, r, max(ef, 1), &found, accept, h, hnsw_query_distances)
	if err != .None {
		return .Out_Of_Memory
	}
	return hnsw_emit(h, found[:], out, q.radius)
}
