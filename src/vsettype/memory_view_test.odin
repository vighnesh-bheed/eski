package vsettype

import "../hnsw"
import lbl "../label"

expected_nominal :: proc(n: int) -> int {
	if n <= 0 {
		return 0
	}
	small := max(24, (n + 23) / 16 * 16 - 8)
	if n < 131_072 {
		return small
	}
	need := max(32, (n + 23) / 16 * 16)
	return max(small, (need + 8 + 4095) / 4096 * 4096 - 16)
}

expected_block :: proc(n: int) -> int {
	if n <= 0 {
		return 0
	}
	return expected_nominal(n) + 16
}

expected_aligned :: proc(n: int) -> int {
	if n <= 0 {
		return 0
	}
	return expected_nominal(n) + 32
}

expected_part_bytes :: proc(s: Vset, p: ^Part_Head) -> int {
	vector := s.dim
	ranges := 0
	switch quant(s) {
	case .NOQUANT:
		vector = 4 * s.dim
	case .BIN:
		vector = (s.dim + 63) / 64 * 8
	case .Q8:
		vector = s.dim
		ranges = 4
	}
	scope := 72 + 24 + 56 + 16 + 8 + 4
	set := 616 + 56 + 56
	shared_set := set + 40 + 40
	owned_set := set + 88 + 40 + 24 + 136
	n := 0
	switch {
	case p.kind == .Compact:
		n = owned_set + 232 + scope
	case p.owner != SHARED:
		n = owned_set + 600 + scope
	case:
		n = shared_set + 600 + 16
	}
	for i in 0 ..< p.count {
		e := &p.elements[p.order[i]]
		n += expected_block(int(e.len)) + 40 + int(e.len)
		if e.attr.blob != nil {
			n += expected_block(len(e.attr.blob))
		}
	}
	cap := int(p.arena.cap)
	if cap > 0 {
		arena := (cap * vector + 3) / 4 * 4 + cap * (4 + ranges)
		slots := cap * 2 if cap < 16 else cap + cap / 2 if cap < 64 else cap + cap / 4
		n += expected_aligned(arena) + expected_block(slots * 40) + expected_block(slots * 4)
	}
	if p.kind == .Compact || p.mode == .Flat {
		return n
	}
	g := &(^Partition)(p).graph
	gc := g.cap
	if gc == 0 {
		return n
	}
	width := 2 if gc <= 65_535 else 3 if gc <= 16_777_215 else 4
	levels := 0
	for i in 0 ..< p.count {
		if slot := p.order[i]; !hnsw.is_twin(g, slot) {
			levels += int(g.levels[slot])
		}
	}
	n += expected_aligned(gc * 2 * g.m * width + 8) + expected_block(2 * gc) + expected_block(gc) + expected_block(4 * gc)
	live := levels * (g.m + 1)
	room := max(live + live / 4, gc * (g.m + 1) / 3)
	words := max(256, room + room / 2)
	n += expected_block(words * width + 8)
	if g.twin_link != nil {
		n += expected_block(4 * gc)
	}
	return n
}

expected_memory_of :: proc(v: ^View) -> int {
	if v.size == 0 {
		return 0
	}
	n := 0
	for &vp in v.parts {
		n += expected_part_bytes(v.set, view_head(v, &vp))
	}
	return n
}

History_Run :: struct {
	l:  Owner_Lattice,
	s:  Vset,
	sc: Scratch,
}

history_init :: proc(h: ^History_Run, labels: []lbl.Label) {
	owner_lattice_init(&h.l, labels)
	scratch_init(&h.sc)
}

history_destroy :: proc(h: ^History_Run) {
	if h.s != nil {
		destroy(h.s)
	}
	scratch_destroy(&h.sc)
	lattice_destroy(&h.l.lattice)
}

history_write :: proc(h: ^History_Run, label: int, o: Owner, kind: int, name: string, x: []f32, attr: string) {
	a := owner_access(&h.l, label, o)
	if h.s == nil {
		if kind != 0 {
			return
		}
		req := Add_Request{vector = x}
		h.s, _ = create_at(&req, &a)
	}
	switch kind {
	case 0:
		labelled_add(h.s, &a, name, x, &h.sc, .Q8, attr, attr != "")
	case 1:
		remove_at(h.s, &a, bytes_of(name), &h.sc)
	case 2:
		set_attribute_at(h.s, &a, bytes_of(name), bytes_of(attr))
	case 3:
		remove_owner(h.s, o)
	case 4:
		remove_scope(h.s, a.label, o)
	}
	if card(h.s) == 0 {
		destroy(h.s)
		h.s = nil
	}
}
