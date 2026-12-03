package vmath

WIDE_SUMS :: #config(VMATH_WIDE_SUMS, false)

wide_kernels :: proc "contextless" (k: ^Kernel_Set) {
	put(k, .Search, .F32, .L2, qs_f32_l2)
	put(k, .Search, .F32, .IP, qs_f32_ip)
	put(k, .Search, .F32, .Cosine, qs_f32_ip)
	put(k, .Search, .F16, .L2, qs_f16_l2)
	put(k, .Search, .F16, .IP, qs_f16_ip)
	put(k, .Search, .F16, .Cosine, qs_f16_ip)
	put(k, .Search, .BF16, .L2, qs_bf16_l2)
	put(k, .Search, .BF16, .IP, qs_bf16_ip)
	put(k, .Search, .BF16, .Cosine, qs_bf16_ip)
	put(k, .Search, .F64, .L2, qs_f64_l2)
	put(k, .Search, .F64, .IP, qs_f64_ip)
	put(k, .Search, .F64, .Cosine, qs_f64_ip)
	k[.Search].score[.F64] = {.L2 = qs_f64_l2_exact, .IP = qs_f64_ip_exact, .Cosine = qs_f64_ip_exact}
}

qs_term32 :: #force_inline proc "contextless" (x: f32, y: f32, $L2: bool) -> f32 {
	when L2 {
		d := y - x
		return d * d
	} else {
		return y * x
	}
}

qs_reduce :: #force_inline proc "contextless" (acc: ^[$N]$T) -> T {
	for width := N / 2; width >= 1; width /= 2 {
		for i in 0 ..< width {
			acc[i] = acc[i] + acc[i + width]
		}
	}
	return acc[0]
}

qs_f32_sum :: proc "contextless" (q: [^]f32, s: [^]f32, n: int, $L2: bool) -> f32 #no_bounds_check {
	acc: [16]f32
	for i in 0 ..< n {
		acc[i & 15] = acc[i & 15] + qs_term32(q[i], s[i], L2)
	}
	return qs_reduce(&acc)
}

qs_half_sum :: proc "contextless" (q: [^]u16, s: [^]u16, n: int, $L2: bool, $bf: bool) -> f32 #no_bounds_check {
	acc: [16]f32
	for i in 0 ..< n {
		when bf {
			acc[i & 15] = acc[i & 15] + qs_term32(bf16_to_f32(q[i]), bf16_to_f32(s[i]), L2)
		} else {
			acc[i & 15] = acc[i & 15] + qs_term32(f16_to_f32(q[i]), f16_to_f32(s[i]), L2)
		}
	}
	return qs_reduce(&acc)
}

qs_f64_sum :: proc "contextless" (q: [^]f64, s: [^]f64, n: int, $L2: bool) -> f64 #no_bounds_check {
	acc: [8]f64
	for i in 0 ..< n {
		when L2 {
			d := s[i] - q[i]
			acc[i & 7] = acc[i & 7] + d * d
		} else {
			acc[i & 7] = acc[i & 7] + s[i] * q[i]
		}
	}
	return qs_reduce(&acc)
}

qs_f32_l2 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(qs_f32_sum(([^]f32)(a), ([^]f32)(b), dim, true), a, b, dim, .F32)
}

qs_f32_ip :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(1 - qs_f32_sum(([^]f32)(a), ([^]f32)(b), dim, false), a, b, dim, .F32)
}

qs_f16_l2 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(qs_half_sum(([^]u16)(a), ([^]u16)(b), dim, true, false), a, b, dim, .F16)
}

qs_f16_ip :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(1 - qs_half_sum(([^]u16)(a), ([^]u16)(b), dim, false, false), a, b, dim, .F16)
}

qs_bf16_l2 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(qs_half_sum(([^]u16)(a), ([^]u16)(b), dim, true, true), a, b, dim, .BF16)
}

qs_bf16_ip :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(1 - qs_half_sum(([^]u16)(a), ([^]u16)(b), dim, false, true), a, b, dim, .BF16)
}

qs_f64_l2_exact :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f64 {
	return qe_fix64(qs_f64_sum(([^]f64)(a), ([^]f64)(b), dim, true), a, b, dim)
}

qs_f64_ip_exact :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f64 {
	return qe_fix64(1 - qs_f64_sum(([^]f64)(a), ([^]f64)(b), dim, false), a, b, dim)
}

qs_f64_l2 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return f32(qs_f64_l2_exact(a, 0, b, 0, dim))
}

qs_f64_ip :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return f32(qs_f64_ip_exact(a, 0, b, 0, dim))
}
