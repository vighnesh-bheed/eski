package vsettype

import "../hnsw"
import "../vfilter"

CHUNK_MAP_FLOOR :: 128 << 10
CHUNK_PAGE :: 4096
CHUNK_SPARE :: 16

Tally :: struct {
	content: int,
	levels:  int,
}

Tally_Mark :: struct {
	tally:   ^Tally,
	slot:    u32,
	heir:    u32,
	content: int,
	levels:  int,
}

chunk_bytes :: proc "contextless" (size: int) -> int {
	if size <= 0 {
		return 0
	}
	n := nominal_bytes(size)
	if size >= CHUNK_MAP_FLOOR {
		need := max(32, (size + NOMINAL_HEADER_BYTES + NOMINAL_ALIGN - 1) &~ (NOMINAL_ALIGN - 1))
		n = max(n, ((need + NOMINAL_HEADER_BYTES + CHUNK_PAGE - 1) &~ (CHUNK_PAGE - 1)) - 2 * NOMINAL_HEADER_BYTES)
	}
	return n
}

block_bytes_of :: #force_inline proc "contextless" (size: int) -> int {
	if size <= 0 {
		return 0
	}
	return chunk_bytes(size) + CHUNK_SPARE
}

element_bytes :: #force_inline proc "contextless" (e: ^Element) -> int {
	return block_bytes_of(int(e.len)) + block_bytes_of(vfilter.attribute_size(e.attr)) + NAME_INDEX_BYTES + int(e.len)
}

part_tally :: #force_inline proc "contextless" (p: ^Part_Head) -> ^Tally {
	switch p.kind {
	case .Core:
		return nil
	case .Block:
		return &(^Part_Block)(p).tally
	case .Compact:
		return &(^Compact_Block)(p).tally
	}
	return nil
}

part_graphed :: #force_inline proc "contextless" (p: ^Part_Head) -> ^hnsw.Index {
	full := part_full(p)
	if full == nil || p.mode == .Flat {
		return nil
	}
	return &full.graph
}

slot_levels :: proc "contextless" (p: ^Part_Head, slot: u32) -> int {
	g := part_graphed(p)
	if g == nil || slot == NIL_SLOT || int(slot) >= g.slots {
		return 0
	}
	if lv := g.levels[slot]; lv <= hnsw.LEVEL_CAP {
		return int(lv)
	}
	return 0
}

slot_heir :: proc "contextless" (p: ^Part_Head, slot: u32) -> u32 {
	g := part_graphed(p)
	if g == nil || g.twin_link == nil || slot == NIL_SLOT || int(slot) >= g.slots || g.levels[slot] > hnsw.LEVEL_CAP {
		return NIL_SLOT
	}
	return g.twin_link[slot]
}

slot_live :: #force_inline proc "contextless" (p: ^Part_Head, slot: u32) -> bool {
	if slot == NIL_SLOT || slot >= p.element_cap {
		return false
	}
	pos := int(p.elements[slot].pos)
	return pos < p.count && p.order[pos] == slot
}

tally_count :: proc "contextless" (p: ^Part_Head) -> (t: Tally) {
	for i in 0 ..< p.count {
		slot := p.order[i]
		t.content += element_bytes(&p.elements[slot])
		t.levels += slot_levels(p, slot)
	}
	return
}

tally_refresh :: proc "contextless" (p: ^Part_Head) {
	if t := part_tally(p); t != nil {
		t^ = tally_count(p)
	}
}

tally_levels_refresh :: proc "contextless" (p: ^Part_Head) {
	if t := part_tally(p); t != nil {
		levels := 0
		for i in 0 ..< p.count {
			levels += slot_levels(p, p.order[i])
		}
		t.levels = levels
	}
}

tally_mark :: proc "contextless" (p: ^Part_Head, slot: u32) -> (m: Tally_Mark) {
	m.tally = part_tally(p)
	m.slot = slot
	m.heir = NIL_SLOT
	if m.tally == nil {
		return
	}
	m.heir = slot_heir(p, slot)
	if slot_live(p, slot) {
		m.content = element_bytes(&p.elements[slot])
	}
	m.levels = slot_levels(p, slot) + slot_levels(p, m.heir)
	return
}

tally_settle :: proc "contextless" (p: ^Part_Head, m: ^Tally_Mark) {
	if m.tally == nil {
		return
	}
	content := 0
	if slot_live(p, m.slot) {
		content = element_bytes(&p.elements[m.slot])
	}
	levels := slot_levels(p, m.slot) + slot_levels(p, m.heir)
	m.tally.content += content - m.content
	m.tally.levels += levels - m.levels
	m.content = content
	m.levels = levels
}

tally_drop :: #force_inline proc "contextless" (p: ^Part_Head, slot: u32) {
	if t := part_tally(p); t != nil {
		t.content -= element_bytes(&p.elements[slot])
		t.levels -= slot_levels(p, slot)
	}
}

part_pool_trim :: proc(p: ^Part_Head) {
	g := part_graphed(p)
	if g == nil || g.upper_len <= hnsw.upper_room(g, 0) {
		return
	}
	levels: int
	if t := part_tally(p); t != nil {
		levels = t.levels
	} else {
		levels = hnsw.upper_lists(g)
	}
	if g.upper_len > hnsw.upper_room(g, levels * (g.m + 1)) {
		hnsw.upper_compact(g)
	}
}
