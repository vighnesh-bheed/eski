package changelog

import "core:encoding/endian"

Epoch :: [16]u8

Version :: enum u8 {
	Plain = 1,
	Scoped = 2,
}

Epoch_Info :: struct {
	epoch: Epoch,
	version: Version,
	flags: u8,
}

Cursor :: struct {
	epoch: Epoch,
	position: u64,
}

Record :: struct {
	cursor: Cursor,
	db: i32,
	payload: []u8,
}

Status :: enum {
	Ok,
	End,
	Offline,
	Missing,
	Invalid,
	Corrupt,
	Incomplete,
	Wrong_Epoch,
	Stale,
	Ahead,
	Too_Large,
	IO,
	Unsupported,
	Ended,
}

MAX_PAYLOAD :: 1 << 30

SEGMENT_HEADER_SIZE :: 36

FRAME_HEADER_SIZE :: 28

@(private)
EPOCH_HEADER_SIZE :: 28

@(private)
SCOPED_EPOCH_SIZE :: 32

@(private)
SCOPED_SEGMENT_FIXED :: 40

@(private)
MAGIC_SIZE :: 8

@(private)
SEGMENT_MAGIC := [Version]string {
	.Plain  = "ESKICS01",
	.Scoped = "ESKICS02",
}

@(private)
EPOCH_MAGIC := [Version]string {
	.Plain  = "ESKICE01",
	.Scoped = "ESKICE02",
}

@(private)
FRAME_MAGIC :: 0x31464c43

@(private)
crc_table := make_crc_table()

@(private)
make_crc_table :: proc "contextless" () -> (table: [256]u32) {
	for &entry, i in table {
		crc := u32(i)
		for _ in 0 ..< 8 {
			crc = (crc >> 1) ~ (0x82f63b78 if crc & 1 != 0 else 0)
		}
		entry = crc
	}
	return
}

crc32c :: proc(data: []u8) -> u32 {
	crc := max(u32)
	for byte in data {
		crc = (crc >> 8) ~ crc_table[u8(crc) ~ byte]
	}
	return ~crc
}

@(private)
magic_version :: proc(data: []u8, magics: ^[Version]string) -> (Version, Status) {
	if len(data) < MAGIC_SIZE {
		return .Plain, .Corrupt
	}
	text := string(data[:MAGIC_SIZE])
	for magic, version in magics {
		if text == magic {
			return version, .Ok
		}
	}
	digits := text[MAGIC_SIZE - 2:]
	numbered := digits[0] >= '0' && digits[0] <= '9' && digits[1] >= '0' && digits[1] <= '9'
	return .Plain, .Unsupported if numbered && text[:MAGIC_SIZE - 2] == magics[.Plain][:MAGIC_SIZE - 2] else .Corrupt
}

@(private)
encode_epoch :: proc(info: Epoch_Info, out: ^[SCOPED_EPOCH_SIZE]u8) -> []u8 {
	out^ = {}
	copy(out[:MAGIC_SIZE], EPOCH_MAGIC[info.version])
	epoch := info.epoch
	copy(out[8:24], epoch[:])
	sum := EPOCH_HEADER_SIZE - 4
	if info.version == .Scoped {
		out[24] = info.flags
		sum = SCOPED_EPOCH_SIZE - 4
	}
	endian.unchecked_put_u32le(out[sum:], crc32c(out[:sum]))
	return out[:sum + 4]
}

@(private)
decode_epoch :: proc(data: []u8) -> (info: Epoch_Info, status: Status) {
	info.version = magic_version(data, &EPOCH_MAGIC) or_return
	sum := EPOCH_HEADER_SIZE - 4 if info.version == .Plain else SCOPED_EPOCH_SIZE - 4
	if len(data) != sum + 4 || endian.unchecked_get_u32le(data[sum:]) != crc32c(data[:sum]) {
		return {}, .Corrupt
	}
	copy(info.epoch[:], data[8:24])
	if info.version == .Scoped {
		info.flags = data[24]
		if !scope_flags_valid(info.flags) || data[25] | data[26] | data[27] != 0 {
			return {}, .Corrupt
		}
	}
	if info.epoch == {} {
		return {}, .Corrupt
	}
	return info, .Ok
}

