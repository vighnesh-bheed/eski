package vsettype

import "core:math"
import "core:slice"
import "../hnsw"
import lbl "../label"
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

View :: struct {
	set:    Vset,
	access: Access,
	parts:  []View_Part,
	size:   int,
	attrs:  int,
	scope:  ^Owner_Scope,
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

view_open :: proc(s: Vset, a: ^Access, sc: ^Scratch) -> (v: View, err: Error) {
	v.set = s
	v.access = a^
	clear(&sc.view_parts)
	clear(&sc.shadows)
	clear(&sc.shadow_slots)
	clear(&sc.shadow_pos)
	if s == nil {
		return v, .None
	}
	if !access_valid(a) {
		return v, .Invalid_Parameter
	}
	if s.lab == nil {
		if s.count > 0 && sees(a, lbl.BOTTOM_ID) {
			if _, e := append(&sc.view_parts, View_Part{part = &s.core}); e != nil {
				return v, .Out_Of_Memory
			}
		}
	} else {
		lab := s.lab
		scope := owner_scope(s, a.owner) if a.owner != SHARED else nil
		v.scope = scope
		if scope != nil {
			compact := 0
			for i in 0 ..< scope.part_len {
				if p := scope.parts[i]; p.kind == .Compact && sees(a, p.label) {
					compact += 1
				}
			}
			if resize(&sc.proxies, compact) != nil {
				return v, .Out_Of_Memory
			}
		}
		for i in 0 ..< lab.sorted_len {
			p := lab.sorted[i]
			if sees(a, p.label) {
				if _, e := append(&sc.view_parts, View_Part{part = p}); e != nil {
					return v, .Out_Of_Memory
				}
			}
		}
		if scope != nil {
			k := 0
			for i in 0 ..< scope.part_len {
				p := scope.parts[i]
				if !sees(a, p.label) {
					continue
				}
				full := part_full(p)
				if full == nil {
					full = &sc.proxies[k]
					k += 1
					proxy_fill(s, full, (^Compact_Block)(p))
				}
				if _, e := append(&sc.view_parts, View_Part{part = full}); e != nil {
					return v, .Out_Of_Memory
				}
			}
		}
		parts := sc.view_parts[:]
		for i in 1 ..< len(parts) {
			x := parts[i]
			j := i
			for j > 0 && view_part_less(a, &x, &parts[j - 1]) {
				parts[j] = parts[j - 1]
				j -= 1
			}
			parts[j] = x
		}
		if len(parts) > 1 && (lab.multi_len > 0 || scope != nil) {
			if err = view_shadows(s, a, sc, scope); err != .None {
				return v, err
			}
		}
	}
	parts := sc.view_parts[:]
	base := 0
	attrs := 0
	for &vp in parts {
		vp.base = base
		vp.size = vp.part.count - len(vp.shadow)
		base += vp.size
		attrs += int(vp.part.attributes)
	}
	for sh in sc.shadows {
		if sh.attr {
			attrs -= 1
		}
	}
	v.parts = parts
	v.size = base
	v.attrs = attrs
	return v, .None
}

view_of :: proc "contextless" (sc: ^Scratch, id: u32) -> i32 {
	if id < OWNER_PART_BASE {
		return sc.part_view[id] if int(id) < len(sc.part_view) else -1
	}
	for ov in sc.own_view {
		if ov.id == id {
			return ov.view
		}
	}
	return -1
}

shadow_copies :: proc(s: Vset, a: ^Access, sc: ^Scratch, own: []Ref, shared: []Ref) -> Error {
	visible := 0
	for r in own {
		if view_of(sc, r.part) >= 0 {
			visible += 1
		}
	}
	for r in shared {
		if view_of(sc, r.part) >= 0 {
			visible += 1
		}
	}
	if visible < 2 {
		return .None
	}
	parts := sc.view_parts[:]
	in_own, best := resolve_scoped(a, s, own, shared)
	for list, side in ([2][]Ref{own, shared}) {
		for r, i in list {
			vi := view_of(sc, r.part)
			if vi < 0 || (i == best && in_own == (side == 0)) {
				continue
			}
			p := parts[vi].part
			el := &p.elements[r.slot]
			if _, err := append(&sc.shadows, Shadow{view = u32(vi), slot = r.slot, pos = el.pos, attr = el.attr.blob != nil}); err != nil {
				return .Out_Of_Memory
			}
		}
	}
	return .None
}

owner_scan_due :: proc "contextless" (s: Vset, scope: ^Owner_Scope) -> bool {
	return scope.seen_shared != s.lab.owners.shared_gen || scope.collide
}

view_shadows :: proc(s: Vset, a: ^Access, sc: ^Scratch, scope: ^Owner_Scope) -> Error {
	lab := s.lab
	parts := sc.view_parts[:]
	if resize(&sc.part_view, int(lab.id_high)) != nil {
		return .Out_Of_Memory
	}
	for &x in sc.part_view {
		x = -1
	}
	clear(&sc.own_view)
	for vp, i in parts {
		if vp.part.owner == SHARED {
			sc.part_view[vp.part.id] = i32(i)
		} else if _, err := append(&sc.own_view, Own_View{id = vp.part.id, view = i32(i)}); err != nil {
			return .Out_Of_Memory
		}
	}
	scan := scope != nil && owner_scan_due(s, scope)
	for m in 0 ..< lab.multi_len {
		c := lab.multis[m]
		e := copies_entries(c)[:c.count]
		if scan {
			if _, mine := rax.find(scope.names, ref_name(s, e[0])); mine {
				continue
			}
		}
		if err := shadow_copies(s, a, sc, nil, e); err != .None {
			return err
		}
	}
	if scope != nil {
		if scan {
			collide := false
			it: rax.Iterator
			rax.start(&it, scope.names)
			defer rax.stop(&it)
			rax.seek(&it, "^")
			for rax.next(&it) {
				one, other: Ref
				own := name_decode(it.data, &one)
				shared := names_lookup(s, rax.key(&it), &other)
				if shared != nil {
					collide = true
				}
				if len(own) + len(shared) < 2 {
					continue
				}
				if err := shadow_copies(s, a, sc, own, shared); err != .None {
					return err
				}
			}
			scope.collide = collide
			scope.seen_shared = lab.owners.shared_gen
		} else {
			for m in 0 ..< scope.multi_len {
				c := scope.multis[m]
				if err := shadow_copies(s, a, sc, copies_entries(c)[:c.count], nil); err != .None {
					return err
				}
			}
		}
	}
	if len(sc.shadows) == 0 {
		return .None
	}
	slice.sort_by(sc.shadows[:], shadow_less)
	n := len(sc.shadows)
	if resize(&sc.shadow_slots, n) != nil || resize(&sc.shadow_pos, n) != nil {
		return .Out_Of_Memory
	}
	for sh, i in sc.shadows {
		sc.shadow_slots[i] = sh.slot
		sc.shadow_pos[i] = sh.pos
	}
	start := 0
	for start < n {
		vi := sc.shadows[start].view
		end := start
		for end < n && sc.shadows[end].view == vi {
			end += 1
		}
		parts[vi].shadow = sc.shadow_slots[start:end]
		pos := sc.shadow_pos[start:end]
		slice.sort(pos)
		parts[vi].pos = pos
		start = end
	}
	return .None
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

view_part_of :: proc "contextless" (v: ^View, id: u32) -> ^View_Part {
	for &vp in v.parts {
		if vp.part.id == id {
			return &vp
		}
	}
	return nil
}

view_find :: proc "contextless" (v: ^View, name: []u8) -> (r: Ref, ok: bool) {
	if v.size == 0 {
		return REF_NONE, false
	}
	one, mine: Ref
	shared := names_lookup(v.set, name, &one)
	own: []Ref
	if v.scope != nil {
		own = tree_lookup(v.scope.names, name, &mine)
	}
	if shared == nil && own == nil {
		return REF_NONE, false
	}
	in_own, i := resolve_scoped(&v.access, v.set, own, shared)
	if i < 0 {
		return REF_NONE, false
	}
	r = own[i] if in_own else shared[i]
	if view_part_of(v, r.part) == nil {
		return REF_NONE, false
	}
	return r, true
}

ref_name :: proc "contextless" (s: Vset, r: Ref) -> []u8 {
	return part_element_name(ref_part(s, r), r.slot)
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
