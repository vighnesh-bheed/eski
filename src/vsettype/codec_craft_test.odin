package vsettype

C_Element :: struct {
	slot:   u32,
	seq:    u64,
	name:   [dynamic]u8,
	vector: [dynamic]u8,
	norm:   u32,
	range:  u32,
	attr:   int,
	text:   [dynamic]u8,
	copies: u64,
	rank:   u64,
}

C_Slot :: struct {
	level: u8,
	prev:  u32,
	lists: [dynamic][dynamic]u32,
}

C_Reader :: struct {
	b:  []u8,
	at: int,
}

cr_u8 :: proc(r: ^C_Reader) -> u8 {
	v := r.b[r.at]
	r.at += 1
	return v
}

cr_var :: proc(r: ^C_Reader) -> u64 {
	v: u64
	shift: uint
	for {
		b := cr_u8(r)
		v |= u64(b & 0x7F) << shift
		if b & 0x80 == 0 {
			return v
		}
		shift += 7
	}
}

cr_id :: proc(r: ^C_Reader, w: int) -> u32 {
	v: u32
	for i in 0 ..< w {
		v |= u32(cr_u8(r)) << (8 * uint(i))
	}
	return v
}

cr_u32 :: proc(r: ^C_Reader) -> u32 {
	return cr_id(r, 4)
}

cr_bytes :: proc(r: ^C_Reader, n: int) -> [dynamic]u8 {
	out := make([dynamic]u8, n)
	copy(out[:], r.b[r.at:][:n])
	r.at += n
	return out
}

craft_width :: proc(high: u64) -> int {
	if high <= 65_535 {
		return 2
	}
	if high <= 16_777_215 {
		return 3
	}
	return 4
}

cw_var :: proc(b: ^[dynamic]u8, v: u64) {
	x := v
	for x >= 0x80 {
		append(b, u8(x) | 0x80)
		x >>= 7
	}
	append(b, u8(x))
}

cw_id :: proc(b: ^[dynamic]u8, v: u32, w: int) {
	for i in 0 ..< w {
		append(b, u8(v >> (8 * uint(i))))
	}
}

craft_drop :: proc(l: ^[dynamic]u32, id: u32) {
	for x, i in l {
		if x == id {
			ordered_remove(l, i)
			return
		}
	}
}

CRAFT_TRACE :: #config(CRAFT_TRACE, false)
