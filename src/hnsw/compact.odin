package hnsw

UPPER_GROWTH_FLOOR :: 256
UPPER_SLACK_DEN :: 4
UPPER_SHARE_DEN :: 3

upper_room :: #force_inline proc "contextless" (ix: ^Index, live: int) -> int {
	return max(live + live / UPPER_SLACK_DEN, ix.cap * (ix.m + 1) / UPPER_SHARE_DEN)
}

upper_bound :: #force_inline proc "contextless" (ix: ^Index, live: int) -> int {
	room := upper_room(ix, live)
	return max(UPPER_GROWTH_FLOOR, room + room / 2)
}
