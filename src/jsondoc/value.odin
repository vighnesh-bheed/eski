package jsondoc

import "core:mem"

MAX_TEXT_BYTES :: 512 * 1024 * 1024
MAX_ITEMS :: 16 * 1024 * 1024
MAX_DEPTH :: 127
MAX_PATH_STEPS :: 1024
MAP_MEMBERS :: 16
INLINE_TEXT :: 8

OUT_OF_MEMORY :: "ERR out of memory"
SIZE_LIMIT :: "ERR JSON size limit exceeded"
DEPTH_LIMIT :: "ERR recursion limit exceeded"

Null :: struct {}

MEMBER_LONG :: 0xffff
MEMBER_EDITED_LONG :: MEMBER_LONG - 1
edit_allocator: mem.Allocator_Proc
edit_name_length: proc "contextless" (name: rawptr) -> int

edit_layout :: #force_inline proc "contextless" (allocator: mem.Allocator) -> bool {
	return edit_allocator != nil && allocator.procedure == edit_allocator
}

PACKED_WORDS :: 9
PACKED_ITEMS :: 4096

Packed :: struct {
	count: u32,
	width: u8,
	tag: u8,
	spare: u16,
}

packed_bytes :: #force_inline proc "contextless" (count, width: int) -> int {
	return size_of(Packed) + count * width
}

packed_data :: #force_inline proc "contextless" (p: ^Packed) -> [^]u8 {
	return ([^]u8)(uintptr(p) + size_of(Packed))
}

Packed_Plan :: struct {
	tag: u8,
	started, mixed, wide, widest: bool,
	lo, hi: i64,
}

half_exact :: #force_inline proc "contextless" (bits: u64) -> bool {
	if bits << 1 == 0 {
		return true
	}
	exponent := int((bits >> 52) & 0x7ff) - 1023
	return -14 <= exponent && exponent <= 15 && bits & (1 << 42 - 1) == 0
}

half_pack :: #force_inline proc "contextless" (bits: u64) -> u16 {
	sign := u16(bits >> 63) << 15
	if bits << 1 == 0 {
		return sign
	}
	exponent := u16(int((bits >> 52) & 0x7ff) - 1023 + 15)
	return sign | exponent << 10 | u16((bits >> 42) & 1023)
}

half_unpack :: #force_inline proc "contextless" (half: u16) -> u64 {
	sign := u64(half >> 15) << 63
	if half << 1 == 0 {
		return sign
	}
	exponent := u64(int((half >> 10) & 31) - 15 + 1023)
	return sign | exponent << 52 | u64(half & 1023) << 42
}

Held_Proc :: #type proc "contextless" (p: rawptr, size: int) -> int

@(thread_local)
debug_held: Held_Proc

@(thread_local)
debug_path: bool

@(thread_local)
debug_editing: bool

Swap_Result :: enum {
	Skipped, Done, Failed,
}

block_footprint :: proc "contextless" (size, limit: int) -> int {
	return 0 if size > limit else (size + 7) &~ 7
}

free_node :: proc(p: ^$T, allocator: mem.Allocator) {
	mem.free_with_size(p, size_of(T), allocator)
}

member_charge :: proc "contextless" (name: string) -> int {
	return 8 + len(name)
}

copy_text :: proc(s: string, allocator: mem.Allocator) -> (string, bool) {
	if len(s) == 0 {
		return "", true
	}
	buf, err := make([]u8, len(s), allocator)
	if err != nil {
		return "", false
	}
	copy(buf, s)
	return string(buf), true
}

free_text :: proc(s: string, allocator: mem.Allocator) {
	if len(s) > 0 {
		delete(s, allocator)
	}
}

counts_capacity :: proc(need, capacity: int) -> int {
	if need <= capacity {
		return capacity
	}
	return max(need, min(MAX_ITEMS, max(4, capacity * 2)))
}

edit_capacity :: proc(need, capacity: int) -> int {
	if need <= capacity {
		return capacity
	}
	return max(need, min(MAX_ITEMS, capacity + max(2, capacity / 2)))
}
