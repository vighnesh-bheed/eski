package fuzz_harness

import "core:bytes"
import "core:strconv"
import rp "../../../src/request_parser"

RESP_BULK_MAX :: i64(512 * 1024 * 1024)

expect :: proc(ok: bool, message: string, loc := #caller_location) {
	if !ok {
		panic(message, loc)
	}
}

within :: proc(part, whole: []u8) -> bool {
	if len(part) == 0 {
		return true
	}
	start := uintptr(raw_data(part))
	base := uintptr(raw_data(whole))
	return start >= base && start + uintptr(len(part)) <= base + uintptr(len(whole))
}

encode_array :: proc(args: [][]u8) -> []u8 {
	out: [dynamic]u8
	digits: [32]u8
	append(&out, '*')
	append(&out, strconv.write_int(digits[:], i64(len(args)), 10))
	append(&out, "\r\n")
	for arg in args {
		append(&out, '$')
		append(&out, strconv.write_int(digits[:], i64(len(arg)), 10))
		append(&out, "\r\n")
		append(&out, ..arg)
		append(&out, "\r\n")
	}
	return out[:]
}

check_round_trip :: proc(args: [][]u8, limits: rp.Limits) {
	encoded := encode_array(args)
	scratch: rp.Scratch
	defer rp.destroy(&scratch)
	again := rp.parse_array(encoded, &scratch, {bulk_max = limits.bulk_max})
	expect(again.kind == .Command, "an encoded command does not parse back")
	expect(again.consumed == len(encoded), "an encoded command parses to another length")
	expect(again.argc == len(args), "an encoded command parses to another argument count")
	for arg, index in args {
		expect(bytes.equal(arg, scratch.args[index]), "an encoded argument parses back changed")
	}
}

parse_stream :: proc(input: []u8, limits: rp.Limits) {
	scratch: rp.Scratch
	defer rp.destroy(&scratch)
	owner: ^rp.Inline_Owner
	defer rp.inline_release(&owner)
	offset := 0
	for steps := 0; offset < len(input) && steps < 4096; steps += 1 {
		rest := input[offset:]
		result: rp.Result
		array := rest[0] == '*'
		if array {
			result = rp.parse_array(rest, &scratch, limits)
		} else {
			result = rp.parse_inline(rest, &scratch, &owner, limits)
		}
		switch result.kind {
		case .Incomplete:
			expect(result.need > len(rest), "an incomplete request asks for bytes it already has")
			return
		case .Error:
			expect(result.fault != .None, "a refused request names no fault")
			expect(result.fault == .Expected_Bulk || len(rp.fault_detail(result.fault)) > 0, "a refused request has no error text")
			return
		case .Command:
			expect(result.consumed > 0 && result.consumed <= len(rest), "a command consumed a length outside the input")
			expect(result.argc >= 0 && result.argc <= len(scratch.args), "a command reports more arguments than it stored")
			args := scratch.args[:result.argc]
			if array {
				for arg in args {
					expect(within(arg, rest[:result.consumed]), "an argument points outside its request")
				}
				copied := make([][]u8, len(args))
				for arg, index in args {
					copied[index] = arg
				}
				check_round_trip(copied, limits)
			}
			offset += result.consumed
		}
	}
}

fuzz_resp :: proc(data: []u8) -> bool {
	parse_stream(data, {bulk_max = RESP_BULK_MAX})
	parse_stream(data, {bulk_max = 64, unauthenticated = true, unauth_array_max = 10, unauth_bulk_max = 16384})
	if len(data) > 1 {
		cut := int(data[0]) % len(data)
		parse_stream(data[cut:], {bulk_max = RESP_BULK_MAX, base_offset = cut})
	}
	return true
}
