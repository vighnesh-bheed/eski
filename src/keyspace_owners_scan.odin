package main

import lb "label"

OWNER_SCAN_PHASE :: u64(1)
OWNER_SCAN_ALIGN :: u64(1) << 17
OWNER_SCAN_ORD_MASK :: u64(0x7FFF)

owner_visible_parts: [dynamic]^Db
owner_visible_labels: [dynamic]lb.Id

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
