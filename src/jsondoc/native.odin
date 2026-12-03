package jsondoc

import "core:mem"
import "core:unicode/utf8"
import "../rdb"

Native_Sink :: struct {
	data: rawptr,
	write: proc (data: rawptr, bytes: []u8),
}

native_write_word :: proc (sink: Native_Sink, word: u64) {
	bytes: [8]u8
	for &byte, i in bytes {
		byte = u8(word >> (8 * uint(i)))
	}
	sink.write(sink.data, bytes[:])
}

native_write_text :: proc (sink: Native_Sink, text: string) {
	native_write_word(sink, u64(len(text)))
	sink.write(sink.data, transmute([]u8)text)
}

Native_Reader :: struct {
	rdb: ^rdb.Reader,
	end: i64,
	allocator: mem.Allocator,
	reserve: int,
}

native_remaining :: proc(r: ^Native_Reader) -> i64 {
	return r.end - rdb.reader_offset(r.rdb)
}

native_read_text :: proc(r: ^Native_Reader) -> (string, bool) {
	if native_remaining(r) < 8 {
		return "", false
	}
	size, ok := rdb.get_ms(r.rdb)
	if !ok {
		return "", false
	}
	return native_read_text_sized(r, size)
}

native_read_text_sized :: proc(r: ^Native_Reader, size: i64) -> (string, bool) {
	if size < 0 || size > MAX_TEXT_BYTES || size > native_remaining(r) {
		return "", false
	}
	if size == 0 {
		return "", true
	}
	bytes, err := make([]u8, int(size), r.allocator)
	if err != nil {
		return "", false
	}
	if !rdb.take_into(r.rdb, raw_data(bytes), len(bytes)) || !utf8.valid_string(string(bytes)) {
		delete(bytes, r.allocator)
		return "", false
	}
	return string(bytes), true
}

Native_Scalars :: enum {
	Failed, Packed, Stopped,
}

Native_Pending :: struct {
	tag: u8,
	sized: bool,
	size: i64,
}
