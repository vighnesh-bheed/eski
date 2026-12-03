package vsettype

import "core:strconv"
import "core:testing"
import lbl "../label"

Oracle_Copy :: struct {
	name:     string,
	label:    lbl.Id,
	vector:   []f32,
	attr:     string,
	has_attr: bool,
	born:     int,
}

Oracle :: struct {
	copies: [dynamic]Oracle_Copy,
	born:   int,
	scheme: ^Scheme,
	quant:  Quant,
	dim:    int,
}

oracle_destroy :: proc(o: ^Oracle) {
	for c in o.copies {
		delete(c.name)
		delete(c.vector)
		delete(c.attr)
	}
	delete(o.copies)
}

oracle_rank :: proc(o: ^Oracle, id: lbl.Id) -> [2]int {
	l, _ := lbl.table_label(&o.scheme.table, id)
	return {int(l.level), lbl.compartment_count(l)}
}

oracle_higher :: proc(o: ^Oracle, a: ^Oracle_Copy, b: ^Oracle_Copy) -> bool {
	ra := oracle_rank(o, a.label)
	rb := oracle_rank(o, b.label)
	if ra != rb {
		return ra[0] > rb[0] || ra[0] == rb[0] && ra[1] > rb[1]
	}
	return a.born < b.born
}

oracle_exact :: proc(o: ^Oracle, name: string, l: lbl.Id) -> int {
	for &c, i in o.copies {
		if c.name == name && c.label == l {
			return i
		}
	}
	return -1
}

oracle_visible_other :: proc(o: ^Oracle, reader: int, name: string) -> int {
	own := o.scheme.ids[reader]
	best := -1
	for &c, i in o.copies {
		if c.name != name || c.label == own || !scheme_sees(o.scheme, reader, c.label) {
			continue
		}
		if best < 0 || oracle_higher(o, &c, &o.copies[best]) {
			best = i
		}
	}
	return best
}

oracle_resolve :: proc(o: ^Oracle, reader: int, name: string) -> int {
	if i := oracle_exact(o, name, o.scheme.ids[reader]); i >= 0 {
		return i
	}
	return oracle_visible_other(o, reader, name)
}

oracle_view :: proc(o: ^Oracle, reader: int, out: ^[dynamic]int) {
	clear(out)
	for c, i in o.copies {
		if oracle_resolve(o, reader, c.name) == i {
			append(out, i)
		}
	}
}

oracle_has_label :: proc(o: ^Oracle, l: lbl.Id) -> bool {
	for c in o.copies {
		if c.label == l {
			return true
		}
	}
	return false
}

oracle_attr_value :: proc(c: ^Oracle_Copy) -> (int, bool) {
	if !c.has_attr || len(c.attr) < 7 {
		return 0, false
	}
	return strconv.parse_int(c.attr[5:len(c.attr) - 1])
}

oracle_accept :: proc(c: ^Oracle_Copy, filter: int) -> bool {
	if filter == 0 {
		return true
	}
	v, ok := oracle_attr_value(c)
	if !ok {
		return false
	}
	return v > 2 if filter == 1 else v == 1
}

FILTER_TEXTS :: [3]string{"", ".a > 2", ".a == 1"}

Oracle_Run :: struct {
	t:      ^testing.T,
	o:      Oracle,
	scheme: Scheme,
	s:      Vset,
	sc:     Scratch,
	r:      Test_Rng,
	names:  [dynamic]string,
	view:   [dynamic]int,
	hits:   [dynamic]Hit,
	refs:   [dynamic]Ref,
	links:  Links,
	stats:  Oracle_Stats,
}

Oracle_Stats :: struct {
	refused:  int,
	forced:   int,
	checks:   int,
	shadowed: int,
	graphs:   int,
	parts:    int,
}

check_hits_shape :: proc(t: ^testing.T, s: Vset, v: ^View, hits: []Hit, count: int) -> bool {
	ok := len(hits) <= count
	seen := make(map[string]bool, context.temp_allocator)
	for h, i in hits {
		name := string(hit_name(s, h))
		back, found := view_find(v, transmute([]u8)name)
		ok = ok && found && back == hit_ref(h) && !seen[name]
		seen[name] = true
		if i > 0 {
			ok = ok && named_better(Named_Hit{score = hits[i - 1].score, name = hit_name(s, hits[i - 1]), part = hits[i - 1].part, slot = hits[i - 1].slot}, Named_Hit{score = h.score, name = hit_name(s, h), part = h.part, slot = h.slot})
		}
	}
	return testing.expectf(t, ok, "graph search hits are not distinct resolved copies in order")
}
