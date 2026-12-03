package vsettype

FLAT_LIMIT_DEFAULT :: 512
SHRINK_LIMIT_DEFAULT :: 128

flat_limit := FLAT_LIMIT_DEFAULT
shrink_limit := SHRINK_LIMIT_DEFAULT

Seq_Slot :: struct {
	seq:  u64,
	slot: u32,
}
