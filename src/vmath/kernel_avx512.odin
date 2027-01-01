#+build amd64
package vmath

import "base:intrinsics"
import "core:simd"

F32x16 :: #simd[16]f32
F64x8 :: #simd[8]f64
I16x32 :: #simd[32]i16
U16x32 :: #simd[32]u16
U8x64 :: #simd[64]u8
U64x8 :: #simd[8]u64

AVX512_FLOAT :: "avx512f,evex512,-slow-unaligned-mem-32"
AVX512_NARROW :: "avx512f,avx512bw,evex512,-slow-unaligned-mem-32"
AVX512_DOT :: "avx512f,avx512bw,avx512vnni,evex512,-slow-unaligned-mem-32"
AVX512_HAMMING :: "avx512f,avx512vpopcntdq,evex512,-slow-unaligned-mem-32"

LOW8 :: #simd[16]u32{max(u32), max(u32), max(u32), max(u32), max(u32), max(u32), max(u32), max(u32), 0, 0, 0, 0, 0, 0, 0, 0}
LANES8_64 :: U64x8{0, 1, 2, 3, 4, 5, 6, 7}
LANES32_16 :: U16x32{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31}
LANES64_8 :: U8x64{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63}

@(private, default_calling_convention = "none")
foreign _ {
	@(link_name = "llvm.x86.avx512.vpdpbusd.512")
	vpdpbusd_512 :: proc(acc: I32x16, a: I32x16, b: I32x16) -> I32x16 ---
	@(link_name = "llvm.x86.avx512.pmaddw.d.512")
	vpmaddwd_512 :: proc(a: I16x32, b: I16x32) -> I32x16 ---
}

avx512_float_kernels :: proc "contextless" (k: ^Kernel_Set) {
	put(k, .Vector_Set, .F32, .Cosine, distance_f32_avx512)
	k[.Vector_Set].score[.F32][.Cosine] = score_f32_avx512
	for &f in k {
		f.dot_f32 = dot_f32_fast_avx512
		f.dot_f32_exact = dot_f32_exact_avx512
	}
	put(k, .Search, .F32, .L2, qe_f32_l2_avx512)
	put(k, .Search, .F32, .IP, qe_f32_ip_avx512)
	put(k, .Search, .F32, .Cosine, qe_f32_ip_avx512)
	put(k, .Search, .F64, .L2, qe_f64_l2_avx512)
	put(k, .Search, .F64, .IP, qe_f64_ip_avx512)
	put(k, .Search, .F64, .Cosine, qe_f64_ip_avx512)
	k[.Search].score[.F64] = {.L2 = qe_f64_l2_exact_avx512, .IP = qe_f64_ip_exact_avx512, .Cosine = qe_f64_ip_exact_avx512}
	put_span(k, .F32, .L2, qe_f32_l2_span_avx512)
	put_span(k, .F32, .IP, qe_f32_ip_span_avx512)
	put_span(k, .F32, .Cosine, qe_f32_ip_span_avx512)
}

avx512_narrow_kernels :: proc "contextless" (k: ^Kernel_Set) {
	put(k, .Search, .F16, .L2, qe_f16_l2_avx512)
	put(k, .Search, .F16, .IP, qe_f16_ip_avx512)
	put(k, .Search, .F16, .Cosine, qe_f16_ip_avx512)
	put(k, .Search, .BF16, .L2, qe_bf16_l2_avx512)
	put(k, .Search, .BF16, .IP, qe_bf16_ip_avx512)
	put(k, .Search, .BF16, .Cosine, qe_bf16_ip_avx512)
	put(k, .Search, .Int8, .L2, qe_i8_l2_avx512)
	put(k, .Search, .U8, .L2, qe_u8_l2_avx512)
}

