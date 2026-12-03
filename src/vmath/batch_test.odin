package vmath

import "base:runtime"
import "core:testing"

BATCH_TEST_LENGTHS :: [?]int{0, 1, 2, 3, 4, 5, 7, 8, 31, 32, 33, 100}

batch_fill :: proc(t: ^testing.T, a: ^Arena, r: ^Rng, family: Family, elem: Elem, dim: int, count: int) {
	for k in 0 ..< count {
		err: runtime.Allocator_Error
		if family == .Vector_Set {
			_, err = arena_insert(a, test_raw_vector(r, dim))
		} else {
			_, err = arena_insert_blob(a, search_random_blob(r, elem, dim, k % 3 == 0))
		}
		testing.expect_value(t, err, nil)
	}
}

batch_query :: proc(a: ^Arena, r: ^Rng, family: Family, elem: Elem, dim: int) -> (Query, bool) {
	buf, _ := query_alloc(a, context.temp_allocator)
	if family == .Vector_Set {
		return query_encode(a, test_raw_vector(r, dim), buf)
	}
	return query_encode_blob(a, search_random_blob(r, elem, dim, true), buf)
}
