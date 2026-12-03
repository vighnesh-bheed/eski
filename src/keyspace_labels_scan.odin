package main

LABEL_SCAN_ALIGN :: u64(1) << 16
LABEL_SCAN_POS_BITS :: 48
LABEL_SCAN_POS_MASK :: (u64(1) << LABEL_SCAN_POS_BITS) - 1
LABEL_RANDOM_TRIES :: 100

label_visible_parts: [dynamic]^Db

label_visible_order :: proc(dbi: int) -> []^Db {
	clear(&label_visible_parts)
	for p in label_dbs[dbi].order {
		if access_visible(p.label) {
			append(&label_visible_parts, p)
		}
	}
	return label_visible_parts[:]
}

label_dbsize_shared :: proc(dbi: int) -> int {
	ld := &label_dbs[dbi]
	n := 0
	for p in ld.order {
		if access_visible(p.label) {
			n += db_size_of(p)
		}
	}
	for _, cp in ld.copies {
		k := 0
		for c in cp.copies {
			if access_visible(c.label) {
				k += 1
			}
		}
		if k > 1 {
			n -= k - 1
		}
	}
	return n
}

Label_Scan :: struct {
	db:       ^Db,
	dbi:      int,
	pattern:  []u8,
	filtered: bool,
	now:      i64,
	examined: i64,
	own:      bool,
}
