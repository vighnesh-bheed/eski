package vsettype

import "core:fmt"
import "core:slice"
import "core:testing"
import lbl "../label"

OWNERS_TESTED :: 4

Owned_Copy :: struct {
	name:     string,
	label:    lbl.Id,
	owner:    Owner,
	vector:   []f32,
	attr:     string,
	has_attr: bool,
	born:     int,
}

Owner_Model :: struct {
	copies: [dynamic]Owned_Copy,
	born:   int,
	scheme: ^Scheme,
	quant:  Quant,
	dim:    int,
}

Owner_Run :: struct {
	t:       ^testing.T,
	o:       Owner_Model,
	scheme:  Scheme,
	streams: [dynamic][OWNERS_TESTED]u64,
	s:       Vset,
	sc:      Scratch,
	r:       Test_Rng,
	names:   [dynamic]string,
	view:    [dynamic]int,
	hits:    [dynamic]Hit,
	refs:    [dynamic]Ref,
	links:   Links,
	stats:   Owner_Stats,
}

Owner_Stats :: struct {
	refused:      int,
	refused_own:  int,
	forced:       int,
	checks:       int,
	shadowed:     int,
	graphs:       int,
	own_graphs:   int,
	compact:      int,
	scope_drops:  int,
	owner_drops:  int,
	cross_shadow: int,
}

owner_model_destroy :: proc(m: ^Owner_Model) {
	for c in m.copies {
		delete(c.name)
		delete(c.vector)
		delete(c.attr)
	}
	delete(m.copies)
}

model_rank :: proc(m: ^Owner_Model, id: lbl.Id) -> [3]int {
	l, _ := lbl.table_label(&m.scheme.table, id)
	return {int(l.level), lbl.compartment_count(l), int(l.trust)}
}

model_higher :: proc(m: ^Owner_Model, a: ^Owned_Copy, b: ^Owned_Copy) -> bool {
	ra := model_rank(m, a.label)
	rb := model_rank(m, b.label)
	if ra != rb {
		for i in 0 ..< 3 {
			if ra[i] != rb[i] {
				return ra[i] > rb[i]
			}
		}
	}
	if a.owner != b.owner {
		return a.owner != SHARED
	}
	return a.born < b.born
}

model_exact :: proc(m: ^Owner_Model, name: string, l: lbl.Id, o: Owner) -> int {
	for &c, i in m.copies {
		if c.name == name && c.label == l && c.owner == o {
			return i
		}
	}
	return -1
}

model_sees :: proc(m: ^Owner_Model, reader: int, o: Owner, c: ^Owned_Copy) -> bool {
	return (c.owner == SHARED || c.owner == o) && scheme_sees(m.scheme, reader, c.label)
}

model_visible_other :: proc(m: ^Owner_Model, reader: int, o: Owner, name: string) -> int {
	own := m.scheme.ids[reader]
	if o != SHARED {
		if i := model_exact(m, name, own, SHARED); i >= 0 {
			return i
		}
	}
	best := -1
	for &c, i in m.copies {
		if c.name != name || (c.label == own && c.owner == o) || !model_sees(m, reader, o, &c) {
			continue
		}
		if best < 0 || model_higher(m, &c, &m.copies[best]) {
			best = i
		}
	}
	return best
}

model_resolve :: proc(m: ^Owner_Model, reader: int, o: Owner, name: string) -> int {
	if i := model_exact(m, name, m.scheme.ids[reader], o); i >= 0 {
		return i
	}
	return model_visible_other(m, reader, o, name)
}

model_view :: proc(m: ^Owner_Model, reader: int, o: Owner, out: ^[dynamic]int) {
	clear(out)
	for c, i in m.copies {
		if model_resolve(m, reader, o, c.name) == i {
			append(out, i)
		}
	}
}

model_has_scope :: proc(m: ^Owner_Model, l: lbl.Id, o: Owner) -> bool {
	for c in m.copies {
		if c.label == l && c.owner == o {
			return true
		}
	}
	return false
}

