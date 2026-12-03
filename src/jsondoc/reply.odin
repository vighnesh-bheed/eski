package jsondoc

import "core:mem"
import "core:mem/virtual"

Workspace :: struct {
	arena: virtual.Arena,
	allocator: mem.Allocator,
	slots: virtual.Arena,
	slot_run: []Value,
	slot_next: int,
}

WORKSPACE_SLOT_RUN :: 1024

workspace_slot :: proc(allocator: mem.Allocator) -> ^Value {
	if allocator.procedure != workspace_allocator_proc {
		slot, err := new(Value, allocator)
		return slot if err == nil else nil
	}
	space := (^Workspace)(allocator.data)
	if space.slot_next == len(space.slot_run) {
		bytes, err := virtual.arena_alloc(&space.slots, WORKSPACE_SLOT_RUN * size_of(Value), align_of(Value))
		if err != nil || len(bytes) != WORKSPACE_SLOT_RUN * size_of(Value) {
			return nil
		}
		space.slot_run = ([^]Value)(raw_data(bytes))[:WORKSPACE_SLOT_RUN]
		space.slot_next = 0
	}
	slot := &space.slot_run[space.slot_next]
	space.slot_next += 1
	return slot
}

workspace_allocator_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	arena := &(^Workspace)(data).arena
	if size > 0 && (mode == .Alloc || mode == .Alloc_Non_Zeroed) {
		bytes, err := virtual.alloc_from_memory_block(arena.curr_block, uint(size), uint(alignment), arena.default_commit_size)
		arena.total_used = arena.curr_block.used
		return bytes, err
	}
	return virtual.arena_allocator_proc(arena, mode, size, alignment, old_memory, old_size, location)
}

Reply_Kind :: enum {
	Nil, Status, Error, String, Integer, Double, Boolean, Array, Map,
}

Reply :: struct {
	kind: Reply_Kind,
	text: string,
	integer: i64,
	double: f64,
	boolean: bool,
	items: []Reply,
}

reply_error :: proc(text: string) -> Reply {
	return {kind = .Error, text = text}
}

Reply_Mode :: enum {
	Resp, Expand1, Expand,
}
