package vsettype

import "core:fmt"
import lbl "../label"

Lattice :: struct {
	table:  lbl.Table,
	ids:    [8]lbl.Id,
	views:  [8]lbl.Visibility,
	stream: [8]u64,
	n:      int,
}

lattice_init :: proc(l: ^Lattice, labels: []lbl.Label) {
	lbl.table_init(&l.table)
	l.n = len(labels)
	for x, i in labels {
		id, _ := lbl.table_intern(&l.table, x)
		l.ids[i] = id
	}
	for x, i in labels {
		lbl.visibility_build(&l.views[i], &l.table, x)
		l.stream[i] = 0x1234 + u64(i)
	}
}

lattice_destroy :: proc(l: ^Lattice) {
	for i in 0 ..< l.n {
		lbl.visibility_destroy(&l.views[i])
	}
	lbl.table_destroy(&l.table)
}

lattice_access :: proc(l: ^Lattice, i: int) -> Access {
	return Access{label = l.ids[i], visibility = &l.views[i], table = &l.table, stream = &l.stream[i]}
}

compartments_label :: proc(level: int, compartments: ..int) -> lbl.Label {
	x, _ := lbl.label_make(level, ..compartments)
	return x
}

hits_text :: proc(s: Vset, hits: []Hit) -> string {
	b := make([dynamic]u8, context.temp_allocator)
	for h in hits {
		append(&b, ..transmute([]u8)fmt.tprintf("%s/%x ", string(hit_name(s, h)), transmute(u64)h.score))
	}
	return string(b[:])
}

filter_text_accepts :: proc(p: ^Partition, slot: u32) -> bool {
	text, ok := part_element_attribute(p, slot)
	if !ok || len(text) < 7 {
		return false
	}
	return text[5] > '1'
}
