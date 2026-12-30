package compute

import "base:runtime"

ARENA_BLOCK :: 16 * 1024
ARENA_APART :: 4 * 1024
ARENA_ALIGN :: 16

Arena_Block :: struct {
	base: rawptr,
	size: int,
	prev: ^Arena_Block,
	next: ^Arena_Block,
}

Arena :: struct {
	blocks: ^Arena_Block,
	bump:   ^Arena_Block,
	used:   int,
	held:   int,
	limit:  int,
	spent:  bool,
}

#assert(size_of(Arena_Block) == 2 * ARENA_ALIGN)
#assert(ARENA_BLOCK >= 2 * ARENA_APART)

arena_allocator :: proc "contextless" (a: ^Arena) -> runtime.Allocator {
	return {procedure = arena_proc, data = a}
}

arena_destroy :: proc "contextless" (a: ^Arena) {
	block := a.blocks
	for block != nil {
		next := block.next
		runtime.heap_free(block.base)
		block = next
	}
	a^ = {}
}

@(private = "file")
arena_note :: proc "contextless" (a: ^Arena, change: int) {
	a.held += change
	if a.limit > 0 && a.held > a.limit {
		a.spent = true
	}
}

@(private = "file")
arena_header :: #force_inline proc "contextless" (memory: rawptr) -> ^Arena_Block {
	return (^Arena_Block)(uintptr(memory) - size_of(Arena_Block))
}

@(private = "file")
arena_block :: proc "contextless" (a: ^Arena, size, alignment: int, zero: bool) -> rawptr {
	total := size_of(Arena_Block) + size + max(alignment - ARENA_ALIGN, 0)
	base := runtime.heap_alloc(total, zero)
	if base == nil {
		a.spent = true
		return nil
	}
	mask := uintptr(max(alignment, ARENA_ALIGN) - 1)
	at := rawptr((uintptr(base) + size_of(Arena_Block) + mask) &~ mask)
	block := arena_header(at)
	block^ = {base = base, size = total, next = a.blocks}
	if a.blocks != nil {
		a.blocks.prev = block
	}
	a.blocks = block
	arena_note(a, total)
	return at
}

@(private = "file")
arena_bump :: proc "contextless" (a: ^Arena, size, alignment: int) -> rawptr {
	if a.bump == nil {
		return nil
	}
	mask := uintptr(max(alignment, 1) - 1)
	start := uintptr(a.bump) + size_of(Arena_Block)
	at := (start + uintptr(a.used) + mask) &~ mask
	end := int(at - start) + size
	if end > ARENA_BLOCK {
		return nil
	}
	a.used = end
	return rawptr(at)
}

@(private = "file")
arena_take :: proc "contextless" (a: ^Arena, size, alignment: int, zero: bool) -> rawptr {
	if size >= ARENA_APART {
		return arena_block(a, size, alignment, zero)
	}
	at := arena_bump(a, size, alignment)
	if at == nil {
		if arena_block(a, ARENA_BLOCK, ARENA_ALIGN, false) == nil {
			return nil
		}
		a.bump = a.blocks
		a.used = 0
		at = arena_bump(a, size, alignment)
		if at == nil {
			a.spent = true
			return nil
		}
	}
	if zero {
		runtime.mem_zero(at, size)
	}
	return at
}

@(private = "file")
arena_holds_apart :: proc "contextless" (a: ^Arena, memory: rawptr) -> bool {
	wanted := arena_header(memory)
	for block := a.blocks; block != nil; block = block.next {
		if block == wanted {
			return block.size != size_of(Arena_Block) + ARENA_BLOCK
		}
	}
	return false
}

@(private = "file")
arena_release :: proc "contextless" (a: ^Arena, memory: rawptr, size: int) {
	if memory == nil || (size < ARENA_APART && (size != 0 || !arena_holds_apart(a, memory))) {
		return
	}
	block := arena_header(memory)
	if block.prev != nil {
		block.prev.next = block.next
	} else {
		a.blocks = block.next
	}
	if block.next != nil {
		block.next.prev = block.prev
	}
	arena_note(a, -block.size)
	runtime.heap_free(block.base)
}

@(private = "file")
arena_resize :: proc "contextless" (a: ^Arena, memory: rawptr, old_size, size, alignment: int, zero: bool) -> rawptr {
	if memory != nil && old_size >= ARENA_APART && size >= ARENA_APART && alignment <= ARENA_ALIGN && arena_header(memory).base == rawptr(arena_header(memory)) {
		total := size_of(Arena_Block) + size
		block := (^Arena_Block)(runtime.heap_resize(arena_header(memory), total))
		if block == nil {
			a.spent = true
			return nil
		}
		change := total - block.size
		block.base = block
		block.size = total
		if block.prev != nil {
			block.prev.next = block
		} else {
			a.blocks = block
		}
		if block.next != nil {
			block.next.prev = block
		}
		arena_note(a, change)
		at := rawptr(uintptr(block) + size_of(Arena_Block))
		if zero && size > old_size {
			runtime.mem_zero(rawptr(uintptr(at) + uintptr(old_size)), size - old_size)
		}
		return at
	}
	at := arena_take(a, size, alignment, zero)
	if at != nil && memory != nil {
		runtime.mem_copy_non_overlapping(at, memory, min(old_size, size))
		arena_release(a, memory, old_size)
	}
	return at
}

@(private = "file")
arena_proc :: proc(allocator_data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	a := (^Arena)(allocator_data)
	at: rawptr
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		at = arena_take(a, size, alignment, mode == .Alloc)
	case .Resize, .Resize_Non_Zeroed:
		at = arena_resize(a, old_memory, old_size, size, alignment, mode == .Resize)
	case .Free:
		arena_release(a, old_memory, old_size)
		return nil, nil
	case .Free_All, .Query_Features, .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	if at == nil {
		return nil, .Out_Of_Memory
	}
	return ([^]byte)(at)[:size], nil
}
