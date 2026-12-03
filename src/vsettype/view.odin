package vsettype

import "core:math"
import "../hnsw"
import "../rax"
import "../vmath"

NOMINAL_MIN_BYTES :: 24
NOMINAL_HEADER_BYTES :: 8
NOMINAL_ALIGN :: 16

View_Part :: struct {
	part:   ^Partition,
	shadow: []u32,
	pos:    []u32,
	base:   int,
	size:   int,
}

Own_View :: struct {
	id:   u32,
	view: i32,
}

Shadow :: struct {
	view: u32,
	slot: u32,
	pos:  u32,
	attr: bool,
}

Named_Hit :: struct {
	score: f64,
	name:  []u8,
	seq:   u64,
	slot:  u32,
	part:  u32,
}

Links :: struct {
	refs: [dynamic]Ref,
	ends: [dynamic]int,
}

links_destroy :: proc(l: ^Links) {
	delete(l.refs)
	delete(l.ends)
	l^ = {}
}

shadow_less :: proc(a, b: Shadow) -> bool {
	if a.view != b.view {
		return a.view < b.view
	}
	return a.slot < b.slot
}

view_part_less :: #force_inline proc "contextless" (a: ^Access, x: ^View_Part, y: ^View_Part) -> bool {
	return scope_order_less(a, Scope{label = x.part.label, owner = x.part.owner}, Scope{label = y.part.label, owner = y.part.owner})
}

slot_shadowed :: proc "contextless" (shadow: []u32, slot: u32) -> bool {
	lo, hi := 0, len(shadow)
	for lo < hi {
		mid := (lo + hi) / 2
		if shadow[mid] < slot {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo < len(shadow) && shadow[lo] == slot
}

hit_ref :: #force_inline proc "contextless" (h: Hit) -> Ref {
	return Ref{slot = h.slot, part = h.part}
}

named_better :: proc(a, b: Named_Hit) -> bool {
	an := math.is_nan(a.score)
	bn := math.is_nan(b.score)
	if an != bn {
		return bn
	}
	if !an && a.score != b.score {
		return a.score > b.score
	}
	if c := lex_compare(a.name, b.name); c != 0 {
		return c < 0
	}
	if a.part != b.part {
		return a.part < b.part
	}
	return a.slot < b.slot
}

named_worse :: #force_inline proc(a, b: Named_Hit) -> bool {
	return named_better(b, a)
}

named_push_bounded :: proc(h: ^[dynamic]Named_Hit, x: Named_Hit, k: int) {
	if len(h) < k {
		append(h, x)
		i := len(h) - 1
		for i > 0 {
			parent := (i - 1) / 2
			if !named_worse(h[i], h[parent]) {
				break
			}
			h[i], h[parent] = h[parent], h[i]
			i = parent
		}
		return
	}
	if !named_better(x, h[0]) {
		return
	}
	h[0] = x
	n := len(h)
	i := 0
	for {
		l := 2 * i + 1
		if l >= n {
			break
		}
		w := l
		if l + 1 < n && named_worse(h[l + 1], h[l]) {
			w = l + 1
		}
		if !named_worse(h[w], h[i]) {
			break
		}
		h[i], h[w] = h[w], h[i]
		i = w
	}
}

named_hit :: #force_inline proc "contextless" (p: ^Part_Head, score: f64, slot: u32) -> Named_Hit {
	e := &p.elements[slot]
	return Named_Hit{score = score, name = e.name[:e.len], seq = e.seq, slot = slot, part = p.id}
}

view_accept_hook :: proc(ctx: rawptr, slot: u32) -> bool {
	c := (^Accept_Context)(ctx)
	if len(c.shadow) > 0 && slot_shadowed(c.shadow, slot) {
		return false
	}
	if c.filter != nil {
		return filter_accept(c.filter, &c.part.elements[slot].attr)
	}
	return true
}

named_scan :: proc(p: ^Part_Head, q: vmath.Query, k: int, accept: ^Accept_Context, sc: ^Scratch) -> Failure {
	heap := &sc.named_heap
	clear(heap)
	if reserve(heap, k) != nil {
		return failure(.Out_Of_Memory)
	}
	for i in 0 ..< p.count {
		slot := p.order[i]
		if accept != nil && !view_accept_hook(accept, slot) {
			continue
		}
		named_push_bounded(heap, named_hit(p, vmath.arena_query_score(&p.arena, q, slot), slot), k)
	}
	if reserve(&sc.named, len(sc.named) + len(heap)) != nil {
		return failure(.Out_Of_Memory)
	}
	append(&sc.named, ..heap[:])
	clear(heap)
	return {}
}

range_seek :: proc "contextless" (it: ^rax.Iterator, start: Lex_Bound) {
	switch start.kind {
	case .Min, .Max:
		rax.seek(it, "^")
	case .Inclusive:
		rax.seek(it, ">=", start.value)
	case .Exclusive:
		rax.seek(it, ">", start.value)
	}
}

range_past :: proc "contextless" (key: []u8, end: Lex_Bound) -> bool {
	#partial switch end.kind {
	case .Inclusive:
		return lex_compare(key, end.value) > 0
	case .Exclusive:
		return lex_compare(key, end.value) >= 0
	}
	return false
}

shuffle_refs :: proc "contextless" (st: ^u64, refs: []Ref) {
	for i := len(refs) - 1; i > 0; i -= 1 {
		j := int(stream_below(st, u64(i + 1)))
		refs[i], refs[j] = refs[j], refs[i]
	}
}

part_layer_list :: proc(p: ^Partition, slot: u32, layer: int, layers: int, out: ^[dynamic]u32, buf: ^[dynamic]u32) {
	clear(out)
	g := &p.graph
	if layer != layers - 1 {
		append(out, ..part_layer_links(p, slot, layer, buf))
		return
	}
	limit := max(g.m0, 1)
	base := slot
	if hnsw.is_twin(g, slot) {
		base = hnsw.twin_head(g, slot)
		append(out, base)
	}
	links := part_layer_links(p, base, part_link_layers(p, base) - 1, buf)
	for other in links {
		if len(out) >= limit {
			return
		}
		if other != slot {
			append(out, other)
		}
		for t := hnsw.next_twin(g, other); t != hnsw.NONE && len(out) < limit; t = hnsw.next_twin(g, t) {
			if t != slot {
				append(out, t)
			}
		}
	}
	for t := hnsw.next_twin(g, base); t != hnsw.NONE && len(out) < limit; t = hnsw.next_twin(g, t) {
		if t != slot {
			append(out, t)
		}
	}
}

nominal_bytes :: #force_inline proc "contextless" (size: int) -> int {
	if size <= 0 {
		return 0
	}
	return max(NOMINAL_MIN_BYTES, (size + NOMINAL_HEADER_BYTES + NOMINAL_ALIGN - 1) &~ (NOMINAL_ALIGN - 1) - NOMINAL_HEADER_BYTES)
}

view_proxy_index :: proc "contextless" (sc: ^Scratch, p: ^Partition) -> int {
	if len(sc.proxies) == 0 {
		return -1
	}
	lo := uintptr(raw_data(sc.proxies))
	hi := lo + uintptr(len(sc.proxies) * size_of(Partition))
	at := uintptr(p)
	if at < lo || at >= hi {
		return -1
	}
	return int((at - lo) / size_of(Partition))
}
