package vmath

import "core:log"
import "core:testing"

LEVEL_TOLERANCE :: 128.0 / 8388608.0
LEVEL_PAIRS :: 6

level_close :: proc(a: f64, b: f64) -> bool {
	if same_f64(a, b) {
		return true
	}
	if a != a || b != b {
		return false
	}
	return abs(a - b) <= LEVEL_TOLERANCE * max(1, abs(a), abs(b))
}

level_operands :: proc(r: ^Rng, family: Family, elem: Elem, metric: Metric, dim: int) -> (data: []u8, aux: f32) {
	if family == .Search {
		blob := search_random_blob(r, elem, dim, false)
		data = make([]u8, len(blob), context.temp_allocator)
		aux = search_encode(elem, metric, blob, data)
		return
	}
	data = make([]u8, elem_vector_bytes(elem, dim), context.temp_allocator)
	_, aux = encode(elem, test_raw_vector(r, dim), data)
	return
}

@(test)
kernel_levels_agree_with_the_scalar_level :: proc(t: ^testing.T) {
	r: Rng
	rng_seed(&r, 73)
	base := kernel_set(.Base)
	exact, close, differed, scores, levels := 0, 0, 0, 0, 0
	choices := test_choices()
	defer delete(choices)
	for choice in choices {
		if choice.level == .Base {
			continue
		}
		levels += 1
		set := kernel_set(choice.level, choice.extensions)
		for family in Family {
			for elem in Elem {
				for metric in Metric {
					if !family_supports(family, elem, metric) {
						continue
					}
					identical := family == .Search || elem != .F32
					for dim in TEST_DIMS {
						for _ in 0 ..< LEVEL_PAIRS {
							a, aux_a := level_operands(&r, family, elem, metric, dim)
							b, aux_b := level_operands(&r, family, elem, metric, dim)
							want := base[family].distance[elem][metric](raw_data(a), aux_a, raw_data(b), aux_b, dim)
							got := set[family].distance[elem][metric](raw_data(a), aux_a, raw_data(b), aux_b, dim)
							if identical {
								testing.expectf(t, transmute(u32)got == transmute(u32)want, "%v %v %v %v dim %d distance %v against the scalar level %v", choice, family, elem, metric, dim, got, want)
							} else {
								testing.expectf(t, level_close(f64(got), f64(want)), "%v %v %v %v dim %d distance %v against the scalar level %v", choice, family, elem, metric, dim, got, want)
								if transmute(u32)got != transmute(u32)want {
									differed += 1
								}
							}
							if score := base[family].score[elem][metric]; score != nil && set[family].score[elem][metric] != nil {
								sw := score(raw_data(a), aux_a, raw_data(b), aux_b, dim)
								sg := set[family].score[elem][metric](raw_data(a), aux_a, raw_data(b), aux_b, dim)
								testing.expectf(t, same_f64(sg, sw), "%v %v %v %v dim %d score %v against the scalar level %v", choice, family, elem, metric, dim, sg, sw)
								scores += 1
							}
							if identical {
								exact += 1
							} else {
								close += 1
							}
						}
						free_all(context.temp_allocator)
					}
				}
			}
		}
	}
	log.infof("%d kernel choices above the scalar one: %d distances identical, %d within the tolerance of which %d not identical, %d scores identical", levels, exact, close, differed, scores)
	testing.expect(t, levels == 0 || exact > 0 && close > 0)
}
