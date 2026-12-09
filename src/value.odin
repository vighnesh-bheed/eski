package main

import "base:intrinsics"

Obj_Type :: enum u8 {
	String,
	List,
	Set,
	Zset,
	Hash,
	Stream,
	Vectorset,
	Json,
}

Obj_Encoding :: enum u8 {
	Raw,
	Int,
	Embstr,
	Listpack,
	Hashtable,
	Intset,
	Quicklist,
	Skiplist,
	Stream,
	Listpack_Ex,
}

FORM_NONE :: 0
FORM_INLINE :: 1
FORM_SLAB :: 9
FORM_HEAP :: 10
FORM_OBJECT :: 11
FORM_PACKED :: 12
FORM_INTSET :: 13
INLINE_BYTES :: 7

Slot_Meta :: struct {
	stamp: u16,
}

Slot_Tag :: bit_field u8 {
	key_form: u8 | 4,
	val_form: u8 | 4,
}

Val_Info :: struct #raw_union {
	enc:  Obj_Encoding,
	type: Obj_Type,
}

Key_Small :: struct #packed {
	bytes: [INLINE_BYTES]u8,
	tag:   Slot_Tag,
}

Key_Slab :: struct #packed {
	offset: u32,
	len:    u16,
	timed:  u8,
	tag:    Slot_Tag,
}

Key_Handle :: struct #raw_union {
	bits:  u64,
	small: Key_Small,
	slab:  Key_Slab,
	heap:  bit_field u64 {
		addr:  uintptr | 48,
		timed: u8      | 8,
	},
}

Val_Small :: struct #packed {
	bytes: [INLINE_BYTES]u8,
	tally: u8,
}

Val_Slab :: struct #packed {
	offset: u32,
	len:    u16,
	info:   Val_Info,
	tally:  u8,
}

Val_Handle :: struct #raw_union {
	bits:  u64,
	small: Val_Small,
	slab:  Val_Slab,
	ref:   bit_field u64 {
		addr: uintptr | 48,
	},
}

Slot :: struct {
	meta: Slot_Meta,
	key:  Key_Handle,
	val:  Val_Handle,
}

Big_Str :: struct {
	data: [^]u8,
	len:  u32,
	cap:  u32,
}

KEY_CMP_MASK :: u64(0x0FFF_FFFF_FFFF_FFFF)
KEY_TIMED :: u8(1)
DEADLINE_BYTES :: 8
TALLY_SHIFT :: 56
MAX_EXPIRE_MS :: i64(1 << 48) - 1

#assert(size_of(Slot_Meta) == 2)
#assert(size_of(Slot_Tag) == 1)
#assert(size_of(Val_Info) == 1)
#assert(size_of(Obj_Type) == size_of(Val_Info) && len(Obj_Type) <= 1 << (8 * size_of(Val_Info)))
#assert(size_of(Obj_Encoding) == size_of(Val_Info) && len(Obj_Encoding) <= 1 << (8 * size_of(Val_Info)))
#assert(size_of(Key_Handle) == 8)
#assert(size_of(Val_Handle) == 8)
#assert(size_of(Key_Small) == 8 && size_of(Key_Slab) == 8)
#assert(size_of(Val_Small) == 8 && size_of(Val_Slab) == 8)
#assert(offset_of(Key_Small, tag) == 7 && offset_of(Key_Slab, tag) == 7)
#assert(offset_of(Key_Slab, timed) == 6)
#assert(offset_of(Val_Small, tally) == 7 && offset_of(Val_Slab, tally) == 7)
#assert(offset_of(Val_Slab, info) == 6)
#assert(size_of(Slot_Meta) + size_of(Key_Handle) + size_of(Val_Handle) == 18)
#assert(size_of(Big_Str) == 16)
#assert(FORM_PACKED == FORM_OBJECT + 1 && FORM_INTSET == FORM_PACKED + 1 && FORM_INTSET < 1 << 4)

pack_small :: #force_inline proc "contextless" (b: []u8) -> u64 #no_bounds_check {
	n := len(b)
	p := raw_data(b)
	switch {
	case n >= 4:
		lo := u64(intrinsics.unaligned_load((^u32)(p)))
		hi := u64(intrinsics.unaligned_load((^u32)(&p[n - 4])))
		return lo | (hi << (u64(n - 4) * 8))
	case n > 0:
		return u64(p[0]) | (u64(p[n >> 1]) << (u64(n >> 1) * 8)) | (u64(p[n - 1]) << (u64(n - 1) * 8))
	}
	return 0
}

value_type :: #force_inline proc "contextless" (form: u8, v: Val_Handle) -> Obj_Type {
	return v.slab.info.type if form >= FORM_OBJECT else .String
}

string_encoding_of :: proc "contextless" (v: []u8) -> Obj_Encoding {
	if len(v) <= 20 {
		if _, ok := parse_i64(v); ok {
			return .Int
		}
	}
	if len(v) <= EMBEDDED_STRING_MAX {
		return .Embstr
	}
	return .Raw
}

small_encoding :: #force_inline proc "contextless" (v: []u8) -> Obj_Encoding {
	if _, ok := parse_i64(v); ok {
		return .Int
	}
	return .Embstr
}

encoding_name :: proc "contextless" (enc: Obj_Encoding) -> string {
	switch enc {
	case .Raw:
		return "raw"
	case .Int:
		return "int"
	case .Embstr:
		return "embstr"
	case .Listpack:
		return "listpack"
	case .Hashtable:
		return "hashtable"
	case .Intset:
		return "intset"
	case .Quicklist:
		return "quicklist"
	case .Skiplist:
		return "skiplist"
	case .Stream:
		return "stream"
	case .Listpack_Ex:
		return "listpackex"
	}
	return "raw"
}

type_name :: proc "contextless" (t: Obj_Type) -> string {
	switch t {
	case .String:
		return "string"
	case .List:
		return "list"
	case .Set:
		return "set"
	case .Zset:
		return "zset"
	case .Hash:
		return "hash"
	case .Stream:
		return "stream"
	case .Vectorset:
		return "vectorset"
	case .Json:
		return "ReJSON-RL"
	}
	return "none"
}
