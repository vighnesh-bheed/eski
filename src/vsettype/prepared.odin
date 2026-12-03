package vsettype

Digest_State :: struct {
	hash: u64,
}

digest_sink_write :: proc(ctx: rawptr, data: []u8) {
	d := (^Digest_State)(ctx)
	h := d.hash
	for b in data {
		h = (h ~ u64(b)) * 0x100000001b3
	}
	d.hash = h
}

digest_mix :: proc "contextless" (d: ^Digest_State, v: u64) {
	h := d.hash
	x := v
	for _ in 0 ..< 8 {
		h = (h ~ (x & 0xff)) * 0x100000001b3
		x >>= 8
	}
	d.hash = h
}
