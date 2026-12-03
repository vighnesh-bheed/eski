package vsettype

import "base:intrinsics"
import "../hnsw"
import "../vfilter"
import "../vmath"

CODEC_SCOPED :: u8(0x01)
CODEC_RANKS :: u8(0x02)
CODEC_TWINS :: u8(0x04)
CODEC_FLAGS :: CODEC_SCOPED | CODEC_RANKS | CODEC_TWINS
CODEC_M_LIMIT :: 4096
CODEC_COPIES_LIMIT :: int(SHARED_PART_LIMIT)
CODEC_UID_LIMIT :: u64(1) << 63
RESERVE_FACTOR :: 64
RESERVE_FLOOR :: 16
RESERVE_SLOT_BYTES :: 64
RESERVE_ELEMENT_BYTES :: 16
RESERVE_NODE_BYTES :: 64
RESERVE_POOL_WORDS :: 256

Reserve_Costs :: struct {
	slot:    int,
	element: int,
	node:    int,
	pool:    int,
}

RESERVE_COSTS :: Reserve_Costs{slot = RESERVE_SLOT_BYTES, element = RESERVE_ELEMENT_BYTES, node = RESERVE_NODE_BYTES, pool = RESERVE_POOL_WORDS}

Elem_Rank :: struct {
	slot:   u32,
	copies: u32,
	rank:   u32,
}

encoder_u8 :: proc(e: ^Encoder, v: u8) {
	b := [1]u8{v}
	encoder_bytes(e, b[:])
}

encoder_u64le :: proc(e: ^Encoder, v: u64) {
	b := transmute([8]u8)u64le(v)
	encoder_bytes(e, b[:])
}

encoder_id :: proc(e: ^Encoder, v: u32, width: int) {
	b: [4]u8
	for i in 0 ..< width {
		b[i] = u8(v >> (8 * uint(i)))
	}
	encoder_bytes(e, b[:width])
}

encoder_zeros :: proc(e: ^Encoder, n: int) {
	zero: [64]u8
	for left := n; left > 0; {
		k := min(left, len(zero))
		encoder_bytes(e, zero[:k])
		left -= k
	}
}

decoder_u8 :: proc "contextless" (d: ^Decoder) -> (v: u8, ok: bool) {
	if d.at >= len(d.data) {
		return 0, false
	}
	v = d.data[d.at]
	d.at += 1
	return v, true
}

decoder_u64le :: proc "contextless" (d: ^Decoder) -> (v: u64, ok: bool) {
	b, good := decoder_take(d, 8)
	if !good {
		return 0, false
	}
	return u64(intrinsics.unaligned_load((^u64le)(raw_data(b)))), true
}

decoder_id :: proc "contextless" (d: ^Decoder, width: int) -> (v: u32, ok: bool) {
	b, good := decoder_take(d, width)
	if !good {
		return 0, false
	}
	for i in 0 ..< width {
		v |= u32(b[i]) << (8 * uint(i))
	}
	return v, true
}

cap_limit :: #force_inline proc "contextless" (n: int) -> int {
	return max(RESERVE_FLOOR, 2 * n)
}

element_write :: proc(e: ^Encoder, p: ^Part_Head, slot: u32, id: u32, seq: u64, width: int) {
	a := &p.arena
	el := &p.elements[slot]
	encoder_id(e, id, width)
	encoder_varint(e, seq)
	encoder_varint(e, u64(el.len))
	encoder_bytes(e, el.name[:el.len])
	encoder_bytes(e, vmath.arena_bytes(a, slot))
	encoder_f32(e, vmath.arena_norm(a, slot))
	if a.elem == .Int8 {
		encoder_f32(e, vmath.arena_range(a, slot))
	}
	if el.attr.blob == nil {
		encoder_varint(e, 0)
	} else {
		text := vfilter.attribute_text(el.attr)
		encoder_varint(e, u64(len(text)) + 1)
		encoder_bytes(e, transmute([]u8)text)
	}
}

restore_reason :: proc "contextless" (f: hnsw.Restore_Fault) -> Decode_Error {
	switch f {
	case .None:
		return .None
	case .Out_Of_Memory:
		return .Out_Of_Memory
	case .Level, .Degree, .Counts:
		return .Bad_Graph
	case .Link_Range, .Link_Self, .Link_Repeat, .Link_Target:
		return .Bad_Link
	case .Asymmetric:
		return .Asymmetric_Link
	case .Entry:
		return .Bad_Entry
	case .Twin_Prev, .Twin_Fork, .Twin_Cycle, .Twin_Table:
		return .Bad_Twin
	}
	return .Bad_Graph
}

Fill_Target :: struct {
	core:  bool,
	ni:    Name_Index,
	ranks: ^[dynamic]Elem_Rank,
}

fill_tail :: proc "contextless" (d: ^Decoder) -> Decode_Error {
	pad, ok := decoder_varint(d)
	if !ok {
		return .Truncated
	}
	if pad > u64(decoder_left(d)) {
		return .Truncated
	}
	bytes, _ := decoder_take(d, int(pad))
	for b in bytes {
		if b != 0 {
			return .Bad_Padding
		}
	}
	if decoder_left(d) != 0 {
		return .Trailing_Bytes
	}
	return .None
}
