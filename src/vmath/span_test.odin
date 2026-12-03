package vmath

import "core:log"
import "core:math"
import "core:testing"

SPAN_ROWS :: 97

@(test)
span_gives_the_kernel_distance_for_every_vector_it_passes :: proc(t: ^testing.T) {
	r: Rng
	rng_seed(&r, 4711)
	cpu := cpu_detect()
	checked, passed, levels := 0, 0, 0
	for level in Level {
		if !level_supported(level, cpu) {
			continue
		}
		levels += 1
		set := kernel_set(level)
		for metric in Metric {
			span := set[.Search].span[.F32][metric]
			kernel := set[.Search].distance[.F32][metric]
			if !testing.expectf(t, span != nil, "%v %v has no span", level, metric) {
				continue
			}
			for dim in TEST_DIMS {
				stride := elem_vector_bytes(.F32, dim)
				rows := make([]u8, SPAN_ROWS * stride, context.temp_allocator)
				for i in 0 ..< SPAN_ROWS {
					blob := search_random_blob(&r, .F32, dim, i % 9 == 4)
					row := rows[i * stride:(i + 1) * stride]
					search_encode(.F32, metric, blob, row)
					scale: f32 = 1
					switch i % 16 {
					case 3:
						scale = 1e-20
					case 6:
						scale = 3e-23
					case 10:
						scale = 1e18
					case 13:
						scale = 4e18
					}
					if scale != 1 && metric == .L2 {
						values := ([^]f32)(raw_data(row))
						for j in 0 ..< dim {
							values[j] *= scale
						}
					}
				}
				qb := search_random_blob(&r, .F32, dim, false)
				q := make([]u8, stride, context.temp_allocator)
				search_encode(.F32, metric, qb, q)
				want := make([]f32, SPAN_ROWS, context.temp_allocator)
				for i in 0 ..< SPAN_ROWS {
					want[i] = kernel(raw_data(q), 0, raw_data(rows[i * stride:]), 0, dim)
				}
				picks := make([]u32, SPAN_ROWS, context.temp_allocator)
				dists := make([]f32, SPAN_ROWS, context.temp_allocator)
				limits := make([dynamic]f32, context.temp_allocator)
				append(&limits, math.inf_f32(1), want[SPAN_ROWS / 2], want[3], 0, math.inf_f32(-1), math.nan_f32(), max(f32), min(f32), 1e-45, transmute(f32)u32(0x80000000))
				for at in ([]int{0, 7, 20, 41, 60, 88}) {
					if want[at] == want[at] {
						append(&limits, math.nextafter(want[at], math.inf_f32(1)), math.nextafter(want[at], math.inf_f32(-1)))
						append(&limits, want[at] * (1 - 1.0 / 1048576), want[at] * (1 + 1.0 / 1048576), want[at] * (1 - 1.0 / 262144), want[at] * (1 + 1.0 / 262144))
					}
				}
				for limit in limits {
					n := span(raw_data(q), raw_data(rows), stride, SPAN_ROWS, dim, limit, raw_data(picks), raw_data(dists))
					at := 0
					for i in 0 ..< SPAN_ROWS {
						if want[i] > limit {
							continue
						}
						if !testing.expectf(t, at < n && int(picks[at]) == i, "%v %v dim %d limit %v: row %d is missing", level, metric, dim, limit, i) {
							break
						}
						testing.expectf(t, transmute(u32)dists[at] == transmute(u32)want[i], "%v %v dim %d row %d: span %v, kernel %v", level, metric, dim, i, dists[at], want[i])
						at += 1
					}
					testing.expectf(t, at == n, "%v %v dim %d limit %v: %d rows passed, %d expected", level, metric, dim, limit, n, at)
					checked += SPAN_ROWS
					passed += n
				}
				near := want[SPAN_ROWS / 3]
				if metric == .L2 && near == near && near > 0 && near < max(f32) {
					below := 0
					for i in 0 ..< SPAN_ROWS {
						if !(want[i] > near) {
							below += 1
						}
					}
					testing.expect_value(t, span(raw_data(q), raw_data(rows), stride, SPAN_ROWS, dim, near, raw_data(picks), raw_data(dists)), below)
				}
				free_all(context.temp_allocator)
			}
		}
	}
	log.infof("%d levels: %d span distances against the kernel, %d passed a limit", levels, checked, passed)
	testing.expect(t, checked > 0 && passed > 0 && passed < checked)
}

@(test)
span_is_dropped_when_the_kernel_is_replaced :: proc(t: ^testing.T) {
	set := kernel_set(.Base)
	testing.expect(t, set[.Search].span[.F32][.L2] != nil)
	put(&set, .Search, .F32, .L2, qe_f32_ip)
	testing.expect(t, set[.Search].span[.F32][.L2] == nil)
	testing.expect(t, set[.Search].span[.F64][.L2] == nil)
	testing.expect(t, set[.Vector_Set].span[.F32][.Cosine] == nil)
}

@(test)
limit_above_never_rounds_below :: proc(t: ^testing.T) {
	values := [?]f64{0, 1, -1, 0.1, -0.1, 2.5, 1e-50, -1e-50, 1e300, -1e300, 16777217, -16777217, math.inf_f64(1), math.inf_f64(-1), 3.4028234663852886e38, 3.5e38}
	for x in values {
		l := limit_above(x)
		testing.expectf(t, f64(l) >= x, "%v became %v", x, l)
		if f64(f32(x)) == x {
			testing.expectf(t, transmute(u32)l == transmute(u32)f32(x) || x == 0, "%v is a float32 and became %v", x, l)
		}
	}
	testing.expect(t, limit_above(math.nan_f64()) == math.inf_f32(1))
}
