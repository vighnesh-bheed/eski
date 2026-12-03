package vsettype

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
