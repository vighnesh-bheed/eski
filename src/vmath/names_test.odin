package vmath

import "core:testing"

@(test)
names_match_the_search_spellings :: proc(t: ^testing.T) {
	spellings := [?]struct {
		name: string,
		elem: Elem,
	}{{"float32", .F32}, {"FLOAT64", .F64}, {"Float16", .F16}, {"bfloat16", .BF16}, {"INT8", .Int8}, {"uint8", .U8}}
	for s in spellings {
		elem, known := search_elem_named(s.name)
		testing.expect(t, known && elem == s.elem)
	}
	for name in ([?]string{"", "BIN", "FLOAT128", "float32 "}) {
		_, known := search_elem_named(name)
		testing.expect(t, !known)
	}
	for metric in Metric {
		found, known := search_metric_named(metric_name(metric))
		testing.expect(t, known && found == metric)
	}
	_, known := search_metric_named("HAMMING")
	testing.expect(t, !known)
	testing.expect_value(t, search_type_name(.Bin), "")
	testing.expect_value(t, search_type_name(.BF16), "BFLOAT16")
	testing.expect_value(t, elem_name(.Int8), "int8")
	testing.expect_value(t, elem_name(Elem(99)), "")
	for elem in Elem {
		for metric in Metric {
			testing.expect_value(t, family_supports(.Vector_Set, elem, metric), elem in VSET_ELEMS && metric == .Cosine)
			testing.expect_value(t, family_supports(.Search, elem, metric), elem in SEARCH_ELEMS)
		}
	}
	testing.expect(t, !family_supports(.Search, Elem(99), .L2) && !family_supports(.Search, .F32, Metric(9)))
}
