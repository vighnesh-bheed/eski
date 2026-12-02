package listpack

import "base:intrinsics"
import "base:runtime"

member_equal :: #force_inline proc "contextless" (a: [^]u8, b: [^]u8, n: int) -> bool #no_bounds_check {
	if n >= 8 && n <= 16 {
		a0 := intrinsics.unaligned_load((^u64)(a))
		b0 := intrinsics.unaligned_load((^u64)(b))
		a1 := intrinsics.unaligned_load((^u64)(&a[n - 8]))
		b1 := intrinsics.unaligned_load((^u64)(&b[n - 8]))
		return (a0 ~ b0) | (a1 ~ b1) == 0
	}
	return runtime.memory_equal(a, b, n)
}

element_span :: #force_inline proc "contextless" (at: [^]u8) -> (int, bool) #no_bounds_check {
	tag := at[0]
	if tag < 128 {
		return 2, true
	}
	if tag < 192 {
		return 2 + int(tag & 63), true
	}
	length, valid := owned_body_size(at)
	return length + backlen_width(u64(length)), valid
}

lp_member :: proc "contextless" (lp: [^]u8, s: []u8, skip: u32) -> [^]u8 #no_bounds_check {
	at := lp_validate_first(lp)
	if at == nil {
		return nil
	}
	needle := raw_data(s)
	wanted := len(s)
	number := i64(0)
	parsed, numeric := false, false
	for {
		tag := at[0]
		span := 0
		if tag >= 128 && tag < 192 {
			held := int(tag & 63)
			if held == wanted && member_equal(at[1:], needle, wanted) {
				return at
			}
			span = held + 2
		} else {
			body, valid := owned_body(at)
			if !valid {
				return nil
			}
			if body.is_string {
				if body.string_length == wanted && member_equal(padd(at, body.string_offset), needle, wanted) {
					return at
				}
			} else {
				if !parsed {
					numeric = lp_string_to_int64(s, &number)
					parsed = true
				}
				if numeric && number == body.value {
					return at
				}
			}
			span = body.bytes + backlen_width(u64(body.bytes))
		}
		at = padd(at, span)
		if at[0] == PACK_END {
			return nil
		}
		for _ in 0 ..< skip {
			width, valid := element_span(at)
			if !valid {
				return nil
			}
			at = padd(at, width)
			if at[0] == PACK_END {
				return nil
			}
		}
	}
}

lp_compare :: proc "contextless" (p: [^]u8, s: []u8) -> bool {
	body, valid := owned_body(p)
	if !valid {
		return false
	}
	if body.is_string {
		return string(padd(p, body.string_offset)[:body.string_length]) == string(s)
	}
	value := i64(0)
	return lp_string_to_int64(s, &value) && value == body.value
}

stride_origin :: proc(pack: [^]u8, from: [^]u8) -> [^]u8 {
	origin := lp_first(pack) if from == nil else from
	if origin != nil && origin[0] == PACK_END {
		return nil
	}
	return origin
}

stride_hop :: proc(pack: [^]u8, at: [^]u8, skip: u32) -> [^]u8 {
	return seek_steps(pack, at, u64(skip) + 1, false)
}

lp_find :: proc(lp: [^]u8, p: [^]u8, s: []u8, skip: u32) -> [^]u8 {
	for at := stride_origin(lp, p); at != nil; at = stride_hop(lp, at, skip) {
		if lp_compare(at, s) {
			return at
		}
	}
	return nil
}
