package vsettype

import "core:strconv"
import "core:strings"

Outcome :: enum u8 {
	Package,
	Server,
	Args,
}

fold :: proc(a: string, b: string) -> bool {
	return strings.equal_fold(a, b)
}

parse_int :: proc(s: string) -> (v: i64, ok: bool) {
	return strconv.parse_i64_of_base(s, 10)
}

WRONGTYPE :: "WRONGTYPE Operation against a key holding the wrong kind of value"

Vsim_Flags :: struct {
	scores:  bool,
	attribs: bool,
}

missing_false :: proc(r: ^Resp) {
	resp_bool(r, false)
}

missing_zero :: proc(r: ^Resp) {
	resp_int(r, 0)
}

missing_null :: proc(r: ^Resp) {
	resp_null(r)
}

missing_null_array :: proc(r: ^Resp) {
	resp_null_array(r)
}

missing_empty :: proc(r: ^Resp) {
	resp_array(r, 0)
}

missing_dim :: proc(r: ^Resp) {
	resp_error(r, "ERR key does not exist")
}

parse_lex :: proc(text: string, first: bool) -> (b: Lex_Bound, ok: bool) {
	if text == "-" {
		return Lex_Bound{kind = .Min}, first
	}
	if text == "+" {
		return Lex_Bound{kind = .Max}, !first
	}
	if len(text) >= 2 && (text[0] == '[' || text[0] == '(') {
		return Lex_Bound{kind = .Inclusive if text[0] == '[' else .Exclusive, value = transmute([]u8)text[1:]}, true
	}
	return {}, false
}