avx512_dot_kernels :: proc "contextless" (k: ^Kernel_Set) {
	put(k, .Vector_Set, .Int8, .Cosine, distance_i8_avx512)
	k[.Vector_Set].score[.Int8][.Cosine] = score_i8_avx512
	for &f in k {
		f.dot_i8 = dot_i8_avx512
		f.dot_u8 = dot_u8_avx512
	}
	put(k, .Search, .Int8, .IP, qe_i8_ip_avx512)
	put(k, .Search, .Int8, .Cosine, qe_i8_cosine_avx512)
	put(k, .Search, .U8, .IP, qe_u8_ip_avx512)
	put(k, .Search, .U8, .Cosine, qe_u8_cosine_avx512)
}

avx512_hamming_kernels :: proc "contextless" (k: ^Kernel_Set) {
	put(k, .Vector_Set, .Bin, .Cosine, distance_bin_avx512)
	k[.Vector_Set].score[.Bin][.Cosine] = score_bin_avx512
	for &f in k {
		f.hamming = hamming_avx512
	}
}

@(enable_target_feature = AVX512_FLOAT)
f32x16_load :: #force_inline proc "contextless" (p: [^]f32) -> F32x16 {
	return intrinsics.unaligned_load((^F32x16)(p))
}

@(enable_target_feature = AVX512_FLOAT)
f32x16_join :: #force_inline proc "contextless" (lo: F32x8, hi: F32x8) -> F32x16 {
	return simd.shuffle(lo, hi, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
}

@(enable_target_feature = AVX512_FLOAT)
f32x16_low :: #force_inline proc "contextless" (v: F32x16) -> F32x8 {
	return simd.shuffle(v, v, 0, 1, 2, 3, 4, 5, 6, 7)
}

@(enable_target_feature = AVX512_FLOAT)
f32x16_high :: #force_inline proc "contextless" (v: F32x16) -> F32x8 {
	return simd.shuffle(v, v, 8, 9, 10, 11, 12, 13, 14, 15)
}

@(enable_target_feature = AVX512_FLOAT)
f32x16_fold :: #force_inline proc "contextless" (v: F32x16) -> F32x8 {
	return f32x16_low(v) + f32x16_high(v)
}

@(enable_target_feature = AVX512_FLOAT)
f32x8_ordered :: #force_inline proc "contextless" (v: F32x8) -> f32 {
	s := simd.extract(v, 0)
	s = s + simd.extract(v, 1)
	s = s + simd.extract(v, 2)
	s = s + simd.extract(v, 3)
	s = s + simd.extract(v, 4)
	s = s + simd.extract(v, 5)
	s = s + simd.extract(v, 6)
	s = s + simd.extract(v, 7)
	return s
}

@(enable_target_feature = AVX512_FLOAT)
dot_f32_exact_avx512 :: proc "contextless" (a: [^]f32, b: [^]f32, n: int) -> f32 #no_bounds_check {
	if n < F32_WIDE_MIN {
		return dot_f32_short(a, b, n)
	}
	acc: F32x16
	i := 0
	for ; i + 16 <= n; i += 16 {
		acc = simd.fma(f32x16_load(a[i:]), f32x16_load(b[i:]), acc)
	}
	v := f32x16_fold(acc)
	f := simd.shuffle(v, v, 0, 1, 2, 3) + simd.shuffle(v, v, 4, 5, 6, 7)
	s := simd.reduce_add_pairs(f)
	return dot_f32_tail(a, b, i, n, s)
}

@(enable_target_feature = AVX512_FLOAT)
dot_f32_fast_avx512 :: proc "contextless" (a: [^]f32, b: [^]f32, n: int) -> f32 #no_bounds_check {
	acc: [4]F32x16
	i := 0
	for ; i + 64 <= n; i += 64 {
		#unroll for j in 0 ..< 4 {
			acc[j] = simd.fma(f32x16_load(a[i + 16 * j:]), f32x16_load(b[i + 16 * j:]), acc[j])
		}
	}
	#unroll for j in 0 ..< 4 {
		if i + 16 <= n {
			acc[j] = simd.fma(f32x16_load(a[i:]), f32x16_load(b[i:]), acc[j])
			i += 16
		} else if i + 8 <= n {
			x := f32x16_join(intrinsics.unaligned_load((^F32x8)(a[i:])), F32x8{})
			y := f32x16_join(intrinsics.unaligned_load((^F32x8)(b[i:])), F32x8{})
			acc[j] = simd.select(LOW8, simd.fma(x, y, acc[j]), acc[j])
			i += 8
		}
	}
	s := simd.reduce_add_pairs((f32x16_fold(acc[0]) + f32x16_fold(acc[1])) + (f32x16_fold(acc[2]) + f32x16_fold(acc[3])))
	for ; i < n; i += 1 {
		s = s + a[i] * b[i]
	}
	return s
}

