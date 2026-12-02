package vmath

import "core:simd"

put_span :: #force_inline proc "contextless" (k: ^Kernel_Set, elem: Elem, metric: Metric, span: Span_Proc) {
	k[.Search].span[elem][metric] = span
}

qe_f32_span :: #force_inline proc "contextless" (q: [^]u8, vectors: [^]u8, stride: int, n: int, dim: int, limit: f32, picks: [^]u32, dists: [^]f32, $L2: bool) -> int #no_bounds_check {
	count := 0
	for i in 0 ..< n {
		v := vectors[i * stride:]
		d: f32
		when L2 {
			d = qe_fix32(qe_f32_sum(([^]f32)(q), ([^]f32)(v), dim, true), q, v, dim, .F32)
		} else {
			d = qe_fix32(1 - qe_f32_sum(([^]f32)(q), ([^]f32)(v), dim, false), q, v, dim, .F32)
		}
		picks[count] = u32(i)
		dists[count] = d
		count += int(!(d > limit))
	}
	return count
}

SPAN_SLACK :: 1 + 1.0 / 524288

SPAN_CHECK_BLOCKS :: 4

qe_f32_l2_span_bounded :: #force_inline proc "contextless" (q: [^]u8, vectors: [^]u8, stride: int, n: int, dim: int, limit: f32, picks: [^]u32, dists: [^]f32) -> int #no_bounds_check {
	qf := ([^]f32)(q)
	r := dim & 31
	m := r & 7
	head := r - m
	mask := simd.lanes_lt(LANES8, I32x8(i32(m)))
	bound := limit * f32(SPAN_SLACK)
	count := 0
	rows: for row in 0 ..< n {
		v := vectors[row * stride:]
		s := ([^]f32)(v)
		acc0: F32x8
		acc1: F32x8
		acc2: F32x8
		acc3: F32x8
		if m != 0 {
			x := simd.masked_load((^F32x8)(qf), F32x8{}, mask)
			y := simd.masked_load((^F32x8)(s), F32x8{}, mask)
			acc0 = acc0 + qe_f32_term(x, y, true)
		}
		i := m
		if head >= 8 {
			acc1 = acc1 + qe_f32_term(f32x8_load(qf[i:]), f32x8_load(s[i:]), true)
			i += 8
		}
		if head >= 16 {
			acc2 = acc2 + qe_f32_term(f32x8_load(qf[i:]), f32x8_load(s[i:]), true)
			i += 8
		}
		if head >= 24 {
			acc3 = acc3 + qe_f32_term(f32x8_load(qf[i:]), f32x8_load(s[i:]), true)
			i += 8
		}
		blocks := 0
		for ; i < dim; i += 32 {
			acc0 = acc0 + qe_f32_term(f32x8_load(qf[i:]), f32x8_load(s[i:]), true)
			acc1 = acc1 + qe_f32_term(f32x8_load(qf[i + 8:]), f32x8_load(s[i + 8:]), true)
			acc2 = acc2 + qe_f32_term(f32x8_load(qf[i + 16:]), f32x8_load(s[i + 16:]), true)
			acc3 = acc3 + qe_f32_term(f32x8_load(qf[i + 24:]), f32x8_load(s[i + 24:]), true)
			blocks += 1
			if blocks & (SPAN_CHECK_BLOCKS - 1) == 0 && i + 32 < dim {
				if simd.reduce_add_pairs((acc0 + acc1) + (acc2 + acc3)) > bound {
					continue rows
				}
			}
		}
		sum := (acc0 + acc1) + (acc2 + acc3)
		if simd.reduce_add_pairs(sum) > bound {
			continue
		}
		d := qe_fix32(lane_sum8(sum), q, v, dim, .F32)
		picks[count] = u32(row)
		dists[count] = d
		count += int(!(d > limit))
	}
	return count
}

qe_f32_l2_span :: proc "contextless" (q: [^]u8, vectors: [^]u8, stride: int, n: int, dim: int, limit: f32, picks: [^]u32, dists: [^]f32) -> int {
	return qe_f32_l2_span_bounded(q, vectors, stride, n, dim, limit, picks, dists)
}

qe_f32_ip_span :: proc "contextless" (q: [^]u8, vectors: [^]u8, stride: int, n: int, dim: int, limit: f32, picks: [^]u32, dists: [^]f32) -> int {
	return qe_f32_span(q, vectors, stride, n, dim, limit, picks, dists, false)
}

arena_span :: proc "contextless" (a: ^Arena) -> Span_Proc {
	if a.family != .Search {
		return nil
	}
	k := &search_kernels
	if a.distance != k.distance[a.elem][a.metric] {
		return nil
	}
	return k.span[a.elem][a.metric]
}

limit_above :: proc "contextless" (x: f64) -> f32 {
	if x != x {
		return transmute(f32)u32(0x7F800000)
	}
	l := f32(x)
	if f64(l) < x {
		b := transmute(u32)l
		if l == 0 {
			return transmute(f32)u32(1)
		}
		l = transmute(f32)(b + 1 if l > 0 else b - 1)
	}
	return l
}
