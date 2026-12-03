package vsettype

v1_counter :: proc(blob: []u8) -> u64 {
	d := Decoder{data = blob, at = 5}
	for _ in 0 ..< 4 {
		decoder_varint(&d)
	}
	uid, _ := decoder_varint(&d)
	return uid
}