@(enable_target_feature = AVX512_FLOAT)
distance_f32_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return distance_from_dot(dot_f32_fast_avx512(([^]f32)(a), ([^]f32)(b), dim))
}

@(enable_target_feature = AVX512_FLOAT)
score_f32_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f64 {
	return score_from_distance(distance_from_dot(dot_f32_exact_avx512(([^]f32)(a), ([^]f32)(b), dim)))
}

@(enable_target_feature = AVX512_FLOAT)
f32_head_avx512 :: #force_inline proc "contextless" (p: [^]f32, r: int) -> (a: F32x16, b: F32x16) #no_bounds_check {
	m := r & 7
	lo: F32x8
	hi: F32x8
	if m != 0 {
		lo = simd.masked_load((^F32x8)(p), F32x8{}, simd.lanes_lt(LANES8, I32x8(i32(m))))
	}
	if r >= 8 {
		hi = intrinsics.unaligned_load((^F32x8)(p[m:]))
	}
	a = f32x16_join(lo, hi)
	if r >= 24 {
		b = f32x16_load(p[m + 8:])
	} else if r >= 16 {
		b = f32x16_join(intrinsics.unaligned_load((^F32x8)(p[m + 8:])), F32x8{})
	}
	return
}

@(enable_target_feature = AVX512_FLOAT)
f32_term_avx512 :: #force_inline proc "contextless" (x: F32x16, y: F32x16, $L2: bool) -> F32x16 {
	when L2 {
		d := y - x
		return d * d
	} else {
		return y * x
	}
}

@(enable_target_feature = AVX512_FLOAT)
f32_sum_avx512 :: #force_inline proc "contextless" (q: [^]f32, s: [^]f32, n: int, $L2: bool) -> f32 #no_bounds_check {
	acc0: F32x16
	acc1: F32x16
	r := n & 31
	if r != 0 {
		x0, x1 := f32_head_avx512(q, r)
		y0, y1 := f32_head_avx512(s, r)
		acc0 = acc0 + f32_term_avx512(x0, y0, L2)
		acc1 = acc1 + f32_term_avx512(x1, y1, L2)
	}
	for i := r; i < n; i += 32 {
		acc0 = acc0 + f32_term_avx512(f32x16_load(q[i:]), f32x16_load(s[i:]), L2)
		acc1 = acc1 + f32_term_avx512(f32x16_load(q[i + 16:]), f32x16_load(s[i + 16:]), L2)
	}
	return f32x8_ordered(f32x16_fold(acc0) + f32x16_fold(acc1))
}

@(enable_target_feature = AVX512_FLOAT)
qe_f32_l2_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(f32_sum_avx512(([^]f32)(a), ([^]f32)(b), dim, true), a, b, dim, .F32)
}

@(enable_target_feature = AVX512_FLOAT)
qe_f32_ip_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(1 - f32_sum_avx512(([^]f32)(a), ([^]f32)(b), dim, false), a, b, dim, .F32)
}

@(enable_target_feature = AVX512_FLOAT)
qe_f32_ip_span_avx512 :: proc "contextless" (q: [^]u8, vectors: [^]u8, stride: int, n: int, dim: int, limit: f32, picks: [^]u32, dists: [^]f32) -> int #no_bounds_check {
	count := 0
	for row in 0 ..< n {
		v := vectors[row * stride:]
		d := qe_fix32(1 - f32_sum_avx512(([^]f32)(q), ([^]f32)(v), dim, false), q, v, dim, .F32)
		picks[count] = u32(row)
		dists[count] = d
		count += int(!(d > limit))
	}
	return count
}

