package vsettype

import "../hnsw"
import lbl "../label"
import "../vfilter"
import "../vmath"

NIL_SLOT :: vmath.NIL_SLOT
M_DEFAULT :: hnsw.M_DEFAULT
M_MIN :: 4
M_MAX :: hnsw.M_MAX
EF_DEFAULT :: hnsw.EF_CONSTRUCTION_DEFAULT
EF_MAX :: 1_000_000
SEARCH_EF_DEFAULT :: 100
COUNT_DEFAULT :: 10
FILTER_EF_FACTOR :: 100
DIM_MAX :: vmath.DIM_MAX
SLOT_MAX :: vmath.SLOT_LIMIT
NAME_MAX :: int(max(u32))
PREFETCH_ARENA_BYTES :: 128 << 20

Owner :: distinct u32

SHARED :: Owner(0)
EVERY_OWNER :: Owner(max(u32))

Scope :: struct {
	label: lbl.Id,
	owner: Owner,
}

Element :: struct {
	name: [^]u8,
	len:  u32,
	pos:  u32,
	attr: vfilter.Attribute,
	seq:  u64,
}

Part_Mode :: enum u8 {
	Pinned,
	Flat,
	Graph,
}

Part_Kind :: enum u8 {
	Core,
	Block,
	Compact,
}

Part_Head :: struct {
	arena:       vmath.Arena,
	elements:    [^]Element,
	order:       [^]u32,
	element_cap: u32,
	order_cap:   u32,
	count:       int,
	attributes:  u32,
	id:          u32,
	label:       lbl.Id,
	mode:        Part_Mode,
	kind:        Part_Kind,
	owner:       Owner,
}

Partition :: struct {
	using head: Part_Head,
	graph:      hnsw.Index,
}

Quant :: enum u8 {
	Q8,
	NOQUANT,
	BIN,
}

INFO_FIELDS :: [9]string{"quant-type", "hnsw-m", "vector-dim", "projection-input-dim", "size", "max-level", "attributes-count", "vset-uid", "hnsw-max-node-uid"}

quant_elem :: #force_inline proc "contextless" (q: Quant) -> vmath.Elem {
	switch q {
	case .Q8:
		return .Int8
	case .NOQUANT:
		return .F32
	case .BIN:
		return .Bin
	}
	return .Int8
}

elem_quant :: #force_inline proc "contextless" (e: vmath.Elem) -> Quant {
	#partial switch e {
	case .F32:
		return .NOQUANT
	case .Bin:
		return .BIN
	}
	return .Q8
}

part_full :: #force_inline proc "contextless" (p: ^Part_Head) -> ^Partition {
	if p == nil || p.kind == .Compact {
		return nil
	}
	return (^Partition)(p)
}

part_graph :: #force_inline proc "contextless" (p: ^Part_Head) -> ^hnsw.Index {
	return &(^Partition)(p).graph
}

graph_distance :: proc(ctx: rawptr, a, b: u32) -> f32 {
	p := (^Part_Head)(ctx)
	return vmath.arena_distance(&p.arena, a, b)
}

graph_params :: proc "contextless" (m: int, seed: u64) -> hnsw.Params {
	gp := hnsw.params_default()
	gp.m = m
	gp.ef_construction = EF_DEFAULT
	gp.seed = seed
	return gp
}

part_block_bytes :: proc "contextless" (p: ^Part_Head) -> int {
	n := usable_size(p.elements) + usable_size(p.order) + usable_size(p.arena.block)
	if full := part_full(p); full != nil {
		g := &full.graph
		n += usable_size(g.links0) + usable_size(g.degree0) + usable_size(g.levels) + usable_size(g.upper_at)
		n += usable_size(g.upper) + usable_size(g.twin_link)
	}
	for i in 0 ..< p.count {
		e := &p.elements[p.order[i]]
		n += usable_size(e.name) + usable_size(raw_data(e.attr.blob))
	}
	return n
}

quant_name :: proc "contextless" (q: Quant) -> string {
	return vmath.elem_name(quant_elem(q))
}

part_element_name :: #force_inline proc "contextless" (p: ^Part_Head, slot: u32) -> []u8 {
	e := &p.elements[slot]
	return e.name[:e.len]
}

part_element_attribute :: proc "contextless" (p: ^Part_Head, slot: u32) -> (text: string, ok: bool) {
	e := &p.elements[slot]
	if e.attr.blob == nil {
		return "", false
	}
	return vfilter.attribute_text(e.attr), true
}

grow_capacity :: #force_inline proc "contextless" (cap: int) -> int {
	if cap < 16 {
		return max(1, cap * 2)
	}
	if cap < 64 {
		return cap + cap / 2
	}
	return cap + cap / 4
}

part_refresh_prefetch :: proc(p: ^Partition) {
	if p.graph.prefetch == nil && p.mode != .Flat && vmath.arena_footprint(&p.arena) >= PREFETCH_ARENA_BYTES {
		hnsw.set_prefetch(&p.graph, vmath.arena_prefetch_hook, &p.arena)
	}
}

order_append :: #force_inline proc "contextless" (p: ^Part_Head, slot: u32) {
	p.elements[slot].pos = u32(p.count)
	p.order[p.count] = slot
	p.count += 1
}

order_remove :: #force_inline proc "contextless" (p: ^Part_Head, slot: u32) {
	pos := p.elements[slot].pos
	last := p.order[p.count - 1]
	p.order[pos] = last
	p.elements[last].pos = pos
	p.count -= 1
}
