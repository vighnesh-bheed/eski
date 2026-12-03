package vmath

import "base:runtime"
import "core:testing"

@(test)
arena_rejects_invalid_shapes :: proc(t: ^testing.T) {
	a: Arena
	testing.expect_value(t, arena_init(&a, .F32, .Cosine, 0), runtime_invalid())
	testing.expect_value(t, arena_init(&a, .F32, .Cosine, DIM_MAX + 1), runtime_invalid())
	testing.expect_value(t, arena_init(&a, .Int8, .Cosine, 4, context.allocator, -1), runtime_invalid())
	testing.expect_value(t, arena_init(&a, .Bin, .Cosine, DIM_MAX), nil)
	arena_destroy(&a)
}

runtime_invalid :: proc() -> runtime.Allocator_Error {
	return .Invalid_Argument
}

@(test)
arena_growth_doubles_and_keeps_data :: proc(t: ^testing.T) {
	r: Rng
	rng_seed(&r, 31)
	for elem in VSET_ELEMS {
		dim := 33
		a: Arena
		testing.expect_value(t, arena_init(&a, elem, .Cosine, dim), nil)
		inputs := make([][]f32, 1000, context.temp_allocator)
		expected := make([][]u8, 1000, context.temp_allocator)
		caps := make([dynamic]u32, context.temp_allocator)
		for i in 0 ..< 1000 {
			inputs[i] = test_raw_vector(&r, dim)
			expected[i] = make([]u8, elem_vector_bytes(elem, dim), context.temp_allocator)
			encode(elem, inputs[i], expected[i])
			before := a.cap
			slot, err := arena_insert(&a, inputs[i])
			testing.expect_value(t, err, nil)
			testing.expect_value(t, slot, u32(i))
			if a.cap != before {
				append(&caps, a.cap)
			}
		}
		testing.expect_value(t, len(caps), 11)
		for c, i in caps {
			testing.expect_value(t, c, u32(1) << uint(i))
		}
		for i in 0 ..< 1000 {
			testing.expectf(t, string(arena_bytes(&a, u32(i))) == string(expected[i]), "%v slot %d changed across growth", elem, i)
			testing.expect_value(t, arena_norm(&a, u32(i)), l2_norm(inputs[i]))
		}
		testing.expect_value(t, a.live, u32(1000))
		arena_destroy(&a)
	}
}

@(test)
arena_footprint_per_slot :: proc(t: ^testing.T) {
	for elem in VSET_ELEMS {
		for dim in TEST_DIMS {
			a: Arena
			testing.expect_value(t, arena_init(&a, elem, .Cosine, dim, context.allocator, 1024), nil)
			testing.expect_value(t, arena_slot_bytes(&a), slot_bytes(elem, dim))
			testing.expect_value(t, arena_footprint(&a), arena_layout(elem, dim, 1024).size)
			extra := arena_footprint(&a) - 1024 * slot_bytes(elem, dim)
			testing.expectf(t, extra >= 0 && extra < size_of(f32), "%v dim %d block carries %d bytes beyond its slots", elem, dim, extra)
			arena_destroy(&a)
		}
	}
	testing.expect_value(t, slot_bytes(.F32, 300) - elem_vector_bytes(.F32, 300), 4)
	testing.expect_value(t, slot_bytes(.Int8, 300) - elem_vector_bytes(.Int8, 300), 8)
	testing.expect_value(t, slot_bytes(.Bin, 300) - elem_vector_bytes(.Bin, 300), 4)
}

@(test)
arena_free_list_reuses_in_place :: proc(t: ^testing.T) {
	r: Rng
	rng_seed(&r, 32)
	for elem in VSET_ELEMS {
		a: Arena
		testing.expect_value(t, arena_init(&a, elem, .Cosine, 8), nil)
		for _ in 0 ..< 16 {
			_, err := arena_insert(&a, test_raw_vector(&r, 8))
			testing.expect_value(t, err, nil)
		}
		keep := make([]u8, a.stride, context.temp_allocator)
		copy(keep, arena_bytes(&a, 7))
		keep_norm := arena_norm(&a, 7)
		cap_before := a.cap
		block_before := a.block
		arena_free(&a, 5)
		arena_free(&a, 9)
		arena_free(&a, 2)
		testing.expect_value(t, a.live, u32(13))
		order := []u32{2, 9, 5}
		for want in order {
			slot, err := arena_insert(&a, test_raw_vector(&r, 8))
			testing.expect_value(t, err, nil)
			testing.expect_value(t, slot, want)
		}
		testing.expect_value(t, a.cap, cap_before)
		testing.expect(t, a.block == block_before)
		testing.expect_value(t, a.high, u32(16))
		testing.expect_value(t, a.free, NIL_SLOT)
		testing.expect(t, string(arena_bytes(&a, 7)) == string(keep))
		testing.expect_value(t, arena_norm(&a, 7), keep_norm)
		next, err := arena_alloc(&a)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, next, u32(16))
		testing.expect_value(t, a.cap, u32(32))
		arena_destroy(&a)
	}
}

@(test)
arena_double_free_is_an_error :: proc(t: ^testing.T) {
	r: Rng
	rng_seed(&r, 34)
	for elem in VSET_ELEMS {
		a: Arena
		testing.expect_value(t, arena_init(&a, elem, .Cosine, 5), nil)
		for _ in 0 ..< 10 {
			_, err := arena_insert(&a, test_raw_vector(&r, 5))
			testing.expect_value(t, err, nil)
		}
		testing.expect_value(t, arena_free(&a, 3), Free_Error.None)
		testing.expect_value(t, arena_free(&a, 3), Free_Error.Already_Free)
		testing.expect_value(t, arena_free(&a, 7), Free_Error.None)
		testing.expect_value(t, arena_free(&a, 3), Free_Error.Already_Free)
		testing.expect_value(t, arena_free(&a, 7), Free_Error.Already_Free)
		testing.expect_value(t, arena_free(&a, 10), Free_Error.Invalid_Slot)
		testing.expect_value(t, arena_free(&a, NIL_SLOT), Free_Error.Invalid_Slot)
		testing.expect_value(t, a.live, u32(8))
		testing.expect(t, !arena_is_live(&a, 3) && !arena_is_live(&a, 7) && arena_is_live(&a, 4))
		s1, _ := arena_alloc(&a)
		s2, _ := arena_alloc(&a)
		testing.expect_value(t, s1, u32(7))
		testing.expect_value(t, s2, u32(3))
		testing.expect(t, arena_is_live(&a, 3) && arena_is_live(&a, 7))
		testing.expect_value(t, a.free, NIL_SLOT)
		for slot in 0 ..< u32(10) {
			testing.expect_value(t, arena_free(&a, slot), Free_Error.None)
		}
		for slot in 0 ..< u32(10) {
			testing.expect_value(t, arena_free(&a, slot), Free_Error.Already_Free)
		}
		testing.expect_value(t, a.live, u32(0))
		for want := 9; want >= 0; want -= 1 {
			slot, err := arena_alloc(&a)
			testing.expect_value(t, err, nil)
			testing.expect_value(t, slot, u32(want))
		}
		arena_destroy(&a)
	}
}
