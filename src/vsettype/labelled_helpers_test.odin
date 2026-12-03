package vsettype

import lbl "../label"

Scheme :: struct {
	table:  lbl.Table,
	ids:    [dynamic]lbl.Id,
	views:  [dynamic]^lbl.Visibility,
	stream: [dynamic]u64,
}

scheme_init :: proc(sc: ^Scheme, r: ^Test_Rng, levels: int, compartments: int, want: int, trusts := 1) {
	lbl.table_init(&sc.table)
	append(&sc.ids, lbl.BOTTOM_ID)
	for tries := 0; len(sc.ids) < want && tries < 1000; tries += 1 {
		l: lbl.Label
		l.level = u8(test_below(r, levels))
		if trusts > 1 {
			l.trust = u8(test_below(r, trusts))
		}
		for c in 0 ..< compartments {
			if test_below(r, 3) == 0 {
				lbl.compartment_add(&l, c)
			}
		}
		id, err := lbl.table_intern(&sc.table, l)
		if err != .None {
			continue
		}
		known := false
		for x in sc.ids {
			known = known || x == id
		}
		if !known {
			append(&sc.ids, id)
		}
	}
	for id in sc.ids {
		v := new(lbl.Visibility)
		l, _ := lbl.table_label(&sc.table, id)
		lbl.visibility_build(v, &sc.table, l)
		append(&sc.views, v)
		append(&sc.stream, stream_seed(id) ~ 0x5A5A)
	}
}

scheme_destroy :: proc(sc: ^Scheme) {
	for v in sc.views {
		lbl.visibility_destroy(v)
		free(v)
	}
	delete(sc.views)
	delete(sc.ids)
	delete(sc.stream)
	lbl.table_destroy(&sc.table)
}

scheme_access :: proc(sc: ^Scheme, i: int, top := false) -> Access {
	return Access{label = sc.ids[i], visibility = sc.views[i], table = &sc.table, stream = &sc.stream[i], top = top}
}

scheme_index :: proc(sc: ^Scheme, id: lbl.Id) -> int {
	for x, i in sc.ids {
		if x == id {
			return i
		}
	}
	return -1
}

scheme_sees :: proc(sc: ^Scheme, reader: int, id: lbl.Id) -> bool {
	return lbl.visible(sc.views[reader], id)
}

Limits :: struct {
	flat:   int,
	shrink: int,
}

limits_set :: proc(flat: int, shrink: int) -> Limits {
	old := Limits{flat = flat_limit, shrink = shrink_limit}
	flat_limit = flat
	shrink_limit = shrink
	return old
}

limits_restore :: proc(old: Limits) {
	flat_limit = old.flat
	shrink_limit = old.shrink
}
