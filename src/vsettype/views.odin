package vsettype

import "../hnsw"
import "../vmath"

part_embedding :: proc "contextless" (p: ^Part_Head, slot: u32, out: []f32) -> []f32 {
	values := out[:p.arena.dim]
	vmath.arena_decode(&p.arena, slot, values)
	return values
}

part_link_layers :: proc "contextless" (p: ^Partition, slot: u32) -> int {
	if hnsw.is_twin(&p.graph, slot) {
		return 1
	}
	return hnsw.node_layers(&p.graph, slot)
}

part_layer_links :: proc(p: ^Partition, slot: u32, i: int, buf: ^[dynamic]u32) -> []u32 {
	if hnsw.is_twin(&p.graph, slot) {
		if i != 0 {
			return nil
		}
		resize(buf, 1)
		buf[0] = hnsw.twin_head(&p.graph, slot)
		return buf[:1]
	}
	if resize(buf, p.graph.m0) != nil {
		return nil
	}
	return hnsw.links_top_first(&p.graph, slot, i, buf[:])
}

part_link_score :: proc "contextless" (p: ^Part_Head, a: u32, b: u32) -> f32 {
	return vmath.edge_score(vmath.arena_score(&p.arena, a, b))
}

Lex_Kind :: enum u8 {
	Min,
	Max,
	Inclusive,
	Exclusive,
}

Lex_Bound :: struct {
	kind:  Lex_Kind,
	value: []u8,
}

lex_compare :: proc "contextless" (a: []u8, b: []u8) -> int {
	n := min(len(a), len(b))
	for i in 0 ..< n {
		if a[i] != b[i] {
			return -1 if a[i] < b[i] else 1
		}
	}
	if len(a) == len(b) {
		return 0
	}
	return -1 if len(a) < len(b) else 1
}
