package vsettype

import "base:intrinsics"

CODEC_MAGIC :: [3]u8{'E', 'V', 'S'}
CODEC_VERSION_V1 :: u8(1)
CODEC_VERSION :: u8(2)
CODEC_HEADER_MIN :: 3 + 1 + 1 + 5
CODEC_BUFFER :: 4096

Sink :: struct {
	ctx:   rawptr,
	write: proc(ctx: rawptr, data: []u8),
}

Decode_Error :: enum u8 {
	None,
	Truncated,
	Bad_Magic,
	Bad_Version,
	Bad_Header,
	Bad_Element,
	Duplicate_Name,
	Trailing_Bytes,
	Empty,
	Out_Of_Memory,
	Bad_Capacity,
	Too_Large,
	Bad_Free_List,
	Bad_Slot,
	Bad_Sequence,
	Bad_Graph,
	Bad_Link,
	Asymmetric_Link,
	Bad_Entry,
	Bad_Twin,
	Bad_Rank,
	Bad_Scope,
	Bad_Padding,
	Bad_Object,
}

Encoder :: struct {
	sink:  Sink,
	buf:   [CODEC_BUFFER]u8,
	n:     int,
	total: int,
	dry:   bool,
}

encoder_flush :: proc(e: ^Encoder) {
	if e.n > 0 {
		e.sink.write(e.sink.ctx, e.buf[:e.n])
		e.n = 0
	}
}

encoder_bytes :: proc(e: ^Encoder, data: []u8) {
	e.total += len(data)
	if e.dry {
		return
	}
	if len(data) > CODEC_BUFFER - e.n {
		encoder_flush(e)
		if len(data) >= CODEC_BUFFER {
			e.sink.write(e.sink.ctx, data)
			return
		}
	}
	copy(e.buf[e.n:], data)
	e.n += len(data)
}

varint_size :: #force_inline proc "contextless" (v: u64) -> int {
	n := 1
	for x := v; x >= 0x80; x >>= 7 {
		n += 1
	}
	return n
}

encoder_varint :: proc(e: ^Encoder, v: u64) {
	tmp: [10]u8
	n := 0
	x := v
	for x >= 0x80 {
		tmp[n] = u8(x) | 0x80
		x >>= 7
		n += 1
	}
	tmp[n] = u8(x)
	encoder_bytes(e, tmp[:n + 1])
}

encoder_f32 :: proc(e: ^Encoder, v: f32) {
	b := transmute([4]u8)u32le(transmute(u32)v)
	encoder_bytes(e, b[:])
}

quant_code :: #force_inline proc "contextless" (q: Quant) -> u8 {
	return u8(q)
}

Byte_Sink :: struct {
	out: []u8,
	n:   int,
}

byte_sink_write :: proc(ctx: rawptr, data: []u8) {
	b := (^Byte_Sink)(ctx)
	copy(b.out[b.n:], data)
	b.n += len(data)
}

Decoder :: struct {
	data: []u8,
	at:   int,
}

decoder_left :: #force_inline proc "contextless" (d: ^Decoder) -> int {
	return len(d.data) - d.at
}

decoder_take :: proc "contextless" (d: ^Decoder, n: int) -> ([]u8, bool) {
	if n < 0 || n > decoder_left(d) {
		return nil, false
	}
	out := d.data[d.at:][:n]
	d.at += n
	return out, true
}

decoder_varint :: proc "contextless" (d: ^Decoder) -> (v: u64, ok: bool) {
	shift: uint
	for i in 0 ..< 10 {
		if d.at >= len(d.data) {
			return 0, false
		}
		b := d.data[d.at]
		d.at += 1
		if i == 9 && b > 1 {
			return 0, false
		}
		v |= u64(b & 0x7F) << shift
		if b & 0x80 == 0 {
			if i > 0 && b == 0 {
				return 0, false
			}
			return v, true
		}
		shift += 7
	}
	return 0, false
}

decoder_int :: proc "contextless" (d: ^Decoder, limit: int) -> (v: int, ok: bool) {
	x, good := decoder_varint(d)
	if !good || x > u64(limit) {
		return 0, false
	}
	return int(x), true
}

decoder_f32 :: proc "contextless" (d: ^Decoder) -> (v: f32, ok: bool) {
	b, good := decoder_take(d, 4)
	if !good {
		return 0, false
	}
	return transmute(f32)u32(intrinsics.unaligned_load((^u32le)(raw_data(b)))), true
}

element_bytes_min :: proc "contextless" (stride: int, ranged: bool) -> int {
	return 1 + 1 + stride + 4 + (4 if ranged else 0) + 1
}

payload_version :: proc "contextless" (data: []u8) -> (version: u8, err: Decode_Error) {
	if len(data) < 3 {
		return 0, .Truncated
	}
	want := CODEC_MAGIC
	if data[0] != want[0] || data[1] != want[1] || data[2] != want[2] {
		return 0, .Bad_Magic
	}
	if len(data) < 4 {
		return 0, .Truncated
	}
	if data[3] != CODEC_VERSION_V1 && data[3] != CODEC_VERSION {
		return 0, .Bad_Version
	}
	return data[3], .None
}

range_valid :: #force_inline proc "contextless" (r: f32) -> bool {
	bits := transmute(u32)r
	return bits & 0x8000_0000 == 0 || (bits & 0x7F80_0000 == 0x7F80_0000 && bits & 0x7F_FFFF != 0)
}
