package compute

import "base:runtime"
import "core:testing"

@(private = "file")
arena_test_blocks :: proc(a: ^Arena) -> (count, bytes: int) {
	for block := a.blocks; block != nil; block = block.next {
		count += 1
		bytes += block.size
	}
	return
}

@(private = "file")
arena_test_fill :: proc(bytes: []byte, seed: int) {
	for &b, i in bytes {
		b = u8(seed * 31 + i * 7 + 1)
	}
}

@(private = "file")
arena_test_holds :: proc(bytes: []byte, seed: int) -> bool {
	for b, i in bytes {
		if b != u8(seed * 31 + i * 7 + 1) {
			return false
		}
	}
	return true
}

@(test)
arena_memory_is_aligned_zeroed_and_never_shared :: proc(t: ^testing.T) {
	a: Arena
	allocator := arena_allocator(&a)
	sizes := [?]int{1, 7, 16, 48, 100, 1000, ARENA_APART - 1, ARENA_APART, 5000, 70_000}
	alignments := [?]int{1, 8, 16, 64}
	taken := make([dynamic][]byte)
	defer delete(taken)
	for round in 0 ..< 3 {
		for size in sizes {
			for alignment in alignments {
				bytes, err := runtime.mem_alloc_bytes(size, alignment, allocator)
				testing.expectf(t, err == nil && len(bytes) == size, "round %d: %d bytes were refused: %v", round, size, err)
				testing.expectf(t, uintptr(raw_data(bytes)) % uintptr(alignment) == 0, "%d bytes are not aligned to %d", size, alignment)
				clean := true
				for b in bytes {
					clean = clean && b == 0
				}
				testing.expectf(t, clean, "%d bytes aligned to %d are not zeroed", size, alignment)
				arena_test_fill(bytes, len(taken))
				append(&taken, bytes)
			}
		}
	}
	for bytes, i in taken {
		testing.expectf(t, arena_test_holds(bytes, i), "allocation %d of %d bytes was overwritten", i, len(bytes))
	}
	_, held := arena_test_blocks(&a)
	testing.expect_value(t, a.held, held)
	testing.expect(t, !a.spent)
	arena_destroy(&a)
	testing.expect_value(t, a, Arena{})
}

@(test)
arena_grows_a_large_array_in_one_block_and_gives_it_back :: proc(t: ^testing.T) {
	a: Arena
	defer arena_destroy(&a)
	values := make([dynamic]u64, arena_allocator(&a))
	for i in 0 ..< 100_000 {
		append(&values, u64(i) * 3)
	}
	intact := true
	for value, i in values {
		intact = intact && value == u64(i) * 3
	}
	testing.expect(t, intact, "growing the array lost a value")
	count, bytes := arena_test_blocks(&a)
	testing.expect_value(t, count, 2)
	testing.expect_value(t, a.held, bytes)
	delete(values)
	count, bytes = arena_test_blocks(&a)
	testing.expect_value(t, count, 1)
	testing.expect_value(t, a.held, bytes)
	testing.expect_value(t, bytes, ARENA_BLOCK + size_of(Arena_Block))
}

@(test)
arena_keeps_contents_when_memory_moves_between_blocks :: proc(t: ^testing.T) {
	a: Arena
	defer arena_destroy(&a)
	allocator := arena_allocator(&a)
	for alignment in ([]int{8, 64}) {
		bytes, err := runtime.mem_alloc_bytes(200, alignment, allocator)
		testing.expect(t, err == nil)
		arena_test_fill(bytes, 5)
		for size in ([]int{3000, 9000, 40_000, 12_000, 600}) {
			before := len(bytes)
			bytes, err = runtime.mem_resize(raw_data(bytes), before, size, alignment, allocator)
			testing.expectf(t, err == nil && len(bytes) == size, "resizing %d to %d bytes failed: %v", before, size, err)
			testing.expectf(t, uintptr(raw_data(bytes)) % uintptr(alignment) == 0, "%d bytes are not aligned to %d", size, alignment)
			testing.expectf(t, arena_test_holds(bytes[:min(before, size)], 5), "resizing %d to %d bytes lost content", before, size)
			clean := true
			for b in bytes[min(before, size):] {
				clean = clean && b == 0
			}
			testing.expectf(t, clean, "the bytes added between %d and %d are not zeroed", before, size)
			arena_test_fill(bytes, 5)
		}
		_, held := arena_test_blocks(&a)
		testing.expect_value(t, a.held, held)
	}
}

@(test)
arena_over_its_limit_is_spent_and_still_serves :: proc(t: ^testing.T) {
	a := Arena{limit = 100_000}
	defer arena_destroy(&a)
	allocator := arena_allocator(&a)
	first, _ := runtime.mem_alloc_bytes(40_000, 16, allocator)
	second, _ := runtime.mem_alloc_bytes(40_000, 16, allocator)
	testing.expect(t, first != nil && second != nil && !a.spent)
	third, _ := runtime.mem_alloc_bytes(40_000, 16, allocator)
	testing.expect(t, third != nil && a.spent, "an arena over its limit must say so and still answer")
	arena_test_fill(third, 9)
	testing.expect(t, arena_test_holds(third, 9))
	runtime.mem_free_with_size(raw_data(second), len(second), allocator)
	runtime.mem_free_with_size(raw_data(third), len(third), allocator)
	testing.expect(t, a.spent && a.held < a.limit, "an arena that was over its limit stays spent")
	kept, err := runtime.mem_alloc_bytes(100, 16, allocator)
	testing.expect(t, kept != nil && err == nil)
}

@(test)
arena_takes_back_a_block_freed_without_its_size_and_leaves_shared_ones :: proc(t: ^testing.T) {
	a: Arena
	defer arena_destroy(&a)
	allocator := arena_allocator(&a)
	shared, _ := runtime.mem_alloc_bytes(100, 16, allocator)
	first, _ := runtime.mem_alloc_bytes(ARENA_APART, 16, allocator)
	second, _ := runtime.mem_alloc_bytes(4 * ARENA_BLOCK, 64, allocator)
	third, _ := runtime.mem_alloc_bytes(70_000, 16, allocator)
	testing.expect(t, shared != nil && first != nil && second != nil && third != nil)
	arena_test_fill(shared, 3)
	arena_test_fill(third, 4)
	count, bytes := arena_test_blocks(&a)
	testing.expect_value(t, count, 4)
	for memory, i in ([][]byte{second, first}) {
		testing.expect(t, runtime.mem_free(raw_data(memory), allocator) == nil)
		count, bytes = arena_test_blocks(&a)
		testing.expect_value(t, count, 3 - i)
		testing.expect_value(t, a.held, bytes)
	}
	testing.expect(t, runtime.mem_free(raw_data(shared), allocator) == nil)
	count, bytes = arena_test_blocks(&a)
	testing.expect_value(t, count, 2)
	testing.expect_value(t, a.held, bytes)
	testing.expect(t, arena_test_holds(shared, 3) && arena_test_holds(third, 4), "freeing a block changed another one")
	again, _ := runtime.mem_alloc_bytes(200, 16, allocator)
	testing.expect(t, again != nil && arena_test_holds(shared, 3))
	testing.expect(t, runtime.mem_free(raw_data(third), allocator) == nil)
	count, bytes = arena_test_blocks(&a)
	testing.expect_value(t, count, 1)
	testing.expect_value(t, a.held, bytes)
}
