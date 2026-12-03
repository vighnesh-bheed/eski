package main

import "core:testing"

OWNER_TAIL_TOUCH :: #config(OWNER_TAIL_TOUCH, false)

compact_test_number: u32 = 900_000

compact_test_put :: proc(db: ^Db, name: string, value: string, at: i64 = 0) {
	e, _ := db_upsert_timed_in(db, owner_test_bytes(name), at)
	entry_assign(e, owner_test_bytes(value))
	entry_set_expire(e, at)
}

compact_test_lane_bound :: proc(t: ^testing.T, db: ^Db) -> bool {
	tab := &db.t[0]
	if tab.region == nil {
		return true
	}
	lanes := table_lanes(tab)
	if lanes >= TABLE_MIN_CAP {
		return true
	}
	ok := lanes == 1 || lanes == 2 || lanes == 4
	ok = ok && tab.live + tab.growth == lanes && tab.tombs == 0 && tab.cap == TABLE_MIN_CAP && tab.groups == 1
	for j in lanes ..< GROUP_SLOTS {
		ok = ok && tab.ctrl[j] == CTRL_EMPTY
	}
	testing.expectf(t, ok, "lane bound broken: lanes %d live %d growth %d tombs %d", lanes, tab.live, tab.growth, tab.tombs)
	return ok
}
