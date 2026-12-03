package main

import "base:intrinsics"
import vt "vsettype"

owner_presences :: proc(d: ^Db, out: ^[dynamic]vt.Vset) {
	if d.heap_objs == 0 {
		return
	}
	for k in 0 ..< 2 {
		if k == 1 && d.rehash_idx < 0 {
			break
		}
		t := &d.t[k]
		for g in 0 ..< t.groups {
			full := group_full(group_load(t.ctrl, g))
			for full != 0 {
				i := int(g << GROUP_SHIFT) + int(intrinsics.count_trailing_zeros(full))
				full &= full - 1
				if t.slots[i].key.small.tag.val_form == FORM_OBJECT && t.slots[i].val.slab.info.type == .Vectorset {
					s := vt.Vset(rawptr(t.slots[i].val.ref.addr))
					known := false
					for x in out {
						if x == s {
							known = true
							break
						}
					}
					if !known {
						append(out, s)
					}
				}
			}
		}
	}
}