model_scope_card :: proc(m: ^Owner_Model, l: lbl.Id, o: Owner) -> int {
	n := 0
	for c in m.copies {
		if c.label == l && c.owner == o {
			n += 1
		}
	}
	return n
}

model_drop :: proc(m: ^Owner_Model, i: int) {
	c := m.copies[i]
	ordered_remove(&m.copies, i)
	delete(c.name)
	delete(c.vector)
	delete(c.attr)
}

run_access :: proc(run: ^Owner_Run, reader: int, o: Owner, top := false) -> Access {
	a := scheme_access(&run.scheme, reader, top)
	a.owner = o
	if o != SHARED {
		a.stream = &run.streams[reader][int(o)]
	}
	return a
}

pick_owner :: proc(r: ^Test_Rng) -> Owner {
	if test_below(r, 3) == 0 {
		return SHARED
	}
	return Owner(1 + test_below(r, OWNERS_TESTED - 1))
}

expect_refusal :: proc(t: ^testing.T, f: Failure, c: ^Owned_Copy, what: string, name: string) -> bool {
	return testing.expectf(t, f.err == .Name_In_Use && f.label == c.label && f.owner == c.owner, "%s %q should be refused at %d/%d: %v %d/%d", what, name, c.label, c.owner, f.err, f.label, f.owner)
}

