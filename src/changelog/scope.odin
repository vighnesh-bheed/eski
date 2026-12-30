package changelog

import "core:encoding/endian"

SCOPE_LABELLED :: u8(1)

SCOPE_OWNERS :: u8(2)

SCOPE_MAX :: 65_536

@(private)
SCOPE_VERSION :: 1

@(private)
SCOPE_FIXED_SIZE :: 20

@(private)
SCOPE_NAME_MAX :: 64

@(private)
SCOPE_NAMES_MAX :: 256

Scope_List :: enum {
	Levels,
	Compartments,
	Trusts,
}

Scope :: struct {
	flags: u8,
	forget: u64,
	names: [Scope_List][]string,
}

#assert(SCOPE_FIXED_SIZE + len(Scope_List) * SCOPE_NAMES_MAX * (SCOPE_NAME_MAX + 1) <= SCOPE_MAX)

@(private)
scope_flags_valid :: proc(flags: u8) -> bool {
	return flags != 0 && flags <= SCOPE_LABELLED | SCOPE_OWNERS
}

@(private)
scope_valid :: proc(flags: u8, forget: u64, counts: [Scope_List]int) -> bool {
	for count in counts {
		if count > SCOPE_NAMES_MAX {
			return false
		}
	}
	labelled := counts[.Levels] > 1 || counts[.Compartments] > 0 || counts[.Trusts] > 1
	return scope_flags_valid(flags) && counts[.Levels] > 0 && labelled == (flags & SCOPE_LABELLED != 0) &&
	       (forget == 0 || flags & SCOPE_OWNERS != 0)
}

scope_name_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > SCOPE_NAME_MAX {
		return false
	}
	word := false
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'A' ..= 'Z', '0' ..= '9':
			word = true
		case '-', '_':
			if !word {
				return false
			}
		case ' ':
			if !word {
				return false
			}
			word = false
		case:
			return false
		}
	}
	return word
}

@(private)
scope_forget :: proc(scope: []u8) -> u64 {
	return endian.unchecked_get_u64le(scope[4:12]) if len(scope) > 0 else 0
}

scope_encode :: proc(s: Scope, out: ^[dynamic]u8) -> Status {
	counts: [Scope_List]int
	size := SCOPE_FIXED_SIZE
	for names, list in s.names {
		counts[list] = len(names)
		for name in names {
			if !scope_name_valid(name) {
				return .Invalid
			}
			size += 1 + len(name)
		}
	}
	if !scope_valid(s.flags, s.forget, counts) {
		return .Invalid
	}
	if resize(out, size) != nil {
		return .IO
	}
	out[0] = SCOPE_VERSION
	out[1] = s.flags
	endian.unchecked_put_u16le(out[2:4], 0)
	endian.unchecked_put_u64le(out[4:12], s.forget)
	for count, list in counts {
		endian.unchecked_put_u16le(out[12 + 2 * int(list):], u16(count))
	}
	endian.unchecked_put_u16le(out[18:20], 0)
	at := SCOPE_FIXED_SIZE
	for names in s.names {
		for name in names {
			out[at] = u8(len(name))
			copy(out[at + 1:], name)
			at += 1 + len(name)
		}
	}
	return .Ok
}

scope_decode :: proc(data: []u8, s: ^Scope, names: ^[dynamic]string) -> Status {
	if len(data) < SCOPE_FIXED_SIZE || len(data) > SCOPE_MAX {
		return .Corrupt
	}
	if data[0] != SCOPE_VERSION {
		return .Unsupported
	}
	flags := data[1]
	forget := scope_forget(data)
	counts: [Scope_List]int
	total := 0
	for &count, list in counts {
		count = int(endian.unchecked_get_u16le(data[12 + 2 * int(list):]))
		total += count
	}
	if data[2] | data[3] | data[18] | data[19] != 0 || !scope_valid(flags, forget, counts) {
		return .Corrupt
	}
	if names != nil {
		clear(names)
		if reserve(names, total) != nil {
			return .IO
		}
	}
	rest := data[SCOPE_FIXED_SIZE:]
	for _ in 0 ..< total {
		if len(rest) == 0 || len(rest) <= int(rest[0]) {
			return .Corrupt
		}
		name := string(rest[1:][:rest[0]])
		if !scope_name_valid(name) {
			return .Corrupt
		}
		if names != nil {
			append(names, name)
		}
		rest = rest[1 + len(name):]
	}
	if len(rest) != 0 {
		return .Corrupt
	}
	s^ = {flags = flags, forget = forget}
	if names != nil {
		at := 0
		for count, list in counts {
			s.names[list] = names[at:][:count]
			at += count
		}
	}
	return .Ok
}

access_marker :: proc(flags: u8) -> string {
	switch flags {
	case SCOPE_LABELLED:
		return "*4\r\n$11\r\nESKI-ACCESS\r\n$1\r\n1\r\n$1\r\n1\r\n$1\r\n0\r\n"
	case SCOPE_OWNERS:
		return "*4\r\n$11\r\nESKI-ACCESS\r\n$1\r\n1\r\n$1\r\n0\r\n$1\r\n1\r\n"
	case SCOPE_LABELLED | SCOPE_OWNERS:
		return "*4\r\n$11\r\nESKI-ACCESS\r\n$1\r\n1\r\n$1\r\n1\r\n$1\r\n1\r\n"
	}
	return ""
}
