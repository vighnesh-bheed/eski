package main

import lb "label"

OWNER_SCAN_PHASE :: u64(1)
OWNER_SCAN_ALIGN :: u64(1) << 17
OWNER_SCAN_ORD_MASK :: u64(0x7FFF)

owner_visible_parts: [dynamic]^Db
owner_visible_labels: [dynamic]lb.Id

owner_reader_space :: #force_inline proc(dbi: int) -> ^Owner_Space {
	return owner_space_of(access.owner_entry, dbi)
}

owner_visible_ever :: proc(sp: ^Owner_Space) -> []lb.Id {
	clear(&owner_visible_labels)
	for i in 0 ..< owner_ever_len(sp) {
		l := owner_ever_at(sp, i)
		if access_visible(l) {
			append(&owner_visible_labels, l)
		}
	}
	return owner_visible_labels[:]
}

owner_visible_own :: proc(sp: ^Owner_Space) -> []^Db {
	clear(&owner_visible_parts)
	for i in 0 ..< owner_ever_len(sp) {
		l := owner_ever_at(sp, i)
		if !access_visible(l) {
			continue
		}
		if q := owner_space_part(sp, l); q != nil {
			append(&owner_visible_parts, owner_db(q))
		}
	}
	return owner_visible_parts[:]
}

@(private = "file")
Owner_Side :: struct {
	live:  ^Db,
	ltab:  ^Table,
	lslot: int,
	count: int,
}

@(private = "file")
owner_side_timed :: proc(side: Owner_Side) -> int {
	if side.live == nil {
		return 0
	}
	return 1 if key_timed(side.ltab.slots[side.lslot].key) else 0
}

@(private = "file")
Owner_Scan :: struct {
	using base: Label_Scan,
	sp:         ^Owner_Space,
	phase:      int,
}
