package vsettype

import "../hnsw"
import "../vmath"
import "../vfilter"

part_insert_raw :: proc(s: Vset, p: ^Part_Head, name: []u8, data: []u8, norm: f32, range: f32, attr: vfilter.Attribute, sc: ^Scratch) -> (slot: u32, f: Failure) {
	if part_counter_full(p) {
		return NIL_SLOT, failure(.Out_Of_Memory)
	}
	if err := part_ensure_slot(s, p); err != .None {
		return NIL_SLOT, failure(err)
	}
	name_copy, named := part_copy_name(s, p, name)
	if !named {
		return NIL_SLOT, failure(.Out_Of_Memory)
	}
	aslot, aerr := vmath.arena_alloc(&p.arena)
	if aerr != nil {
		part_free(s, p, name_copy)
		return NIL_SLOT, failure(.Out_Of_Memory)
	}
	if !vmath.arena_set_raw(&p.arena, aslot, data, norm, range) {
		vmath.arena_free(&p.arena, aslot)
		part_free(s, p, name_copy)
		return NIL_SLOT, failure(.Invalid_Parameter)
	}
	slot = aslot
	seq: u64
	full := (^Partition)(p) if p.mode != .Flat else nil
	if full != nil {
		gslot, gerr := hnsw.reserve(&full.graph)
		if gerr != .None || gslot != aslot {
			if gerr == .None {
				hnsw.release(&full.graph, gslot)
			}
			vmath.arena_free(&p.arena, aslot)
			part_free(s, p, name_copy)
			return NIL_SLOT, failure(.Out_Of_Memory)
		}
		if err := part_insert_node(full, slot, EF_DEFAULT, sc, nil); err != .None {
			vmath.arena_free(&p.arena, slot)
			part_free(s, p, name_copy)
			return NIL_SLOT, failure(err)
		}
		seq = full.graph.node_uid
	} else {
		seq = part_uid_bump(p)
	}
	e := &p.elements[slot]
	e^ = Element{name = name_copy, len = u32(len(name)), seq = seq}
	part_replace_attribute(s, p, e, attr)
	order_append(p, slot)
	s.version += 1
	if full != nil {
		part_refresh_prefetch(full)
	}
	return slot, {}
}
