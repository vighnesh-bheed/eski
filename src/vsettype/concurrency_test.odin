package vsettype

Worker_State :: struct {
	seed:  u64,
	gate:  ^u32,
	uids:  [dynamic]u64,
	fails: int,
}
