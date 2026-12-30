package changelog

import "core:encoding/endian"

ANCHOR_FIELD :: "eski-change-anchor"

@(private)
ANCHOR_VERSION :: 1

@(private)
ANCHOR_FIXED_SIZE :: 32

Anchor :: struct {
	info: Epoch_Info,
	position: u64,
	scope: []u8,
}

@(private)
anchor_valid :: proc(anchor: Anchor) -> Status {
	info := anchor.info
	if info.epoch == {} || anchor.position == 0 || anchor.position == max(u64) {
		return .Corrupt
	}
	if info.version == .Plain {
		return .Ok if info.flags == 0 && len(anchor.scope) == 0 else .Corrupt
	}
	decoded: Scope
	scope_decode(anchor.scope, &decoded, nil) or_return
	return .Ok if decoded.flags == info.flags else .Corrupt
}

anchor_encode :: proc(anchor: Anchor, out: ^[dynamic]u8) -> Status {
	if anchor_valid(anchor) != .Ok {
		return .Invalid
	}
	sum := ANCHOR_FIXED_SIZE + len(anchor.scope)
	if resize(out, sum + 4) != nil {
		return .IO
	}
	out[0] = ANCHOR_VERSION
	out[1] = u8(anchor.info.version)
	out[2] = anchor.info.flags
	out[3] = 0
	epoch := anchor.info.epoch
	copy(out[4:20], epoch[:])
	endian.unchecked_put_u64le(out[20:28], anchor.position)
	endian.unchecked_put_u32le(out[28:32], u32(len(anchor.scope)))
	copy(out[ANCHOR_FIXED_SIZE:], anchor.scope)
	endian.unchecked_put_u32le(out[sum:], crc32c(out[:sum]))
	return .Ok
}

anchor_decode :: proc(data: []u8) -> (anchor: Anchor, status: Status) {
	if len(data) < ANCHOR_FIXED_SIZE + 4 || len(data) > ANCHOR_FIXED_SIZE + SCOPE_MAX + 4 {
		return {}, .Corrupt
	}
	if data[0] != ANCHOR_VERSION {
		return {}, .Unsupported
	}
	sum := len(data) - 4
	if endian.unchecked_get_u32le(data[sum:]) != crc32c(data[:sum]) || int(endian.unchecked_get_u32le(data[28:32])) != sum - ANCHOR_FIXED_SIZE || data[3] != 0 {
		return {}, .Corrupt
	}
	switch data[1] {
	case u8(Version.Plain):
		anchor.info.version = .Plain
	case u8(Version.Scoped):
		anchor.info.version = .Scoped
	case 0:
		return {}, .Corrupt
	case:
		return {}, .Unsupported
	}
	anchor.info.flags = data[2]
	copy(anchor.info.epoch[:], data[4:20])
	anchor.position = endian.unchecked_get_u64le(data[20:28])
	anchor.scope = data[ANCHOR_FIXED_SIZE:sum]
	if status = anchor_valid(anchor); status != .Ok {
		return {}, status
	}
	return
}
