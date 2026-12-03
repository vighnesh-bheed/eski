package vsettype

import lbl "../label"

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
