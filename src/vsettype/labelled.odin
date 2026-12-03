package vsettype

import "../hnsw"
import lbl "../label"
import "../rax"
import "../vmath"

NAME_MULTI :: u64(1) << 63
PART_NONE :: max(u32)
NAME_INDEX_BYTES :: 40
SHARED_PART_LIMIT :: u32(lbl.LABEL_LIMIT)

Access :: struct {
	label:      lbl.Id,
	owner:      Owner,
	visibility: ^lbl.Visibility,
	table:      ^lbl.Table,
	stream:     ^u64,
	key:        []u8,
	top:        bool,
}

Seed_Hook :: #type proc(a: ^Access) -> u64

seed_hook: Seed_Hook

Ref :: struct {
	slot: u32,
	part: u32,
}

REF_NONE :: Ref{slot = NIL_SLOT, part = PART_NONE}

Copies :: struct {
	count: u32,
	cap:   u32,
	index: u32,
	spare: u32,
}

Name_Set :: struct {
	multis:    [^]^Copies,
	multi_len: u32,
	multi_cap: u32,
}

Name_Index :: struct {
	tree:   ^rax.Rax,
	set:    ^Name_Set,
	charge: ^Charge,
	gen:    ^u64,
	stale:  ^u64,
}

Change :: struct {
	added:      bool,
	found:      bool,
	dropped:    bool,
	emptied:    bool,
	label_new:  bool,
	label_gone: bool,
}

resolution_compare :: proc "contextless" (a: ^Access, x, y: lbl.Id) -> int {
	if x == y || a.table == nil {
		return 0
	}
	lx, okx := lbl.table_label(a.table, x)
	ly, oky := lbl.table_label(a.table, y)
	if !okx || !oky {
		return 0
	}
	return lbl.resolution_compare(lx, ly)
}

label_order_less :: proc "contextless" (a: ^Access, x, y: lbl.Id) -> bool {
	if r := resolution_compare(a, x, y); r != 0 {
		return r > 0
	}
	if a.table != nil {
		lx, okx := lbl.table_label(a.table, x)
		ly, oky := lbl.table_label(a.table, y)
		if okx && oky {
			for w := lbl.COMPARTMENT_WORDS - 1; w >= 0; w -= 1 {
				if lx.compartments[w] != ly.compartments[w] {
					return lx.compartments[w] > ly.compartments[w]
				}
			}
		}
	}
	return x < y
}

scope_order_less :: proc "contextless" (a: ^Access, x: Scope, y: Scope) -> bool {
	if r := resolution_compare(a, x.label, y.label); r != 0 {
		return r > 0
	}
	if x.owner != y.owner {
		return x.owner != SHARED
	}
	return label_order_less(a, x.label, y.label)
}

sees :: #force_inline proc "contextless" (a: ^Access, l: lbl.Id) -> bool {
	return a.visibility != nil && lbl.visible(a.visibility, l)
}

sees_part :: #force_inline proc "contextless" (a: ^Access, p: ^Part_Head) -> bool {
	return (p.owner == SHARED || p.owner == a.owner) && sees(a, p.label)
}

access_valid :: #force_inline proc "contextless" (a: ^Access) -> bool {
	return a.owner == SHARED || (a.owner != EVERY_OWNER && a.stream != nil)
}

access_stream :: proc(a: ^Access) -> ^u64 {
	if a.stream != nil {
		return a.stream
	}
	if a.owner != SHARED {
		return nil
	}
	return label_stream(a.label)
}

scope_seed :: #force_inline proc "contextless" (l: lbl.Id, o: Owner) -> u64 {
	return mix64(stream_seed(l) ~ (u64(o) * GOLDEN_GAMMA)) | 1
}

draw_seed :: proc(a: ^Access) -> u64 {
	if seed_hook != nil {
		if v := seed_hook(a); v != 0 {
			return v
		}
	}
	return scope_seed(a.label, a.owner)
}

copies_entries :: #force_inline proc "contextless" (c: ^Copies) -> [^]Ref {
	return ([^]Ref)(uintptr(c) + size_of(Copies))
}

copies_bytes :: #force_inline proc "contextless" (cap: u32) -> int {
	return size_of(Copies) + int(cap) * size_of(Ref)
}

name_inline :: #force_inline proc "contextless" (r: Ref) -> rawptr {
	return rawptr(uintptr((u64(r.part) << 32 | u64(r.slot)) + 1))
}

name_multi :: #force_inline proc "contextless" (c: ^Copies) -> rawptr {
	return rawptr(uintptr(u64(uintptr(c)) | NAME_MULTI))
}

name_decode :: proc "contextless" (v: rawptr, one: ^Ref) -> []Ref {
	x := u64(uintptr(v))
	if x & NAME_MULTI != 0 {
		c := (^Copies)(uintptr(x &~ NAME_MULTI))
		return copies_entries(c)[:c.count]
	}
	x -= 1
	one^ = Ref{slot = u32(x), part = u32(x >> 32)}
	return ([^]Ref)(one)[:1]
}

tree_lookup :: proc "contextless" (tree: ^rax.Rax, name: []u8, one: ^Ref) -> []Ref {
	if tree == nil {
		return nil
	}
	v, found := rax.find(tree, name)
	if !found {
		return nil
	}
	return name_decode(v, one)
}

grow_room :: proc "contextless" (cap: u32, need: u32, limit: u32) -> (n: u32, ok: bool) {
	if need > limit {
		return cap, false
	}
	if need <= cap {
		return cap, true
	}
	return min(max(need, cap * 2, 4), limit), true
}

lab_grow :: proc "contextless" (l: ^Ledger, p: rawptr, cap: u32, elem: int, need: u32, limit := max(u32)) -> (q: rawptr, fresh: u32, ok: bool) {
	n, room := grow_room(cap, need, limit)
	if !room {
		return p, cap, false
	}
	if n == cap {
		return p, cap, true
	}
	q = block_resize(l, p, int(cap) * elem, int(n) * elem, 8, false)
	if q == nil {
		return p, cap, false
	}
	return q, n, true
}

charge_grow :: proc "contextless" (c: ^Charge, p: rawptr, cap: u32, elem: int, need: u32, limit := max(u32)) -> (q: rawptr, fresh: u32, ok: bool) {
	n, room := grow_room(cap, need, limit)
	if !room {
		return p, cap, false
	}
	if n == cap {
		return p, cap, true
	}
	q = charge_resize(c, p, int(cap) * elem, int(n) * elem, 8, false)
	if q == nil {
		return p, cap, false
	}
	return q, n, true
}

part_rebind :: proc(p: ^Part_Head, c: ^Charge) {
	alloc := charge_allocator(c)
	p.arena.allocator = alloc
	if full := part_full(p); full != nil {
		full.graph.allocator = alloc
		full.graph.ctx = full
		if full.graph.prefetch != nil {
			hnsw.set_prefetch(&full.graph, vmath.arena_prefetch_hook, &full.arena)
		}
	}
}