@(private)
encode_segment :: proc(info: Epoch_Info, position: u64, scope: []u8, out: ^[dynamic]u8) -> Status {
	size := SEGMENT_HEADER_SIZE if info.version == .Plain else SCOPED_SEGMENT_FIXED + len(scope) + 4
	if resize(out, size) != nil {
		return .IO
	}
	copy(out[:MAGIC_SIZE], SEGMENT_MAGIC[info.version])
	epoch := info.epoch
	copy(out[8:24], epoch[:])
	endian.unchecked_put_u64le(out[24:32], position)
	if info.version == .Plain {
		endian.unchecked_put_u32le(out[32:], crc32c(out[:32]))
		return .Ok
	}
	endian.unchecked_put_u32le(out[32:36], u32(len(scope)))
	endian.unchecked_put_u32le(out[36:40], crc32c(out[:36]))
	copy(out[SCOPED_SEGMENT_FIXED:], scope)
	endian.unchecked_put_u32le(out[SCOPED_SEGMENT_FIXED + len(scope):], crc32c(scope))
	return .Ok
}

@(private)
read_segment_header :: proc(disk: Disk, file: File, size: i64, info: Epoch_Info, position: u64, scope: ^[dynamic]u8) -> (header: i64, status: Status) {
	clear(scope)
	fixed: [SCOPED_SEGMENT_FIXED]u8
	data := fixed[:min(size, SCOPED_SEGMENT_FIXED)]
	read_full(disk, file, 0, data) or_return
	version := magic_version(data, &SEGMENT_MAGIC) or_return
	sum := SEGMENT_HEADER_SIZE - 4 if version == .Plain else SCOPED_SEGMENT_FIXED - 4
	if version != info.version || len(data) < sum + 4 || endian.unchecked_get_u32le(data[sum:]) != crc32c(data[:sum]) {
		return 0, .Corrupt
	}
	epoch: Epoch
	copy(epoch[:], data[8:24])
	if epoch != info.epoch || endian.unchecked_get_u64le(data[24:32]) != position {
		return 0, .Corrupt
	}
	if version == .Plain {
		return SEGMENT_HEADER_SIZE, .Ok
	}
	length := i64(endian.unchecked_get_u32le(data[32:36]))
	if length < SCOPE_FIXED_SIZE || length > SCOPE_MAX || length > size - SCOPED_SEGMENT_FIXED - 4 {
		return 0, .Corrupt
	}
	if resize(scope, int(length) + 4) != nil {
		return 0, .IO
	}
	read_full(disk, file, SCOPED_SEGMENT_FIXED, scope[:]) or_return
	if endian.unchecked_get_u32le(scope[length:]) != crc32c(scope[:length]) {
		return 0, .Corrupt
	}
	resize(scope, int(length))
	decoded: Scope
	scope_decode(scope[:], &decoded, nil) or_return
	if decoded.flags != info.flags {
		return 0, .Corrupt
	}
	return SCOPED_SEGMENT_FIXED + length + 4, .Ok
}

@(private)
encode_frame :: proc(position: u64, db: i32, payload: []u8) -> (out: [FRAME_HEADER_SIZE]u8) {
	endian.unchecked_put_u32le(out[:4], FRAME_MAGIC)
	endian.unchecked_put_u32le(out[4:8], u32(len(payload)))
	endian.unchecked_put_u64le(out[8:16], position)
	endian.unchecked_put_u32le(out[16:20], u32(db))
	endian.unchecked_put_u32le(out[20:24], crc32c(payload))
	endian.unchecked_put_u32le(out[24:], crc32c(out[:24]))
	return
}

@(private)
decode_frame :: proc(data: []u8, position: u64) -> (n: int, db: i32, checksum: u32, status: Status) {
	if endian.unchecked_get_u32le(data[:4]) != FRAME_MAGIC || endian.unchecked_get_u32le(data[24:]) != crc32c(data[:24]) {
		return 0, 0, 0, .Corrupt
	}
	n = int(endian.unchecked_get_u32le(data[4:8]))
	db = i32(endian.unchecked_get_u32le(data[16:20]))
	if n <= 0 || n > MAX_PAYLOAD || db < -1 || endian.unchecked_get_u64le(data[8:16]) != position || position == max(u64) {
		return 0, 0, 0, .Corrupt
	}
	return n, db, endian.unchecked_get_u32le(data[20:24]), .Ok
}
