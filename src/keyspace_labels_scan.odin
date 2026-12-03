package main

LABEL_SCAN_ALIGN :: u64(1) << 16
LABEL_SCAN_POS_BITS :: 48
LABEL_SCAN_POS_MASK :: (u64(1) << LABEL_SCAN_POS_BITS) - 1
LABEL_RANDOM_TRIES :: 100

label_visible_parts: [dynamic]^Db

Label_Scan :: struct {
	db:       ^Db,
	dbi:      int,
	pattern:  []u8,
	filtered: bool,
	now:      i64,
	examined: i64,
	own:      bool,
}
