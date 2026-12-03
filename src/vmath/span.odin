package vmath

put_span :: #force_inline proc "contextless" (k: ^Kernel_Set, elem: Elem, metric: Metric, span: Span_Proc) {
	k[.Search].span[elem][metric] = span
}

SPAN_SLACK :: 1 + 1.0 / 524288

SPAN_CHECK_BLOCKS :: 4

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
