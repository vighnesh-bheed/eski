package main

import "base:intrinsics"
import ow "owner"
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

@(private = "file")
owner_forget_walk :: proc(d: ^Db, o: ow.Owner, events: bool) {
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
				kp := &t.slots[i].key
				vp := &t.slots[i].val
				if kp.small.tag.val_form == FORM_OBJECT && vp.slab.info.type == .Vectorset {
					kp.small.tag.val_form = FORM_NONE
					vp.bits &= u64(0xFF) << TALLY_SHIFT
					d.heap_objs -= 1
				}
				if events {
					notify_publish("del", key_bytes(kp, &d.slab), d.id, ow.Scope{d.label, o})
				}
			}
		}
	}
}
