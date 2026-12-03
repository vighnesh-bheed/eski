package vsettype

import "core:strconv"
import "core:strings"

Replay_Key :: struct {
	set:   Vset,
	other: bool,
}

Replay :: struct {
	dbs:    [16]map[string]Replay_Key,
	db:     [4]int,
	dump:   []u8,
	sc:     Scratch,
	resp:   Resp,
	floats: [dynamic]f32,
	hits:   [dynamic]Hit,
	slots:  [dynamic]u32,
	links:  [dynamic]u32,
	values: [dynamic]f32,
	scores: map[string]f64,
	truth:  bool,
}

Outcome :: enum u8 {
	Package,
	Server,
	Args,
}

replay_db :: proc(rp: ^Replay, proto: int) -> ^map[string]Replay_Key {
	return &rp.dbs[rp.db[proto]]
}

replay_lookup :: proc(rp: ^Replay, proto: int, key: string) -> (entry: Replay_Key, found: bool) {
	return replay_db(rp, proto)[key]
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

existing :: proc(rp: ^Replay, argv: []string, proto: int, missing: proc(r: ^Resp)) -> (s: Vset, outcome: Outcome, ok: bool) {
	entry, found := replay_lookup(rp, proto, argv[1])
	if !found {
		missing(&rp.resp)
		return nil, .Server, false
	}
	if entry.other {
		resp_error(&rp.resp, WRONGTYPE)
		return nil, .Server, false
	}
	return entry.set, .Package, true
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
