package vsettype

import "../hnsw"
import "../vmath"

project :: proc "contextless" (x: []f32, input: int, output: int, out: []f32) #no_bounds_check {
	scale := vmath.hadamard_scale(input)
	for j in 0 ..< output {
		acc: f32
		for i in 0 ..< input {
			acc = acc + vmath.hadamard_entry(j, i, scale) * x[i]
		}
		out[j] = acc
	}
}

part_insert_node :: proc(p: ^Partition, slot: u32, ef: int, sc: ^Scratch, cache: ^Distance_Cache = nil) -> Error {
	probe := Cache_Probe{aq = vmath.Arena_Query{arena = &p.arena, query = vmath.query_slot(&p.arena, slot)}, cache = cache}
	query: hnsw.Query_Proc = vmath.arena_query_hook
	batch: hnsw.Batch_Query_Proc = vmath.arena_batch_hook
	ctx: rawptr = &probe.aq
	if cache != nil {
		query = cached_query
		batch = cached_batch
		ctx = &probe
	}
	err := hnsw.insert(&p.graph, &sc.graph, slot, ef, query, ctx, batch)
	if err != .None && !hnsw.is_live(&p.graph, slot) {
		hnsw.release(&p.graph, slot)
		return .Out_Of_Memory
	}
	return .None
}

part_graph_remove :: proc(p: ^Part_Head, slot: u32, sc: ^Scratch) -> Error {
	if p.mode == .Flat {
		return .None
	}
	g := part_graph(p)
	hnsw.remove(g, &sc.graph, slot)
	if hnsw.is_live(g, slot) {
		return .Out_Of_Memory
	}
	return .None
}

Scratch_Guard :: struct {
	local: Scratch,
	sc:    ^Scratch,
}

guard_begin :: proc(g: ^Scratch_Guard, sc: ^Scratch) -> ^Scratch {
	if sc != nil {
		g.sc = sc
		return sc
	}
	scratch_init(&g.local)
	g.sc = &g.local
	return g.sc
}

guard_end :: proc(g: ^Scratch_Guard) {
	if g.sc == &g.local {
		scratch_destroy(&g.local)
	}
}