@(enable_target_feature = AVX512_FLOAT)
qe_f32_l2_span_avx512 :: proc "contextless" (q: [^]u8, vectors: [^]u8, stride: int, n: int, dim: int, limit: f32, picks: [^]u32, dists: [^]f32) -> int #no_bounds_check {
	qf := ([^]f32)(q)
	r := dim & 31
	x0, x1 := f32_head_avx512(qf, r)
	bound := limit * f32(SPAN_SLACK)
	count := 0
	rows: for row in 0 ..< n {
		v := vectors[row * stride:]
		s := ([^]f32)(v)
		acc0: F32x16
		acc1: F32x16
		if r != 0 {
			y0, y1 := f32_head_avx512(s, r)
			acc0 = acc0 + f32_term_avx512(x0, y0, true)
			acc1 = acc1 + f32_term_avx512(x1, y1, true)
		}
		blocks := 0
		for i := r; i < dim; i += 32 {
			acc0 = acc0 + f32_term_avx512(f32x16_load(qf[i:]), f32x16_load(s[i:]), true)
			acc1 = acc1 + f32_term_avx512(f32x16_load(qf[i + 16:]), f32x16_load(s[i + 16:]), true)
			blocks += 1
			if blocks & (SPAN_CHECK_BLOCKS - 1) == 0 && i + 32 < dim {
				if simd.reduce_add_pairs(f32x16_fold(acc0) + f32x16_fold(acc1)) > bound {
					continue rows
				}
			}
		}
		sum := f32x16_fold(acc0) + f32x16_fold(acc1)
		if simd.reduce_add_pairs(sum) > bound {
			continue
		}
		d := qe_fix32(f32x8_ordered(sum), q, v, dim, .F32)
		picks[count] = u32(row)
		dists[count] = d
		count += int(!(d > limit))
	}
	return count
}

@(enable_target_feature = AVX512_FLOAT)
f64_head_avx512 :: #force_inline proc "contextless" (p: [^]f64, r: int) -> F64x8 #no_bounds_check {
	m := r & 3
	lo: F64x4
	hi: F64x4
	if m != 0 {
		lo = simd.masked_load((^F64x4)(p), F64x4{}, simd.lanes_lt(LANES4, I64x4(i64(m))))
	}
	if r >= 4 {
		hi = intrinsics.unaligned_load((^F64x4)(p[m:]))
	}
	return simd.shuffle(lo, hi, 0, 1, 2, 3, 4, 5, 6, 7)
}

@(enable_target_feature = AVX512_FLOAT)
f64_term_avx512 :: #force_inline proc "contextless" (x: F64x8, y: F64x8, $L2: bool) -> F64x8 {
	when L2 {
		d := y - x
		return d * d
	} else {
		return y * x
	}
}

@(enable_target_feature = AVX512_FLOAT)
f64_sum_avx512 :: #force_inline proc "contextless" (q: [^]f64, s: [^]f64, n: int, $L2: bool) -> f64 #no_bounds_check {
	acc: F64x8
	r := n & 7
	if r != 0 {
		acc = acc + f64_term_avx512(f64_head_avx512(q, r), f64_head_avx512(s, r), L2)
	}
	for i := r; i < n; i += 8 {
		acc = acc + f64_term_avx512(intrinsics.unaligned_load((^F64x8)(q[i:])), intrinsics.unaligned_load((^F64x8)(s[i:])), L2)
	}
	v := simd.shuffle(acc, acc, 0, 1, 2, 3) + simd.shuffle(acc, acc, 4, 5, 6, 7)
	return ((simd.extract(v, 0) + simd.extract(v, 1)) + simd.extract(v, 2)) + simd.extract(v, 3)
}

@(enable_target_feature = AVX512_FLOAT)
qe_f64_l2_exact_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f64 {
	return qe_fix64(f64_sum_avx512(([^]f64)(a), ([^]f64)(b), dim, true), a, b, dim)
}

