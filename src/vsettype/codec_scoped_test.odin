package vsettype

import "core:fmt"
import "core:testing"

Saved_Part :: struct {
	scope: Scope,
	data:  []u8,
}

set_scopes :: proc(s: Vset, out: ^[dynamic]Scope) {
	clear(out)
	for i in 0 ..< s.lab.sorted_len {
		append(out, Scope{label = s.lab.sorted[i].label})
	}
	if idx := s.lab.owners; idx != nil {
		for i in 0 ..< idx.slot_cap {
			sl := idx.slots[i]
			if sl.owner == SHARED {
				continue
			}
			for j in 0 ..< sl.scope.part_len {
				append(out, Scope{label = sl.scope.parts[j].label, owner = sl.owner})
			}
		}
	}
}

save_parts :: proc(s: Vset, ctx: ^Save_Context, out: ^[dynamic]Saved_Part) {
	scopes: [dynamic]Scope
	defer delete(scopes)
	set_scopes(s, &scopes)
	object := save_object(ctx, s)
	for sc in scopes {
		plan, ok := scoped_plan(s, sc, object)
		if !ok {
			continue
		}
		buf := make([]u8, plan.size)
		b := Byte_Sink{out = buf}
		scoped_write(s, sc, &plan, Sink{ctx = &b, write = byte_sink_write})
		append(out, Saved_Part{scope = sc, data = buf})
	}
}

saved_destroy :: proc(parts: ^[dynamic]Saved_Part) {
	for p in parts {
		delete(p.data)
	}
	delete(parts^)
}

load_parts :: proc(t: ^testing.T, parts: []Saved_Part, drop: int = -1) -> (s: Vset, err: Decode_Error) {
	ctx: Load_Context
	defer load_context_destroy(&ctx)
	for p, i in parts {
		got, fresh, e := load_part(&ctx, p.data, 0, bytes_of("key"), p.scope, i != drop)
		if e != .None {
			if s != nil {
				destroy(s)
			}
			return nil, e
		}
		if fresh {
			s = got
		}
	}
	if err = load_finish(&ctx); err != .None && s != nil {
		destroy(s)
		s = nil
	}
	return
}

Scoped_World :: struct {
	l:     Owner_Lattice,
	names: [dynamic]string,
	limit: Limits,
}

SCOPED_OWNERS :: [3]Owner{SHARED, 3, 5}

world_init :: proc(w: ^Scoped_World) {
	owner_lattice_init(&w.l, {compartments_label(0), compartments_label(0, 0), compartments_label(0, 1), compartments_label(1, 0), compartments_label(1, 0, 1)})
	for i in 0 ..< 70 {
		append(&w.names, fmt.aprintf("n%d", i))
	}
	w.limit = limits_set(24, 8)
}

world_destroy :: proc(w: ^Scoped_World) {
	limits_restore(w.limit)
	for n in w.names {
		delete(n)
	}
	delete(w.names)
	lattice_destroy(&w.l.lattice)
}

world_writes :: proc(w: ^Scoped_World, s: ^Vset, r: ^Test_Rng, n: int, sc: ^Scratch) {
	x := make([]f32, 4, context.temp_allocator)
	owners := SCOPED_OWNERS
	for _ in 0 ..< n {
		li := test_below(r, w.l.n)
		o := owners[test_below(r, len(owners))]
		a := owner_access(&w.l, li, o)
		random_vector(r, x)
		name := w.names[test_below(r, len(w.names))]
		if s^ == nil {
			req := Add_Request{vector = x}
			s^, _ = create_at(&req, &a)
		}
		switch test_below(r, 8) {
		case 0 ..= 5:
			labelled_add(s^, &a, name, x, sc, .Q8, fmt.tprintf(`{{"a":%d}}`, test_below(r, 3)), test_below(r, 2) == 0)
		case 6:
			remove_at(s^, &a, bytes_of(name), sc)
		case:
			set_attribute_at(s^, &a, bytes_of(name), bytes_of(`{"a":2}`))
		}
		if card(s^) == 0 {
			destroy(s^)
			s^ = nil
		}
	}
	free_all(context.temp_allocator)
}

world_modes :: proc(s: Vset) -> (flat: int, graph: int) {
	scopes: [dynamic]Scope
	defer delete(scopes)
	set_scopes(s, &scopes)
	for x in scopes {
		p := part_at_scope(s, x.label, x.owner)
		switch p.mode {
		case .Flat:
			flat += 1
		case .Graph:
			graph += 1
		case .Pinned:
		}
	}
	return
}