owner_op :: proc(run: ^Owner_Run) -> bool {
	t := run.t
	m := &run.o
	r := &run.r
	w := test_below(r, len(run.scheme.ids))
	o := pick_owner(r)
	a := run_access(run, w, o)
	own := run.scheme.ids[w]
	name := run.names[test_below(r, len(run.names))]
	op := test_below(r, 14)
	exact := model_exact(m, name, own, o)
	other := model_visible_other(m, w, o, name)
	x := make([]f32, m.dim, context.temp_allocator)
	random_vector(r, x)
	if test_below(r, 6) == 0 {
		for &v in x {
			v = 0.5
		}
	}
	attr := fmt.tprintf(`{{"a":%d}}`, test_below(r, 5))
	if test_below(r, 7) == 0 {
		attr = ""
	}
	switch {
	case op < 8:
		set_attr := test_below(r, 2) == 0
		if run.s == nil {
			req := Add_Request{name = bytes_of(name), vector = x, quant = m.quant}
			created, f := create_at(&req, &a)
			if !testing.expect_value(t, f.err, Error.None) {
				return false
			}
			run.s = created
		}
		had := model_has_scope(m, own, o)
		ch, f := labelled_add(run.s, &a, name, x, &run.sc, m.quant, attr, set_attr)
		if exact >= 0 {
			c := &m.copies[exact]
			delete(c.vector)
			c.vector = slice.clone(x)
			if set_attr {
				delete(c.attr)
				c.attr = fmt.aprintf("%s", attr)
				c.has_attr = len(attr) > 0
			}
			testing.expectf(t, f.err == .None && !ch.added, "update %q at %d/%d: %v %v", name, own, o, f.err, ch)
		} else if other >= 0 {
			run.stats.refused += 1
			if m.copies[other].owner != SHARED {
				run.stats.refused_own += 1
			}
			expect_refusal(t, f, &m.copies[other], "add", name)
		} else {
			for c in m.copies {
				if c.name == name {
					run.stats.forced += 1
					break
				}
			}
			append(&m.copies, Owned_Copy{name = fmt.aprintf("%s", name), label = own, owner = o, vector = slice.clone(x), attr = fmt.aprintf("%s", attr), has_attr = set_attr, born = m.born})
			m.born += 1
			testing.expectf(t, f.err == .None && ch.added && ch.label_new == !had, "add %q at %d/%d: %v %v", name, own, o, f.err, ch)
		}
	case op < 10 && run.s != nil:
		ch, f := remove_at(run.s, &a, bytes_of(name), &run.sc)
		if exact >= 0 {
			model_drop(m, exact)
			testing.expectf(t, f.err == .None && ch.found && ch.label_gone == !model_has_scope(m, own, o) && ch.emptied == (len(m.copies) == 0), "remove %q at %d/%d: %v %v", name, own, o, f.err, ch)
		} else if other >= 0 {
			expect_refusal(t, f, &m.copies[other], "remove", name)
		} else {
			testing.expectf(t, f.err == .None && !ch.found, "remove %q at %d/%d should miss: %v %v", name, own, o, f.err, ch)
		}
	case op < 11 && run.s != nil:
		ch, f := set_attribute_at(run.s, &a, bytes_of(name), bytes_of(attr))
		if exact >= 0 {
			c := &m.copies[exact]
			delete(c.attr)
			c.attr = fmt.aprintf("%s", attr)
			c.has_attr = len(attr) > 0
			testing.expectf(t, f.err == .None && ch.found, "setattr %q at %d/%d: %v", name, own, o, f.err)
		} else if other >= 0 {
			expect_refusal(t, f, &m.copies[other], "setattr", name)
		} else {
			testing.expectf(t, f.err == .None && !ch.found, "setattr %q at %d/%d should miss", name, own, o)
		}
	case op < 12 && run.s != nil:
		removed, rc := remove_scope(run.s, own, o)
		want := 0
		for i := len(m.copies) - 1; i >= 0; i -= 1 {
			if m.copies[i].label == own && m.copies[i].owner == o {
				model_drop(m, i)
				want += 1
			}
		}
		run.stats.scope_drops += 1
		testing.expectf(t, removed == want && rc.found == (want > 0) && rc.label_gone == (want > 0) && rc.emptied == (len(m.copies) == 0), "remove scope %d/%d: %d %v against %d", own, o, removed, rc, want)
	case op < 13 && run.s != nil && o != SHARED:
		labels := make([dynamic]lbl.Id, context.temp_allocator)
		removed, rc := remove_owner(run.s, o, &labels)
		want := 0
		for i := len(m.copies) - 1; i >= 0; i -= 1 {
			if m.copies[i].owner == o {
				model_drop(m, i)
				want += 1
			}
		}
		run.stats.owner_drops += 1
		testing.expectf(t, removed == want && rc.found == (want > 0) && rc.emptied == (len(m.copies) == 0), "remove owner %d: %d %v against %d", o, removed, rc, want)
		for l in labels {
			testing.expect(t, !has_scope(run.s, l, o))
		}
	case run.s != nil:
		to := test_below(r, len(run.scheme.ids))
		target := run_access(run, to, o)
		gone, fresh, f := relabel_at(run.s, &a, &target, bytes_of(name), &run.sc)
		dest := run.scheme.ids[to]
		if exact >= 0 {
			if blocker := model_exact(m, name, dest, o); blocker >= 0 {
				testing.expectf(t, f.err == .Name_In_Use && f.label == dest && f.owner == o, "relabel %q %d/%d to %d over its own copy: %v", name, own, o, dest, f.err)
			} else {
				had := model_has_scope(m, dest, o)
				c := &m.copies[exact]
				c.label = dest
				c.born = m.born
				m.born += 1
				testing.expectf(t, f.err == .None && gone == !model_has_scope(m, own, o) && fresh == !had, "relabel %q %d/%d to %d: %v %v %v", name, own, o, dest, f.err, gone, fresh)
			}
		} else if other >= 0 {
			expect_refusal(t, f, &m.copies[other], "relabel", name)
		} else {
			testing.expectf(t, f.err == .Element_Not_Found, "relabel %q %d/%d should miss: %v", name, own, o, f.err)
		}
	}
	if run.s != nil && len(m.copies) == 0 {
		testing.expect_value(t, card(run.s), 0)
		destroy(run.s)
		run.s = nil
	}
	return true
}