@(enable_target_feature = AVX512_FLOAT)
qe_f64_ip_exact_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f64 {
	return qe_fix64(1 - f64_sum_avx512(([^]f64)(a), ([^]f64)(b), dim, false), a, b, dim)
}

@(enable_target_feature = AVX512_FLOAT)
qe_f64_l2_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return f32(qe_fix64(f64_sum_avx512(([^]f64)(a), ([^]f64)(b), dim, true), a, b, dim))
}

@(enable_target_feature = AVX512_FLOAT)
qe_f64_ip_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return f32(qe_fix64(1 - f64_sum_avx512(([^]f64)(a), ([^]f64)(b), dim, false), a, b, dim))
}

@(enable_target_feature = AVX512_NARROW)
u16x32_masked :: #force_inline proc "contextless" (p: [^]u16, n: int) -> U16x32 {
	return simd.masked_load((^U16x32)(p), U16x32{}, simd.lanes_lt(LANES32_16, U16x32(u16(n))))
}

@(enable_target_feature = AVX512_NARROW)
f16x16_widen :: #force_inline proc "contextless" (v: U16x16) -> F32x16 {
	return cast(F32x16)transmute(#simd[16]f16)v
}

@(enable_target_feature = AVX512_NARROW)
f16_head_avx512 :: #force_inline proc "contextless" (p: [^]u16, r: int) -> (a: F32x16, b: F32x16) #no_bounds_check {
	m := r & 7
	lo: U16x8
	hi: U16x8
	if m != 0 {
		v := u16x32_masked(p, m)
		lo = simd.shuffle(v, v, 0, 1, 2, 3, 4, 5, 6, 7)
	}
	if r >= 8 {
		hi = intrinsics.unaligned_load((^U16x8)(p[m:]))
	}
	a = f16x16_widen(simd.shuffle(lo, hi, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15))
	if r >= 24 {
		b = f16x16_widen(intrinsics.unaligned_load((^U16x16)(p[m + 8:])))
	} else if r >= 16 {
		v := intrinsics.unaligned_load((^U16x8)(p[m + 8:]))
		b = f16x16_widen(simd.shuffle(v, U16x8{}, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15))
	}
	return
}

@(enable_target_feature = AVX512_NARROW)
f16_step_avx512 :: #force_inline proc "contextless" (acc: F32x16, x: F32x16, y: F32x16, $L2: bool) -> F32x16 {
	when L2 {
		d := x - y
		return simd.fma(d, d, acc)
	} else {
		return acc + x * y
	}
}

@(enable_target_feature = AVX512_NARROW)
f16_sum_avx512 :: #force_inline proc "contextless" (q: [^]u16, s: [^]u16, n: int, $L2: bool) -> f32 #no_bounds_check {
	acc0: F32x16
	acc1: F32x16
	r := n & 31
	if r != 0 {
		x0, x1 := f16_head_avx512(q, r)
		y0, y1 := f16_head_avx512(s, r)
		acc0 = f16_step_avx512(acc0, x0, y0, L2)
		acc1 = f16_step_avx512(acc1, x1, y1, L2)
	}
	for i := r; i < n; i += 32 {
		acc0 = f16_step_avx512(acc0, f16x16_widen(intrinsics.unaligned_load((^U16x16)(q[i:]))), f16x16_widen(intrinsics.unaligned_load((^U16x16)(s[i:]))), L2)
		acc1 = f16_step_avx512(acc1, f16x16_widen(intrinsics.unaligned_load((^U16x16)(q[i + 16:]))), f16x16_widen(intrinsics.unaligned_load((^U16x16)(s[i + 16:]))), L2)
	}
	return f32x8_ordered(f32x16_fold(acc0) + f32x16_fold(acc1))
}

@(enable_target_feature = AVX512_NARROW)
qe_f16_l2_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(f16_sum_avx512(([^]u16)(a), ([^]u16)(b), dim, true), a, b, dim, .F16)
}

@(enable_target_feature = AVX512_NARROW)
qe_f16_ip_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(1 - f16_sum_avx512(([^]u16)(a), ([^]u16)(b), dim, false), a, b, dim, .F16)
}

@(enable_target_feature = AVX512_NARROW)
bf16_lower_avx512 :: #force_inline proc "contextless" (v: U16x32) -> F32x16 {
	return transmute(F32x16)simd.shuffle(U16x32{}, v, 0, 32, 1, 33, 2, 34, 3, 35, 8, 40, 9, 41, 10, 42, 11, 43, 16, 48, 17, 49, 18, 50, 19, 51, 24, 56, 25, 57, 26, 58, 27, 59)
}

@(enable_target_feature = AVX512_NARROW)
bf16_upper_avx512 :: #force_inline proc "contextless" (v: U16x32) -> F32x16 {
	return transmute(F32x16)simd.shuffle(U16x32{}, v, 4, 36, 5, 37, 6, 38, 7, 39, 12, 44, 13, 45, 14, 46, 15, 47, 20, 52, 21, 53, 22, 54, 23, 55, 28, 60, 29, 61, 30, 62, 31, 63)
}

@(enable_target_feature = AVX512_NARROW)
bf16_term_avx512 :: #force_inline proc "contextless" (x: F32x16, y: F32x16, $L2: bool) -> F32x16 {
	when L2 {
		d := x - y
		return d * d
	} else {
		return x * y
	}
}

@(enable_target_feature = AVX512_NARROW)
bf16_block_avx512 :: #force_inline proc "contextless" (acc: F32x8, q: U16x32, s: U16x32, $L2: bool) -> F32x8 {
	lower := bf16_term_avx512(bf16_lower_avx512(q), bf16_lower_avx512(s), L2)
	upper := bf16_term_avx512(bf16_upper_avx512(q), bf16_upper_avx512(s), L2)
	a := acc + f32x16_low(lower)
	a = a + f32x16_low(upper)
	a = a + f32x16_high(lower)
	return a + f32x16_high(upper)
}

@(enable_target_feature = AVX512_NARROW)
u16x32_half :: #force_inline proc "contextless" (p: [^]u16) -> U16x32 {
	v := intrinsics.unaligned_load((^U16x16)(p))
	return simd.shuffle(v, U16x16{}, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31)
}

@(enable_target_feature = AVX512_NARROW)
bf16_sum_avx512 :: #force_inline proc "contextless" (q: [^]u16, s: [^]u16, n: int, $L2: bool) -> f32 #no_bounds_check {
	if n < BF16_WIDE_MIN {
		return qe_bf16_short(q, s, n, L2)
	}
	acc: F32x8
	i := n & 15
	if i != 0 {
		acc = bf16_block_avx512(acc, u16x32_masked(q, i), u16x32_masked(s, i), L2)
	}
	if n & 16 != 0 {
		acc = bf16_block_avx512(acc, u16x32_half(q[i:]), u16x32_half(s[i:]), L2)
		i += 16
	}
	for ; i < n; i += 32 {
		acc = bf16_block_avx512(acc, intrinsics.unaligned_load((^U16x32)(q[i:])), intrinsics.unaligned_load((^U16x32)(s[i:])), L2)
	}
	return f32x8_ordered(acc)
}

@(enable_target_feature = AVX512_NARROW)
qe_bf16_l2_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(bf16_sum_avx512(([^]u16)(a), ([^]u16)(b), dim, true), a, b, dim, .BF16)
}

@(enable_target_feature = AVX512_NARROW)
qe_bf16_ip_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return qe_fix32(1 - bf16_sum_avx512(([^]u16)(a), ([^]u16)(b), dim, false), a, b, dim, .BF16)
}

@(enable_target_feature = AVX512_NARROW)
i32x16_total :: #force_inline proc "contextless" (v: I32x16) -> i64 {
	return simd.reduce_add_ordered(cast(#simd[16]i64)v)
}

@(enable_target_feature = AVX512_NARROW)
u8x64_masked :: #force_inline proc "contextless" (p: [^]u8, n: int) -> U8x64 {
	return simd.masked_load((^U8x64)(p), U8x64{}, simd.lanes_lt(LANES64_8, U8x64(u8(n))))
}

@(enable_target_feature = AVX512_NARROW)
byte_square_step :: #force_inline proc "contextless" (x: #simd[32]u8, y: #simd[32]u8, $signed: bool) -> I32x16 {
	d: I16x32
	when signed {
		d = cast(I16x32)transmute(I8x32)x - cast(I16x32)transmute(I8x32)y
	} else {
		d = transmute(I16x32)(cast(U16x32)x - cast(U16x32)y)
	}
	return vpmaddwd_512(d, d)
}

@(enable_target_feature = AVX512_NARROW)
byte_square_avx512 :: #force_inline proc "contextless" (q: [^]u8, s: [^]u8, n: int, $signed: bool) -> i64 #no_bounds_check {
	total: i64
	i := 0
	for i < n {
		end := min(n, i + I8_CHUNK)
		acc: I32x16
		for ; i + 32 <= end; i += 32 {
			acc += byte_square_step(intrinsics.unaligned_load((^#simd[32]u8)(q[i:])), intrinsics.unaligned_load((^#simd[32]u8)(s[i:])), signed)
		}
		if i < end {
			x := u8x64_masked(q[i:], end - i)
			y := u8x64_masked(s[i:], end - i)
			lx := simd.shuffle(x, x, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31)
			ly := simd.shuffle(y, y, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31)
			acc += byte_square_step(lx, ly, signed)
			i = end
		}
		total += i32x16_total(acc)
	}
	return total
}

@(enable_target_feature = AVX512_NARROW)
qe_i8_l2_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return f32(byte_square_avx512(a, b, dim, true))
}

@(enable_target_feature = AVX512_NARROW)
qe_u8_l2_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return f32(byte_square_avx512(a, b, dim, false))
}

@(enable_target_feature = AVX512_DOT)
byte_dot_step :: #force_inline proc "contextless" (acc: ^I32x16, side: ^I32x16, x: U8x64, y: U8x64, $signed: bool) {
	flip := U8x64(0x80)
	ones := U8x64(1)
	when signed {
		acc^ = vpdpbusd_512(acc^, transmute(I32x16)(x ~ flip), transmute(I32x16)y)
		side^ = vpdpbusd_512(side^, transmute(I32x16)ones, transmute(I32x16)y)
	} else {
		acc^ = vpdpbusd_512(acc^, transmute(I32x16)x, transmute(I32x16)(y ~ flip))
		side^ = vpdpbusd_512(side^, transmute(I32x16)x, transmute(I32x16)ones)
	}
}

@(enable_target_feature = AVX512_DOT)
u8x64_load :: #force_inline proc "contextless" (p: [^]u8) -> U8x64 {
	return intrinsics.unaligned_load((^U8x64)(p))
}

@(enable_target_feature = AVX512_DOT)
byte_dot_avx512 :: #force_inline proc "contextless" (a: [^]u8, b: [^]u8, n: int, $signed: bool) -> i64 #no_bounds_check {
	total: i64
	i := 0
	for i < n {
		end := min(n, i + I8_CHUNK)
		acc: [4]I32x16
		side: [4]I32x16
		for ; i + 256 <= end; i += 256 {
			#unroll for j in 0 ..< 4 {
				byte_dot_step(&acc[j], &side[j], u8x64_load(a[i + 64 * j:]), u8x64_load(b[i + 64 * j:]), signed)
			}
		}
		#unroll for j in 0 ..< 4 {
			if i + 64 <= end {
				byte_dot_step(&acc[j], &side[j], u8x64_load(a[i:]), u8x64_load(b[i:]), signed)
				i += 64
			} else if i < end {
				byte_dot_step(&acc[j], &side[j], u8x64_masked(a[i:], end - i), u8x64_masked(b[i:], end - i), signed)
				i = end
			}
		}
		moved := 128 * i32x16_total((side[0] + side[1]) + (side[2] + side[3]))
		total += i32x16_total((acc[0] + acc[1]) + (acc[2] + acc[3]))
		when signed {
			total -= moved
		} else {
			total += moved
		}
	}
	return total
}

@(enable_target_feature = AVX512_DOT)
dot_i8_avx512 :: proc "contextless" (a: [^]i8, b: [^]i8, n: int) -> i64 {
	return byte_dot_avx512(([^]u8)(a), ([^]u8)(b), n, true)
}

@(enable_target_feature = AVX512_DOT)
dot_u8_avx512 :: proc "contextless" (a: [^]u8, b: [^]u8, n: int) -> i64 {
	return byte_dot_avx512(a, b, n, false)
}

@(enable_target_feature = AVX512_DOT)
distance_i8_avx512 :: proc "contextless" (a: [^]u8, range_a: f32, b: [^]u8, range_b: f32, dim: int) -> f32 {
	return distance_q8(dot_i8_avx512(([^]i8)(a), ([^]i8)(b), dim), range_a, range_b, dim)
}

@(enable_target_feature = AVX512_DOT)
score_i8_avx512 :: proc "contextless" (a: [^]u8, range_a: f32, b: [^]u8, range_b: f32, dim: int) -> f64 {
	return score_from_distance(distance_q8(dot_i8_avx512(([^]i8)(a), ([^]i8)(b), dim), range_a, range_b, dim))
}

@(enable_target_feature = AVX512_DOT)
qe_i8_ip_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return f32(1 - dot_i8_avx512(([^]i8)(a), ([^]i8)(b), dim))
}

@(enable_target_feature = AVX512_DOT)
qe_i8_cosine_avx512 :: proc "contextless" (a: [^]u8, na: f32, b: [^]u8, nb: f32, dim: int) -> f32 {
	return qe_int_cosine(dot_i8_avx512(([^]i8)(a), ([^]i8)(b), dim), na, nb)
}

@(enable_target_feature = AVX512_DOT)
qe_u8_ip_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return f32(1 - dot_u8_avx512(a, b, dim))
}

@(enable_target_feature = AVX512_DOT)
qe_u8_cosine_avx512 :: proc "contextless" (a: [^]u8, na: f32, b: [^]u8, nb: f32, dim: int) -> f32 {
	return qe_int_cosine(dot_u8_avx512(a, b, dim), na, nb)
}

@(enable_target_feature = AVX512_HAMMING)
hamming_avx512 :: proc "contextless" (a: [^]u64, b: [^]u64, n: int) -> u64 #no_bounds_check {
	acc0: U64x8
	acc1: U64x8
	i := 0
	for ; i + 16 <= n; i += 16 {
		acc0 += intrinsics.count_ones(intrinsics.unaligned_load((^U64x8)(a[i:])) ~ intrinsics.unaligned_load((^U64x8)(b[i:])))
		acc1 += intrinsics.count_ones(intrinsics.unaligned_load((^U64x8)(a[i + 8:])) ~ intrinsics.unaligned_load((^U64x8)(b[i + 8:])))
	}
	if i + 8 <= n {
		acc0 += intrinsics.count_ones(intrinsics.unaligned_load((^U64x8)(a[i:])) ~ intrinsics.unaligned_load((^U64x8)(b[i:])))
		i += 8
	}
	if i < n {
		mask := simd.lanes_lt(LANES8_64, U64x8(u64(n - i)))
		acc1 += intrinsics.count_ones(simd.masked_load((^U64x8)(a[i:]), U64x8{}, mask) ~ simd.masked_load((^U64x8)(b[i:]), U64x8{}, mask))
	}
	return simd.reduce_add_ordered(acc0 + acc1)
}

@(enable_target_feature = AVX512_HAMMING)
distance_bin_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f32 {
	return distance_bin(hamming_avx512(([^]u64)(a), ([^]u64)(b), bin_words(dim)), dim)
}

@(enable_target_feature = AVX512_HAMMING)
score_bin_avx512 :: proc "contextless" (a: [^]u8, _: f32, b: [^]u8, _: f32, dim: int) -> f64 {
	return score_bin(hamming_avx512(([^]u64)(a), ([^]u64)(b), bin_words(dim)), dim)
}
