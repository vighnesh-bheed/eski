package text

import "core:testing"

Expected_Kind :: enum u8 {
	Identity,
	Mapped,
	Separator,
	Dropped,
}

@(test)
fold_is_idempotent :: proc(t: ^testing.T) {
	once := make([dynamic]u8, 0, 16)
	defer delete(once)
	twice := make([dynamic]u8, 0, 16)
	defer delete(twice)
	raw := make([dynamic]u8, 0, 8)
	defer delete(raw)
	failures := 0
	for cp in u32(1) ..< 0x110000 {
		clear(&raw)
		utf8_of(cp, &raw)
		clear(&once)
		fold(raw[:], nil, &once)
		clear(&twice)
		fold(once[:], nil, &twice)
		if string(once[:]) != string(twice[:]) {
			failures += 1
			if failures < 10 {
				testing.expectf(t, false, "U+%04X: fold %x then %x", cp, once[:], twice[:])
			}
		}
	}
	testing.expect_value(t, failures, 0)
}

@(test)
lower_table_shape :: proc(t: ^testing.T) {
	mapped := 0
	seq: [3]u32
	for cp in u32(0) ..< 0x110000 {
		n := lower_full(cp, &seq)
		if n != 1 || seq[0] != cp {
			mapped += 1
		}
	}
	testing.expect_value(t, mapped, LOWER_MAPPED)
	testing.expect_value(t, UNICODE_VERSION, "17.0.0")
	n := lower_full(0x130, &seq)
	testing.expect_value(t, n, 2)
	testing.expect_value(t, seq[0], 0x69)
	testing.expect_value(t, seq[1], 0x307)
	testing.expect_value(t, lower_simple(0x3A3), 0x3C3)
	testing.expect_value(t, lower_simple(0x3C2), 0x3C2)
	testing.expect_value(t, lower_simple(0xDF), 0xDF)
	testing.expect_value(t, lower_simple(0x1E9E), 0xDF)
	testing.expect_value(t, lower_simple(0x1C5), 0x1C6)
	testing.expect_value(t, lower_simple(0x212A), 'k')
	testing.expect_value(t, lower_simple(0x10400), 0x10428)
	testing.expect_value(t, lower_simple(0x1E900), 0x1E922)
	testing.expect_value(t, lower_simple(0x13A0), 0xAB70)
	testing.expect_value(t, lower_simple(0xAB70), 0xAB70)
	testing.expect_value(t, lower_simple(0x1C90), 0x10D0)
	testing.expect_value(t, lower_simple(0xA7CB), 0x0264)
	testing.expect_value(t, lower_simple(0x10FFFF), 0x10FFFF)
	testing.expect_value(t, lower_simple(0x1FFFFF), 0x1FFFFF)
}

@(test)
decoder_round_trip :: proc(t: ^testing.T) {
	buf: [4]u8
	failures := 0
	for cp in u32(0) ..< CP_LIMIT {
		w := encode_unit(cp, &buf)
		got, next := decode_unit(buf[:w], nil, 0)
		if got != cp || next != w {
			failures += 1
		}
	}
	testing.expect_value(t, failures, 0)
}

@(test)
decoder_reads_past_the_token :: proc(t: ^testing.T) {
	cp, next := decode_unit([]u8{0xC3}, []u8{','}, 0)
	testing.expect_value(t, cp, 0xEC)
	testing.expect_value(t, next, 2)
	cp, next = decode_unit([]u8{0xF0}, []u8{'x'}, 0)
	testing.expect_value(t, cp, 0x38000)
	testing.expect_value(t, next, 4)
	cp, next = decode_unit([]u8{0x80, 0x80}, nil, 0)
	testing.expect_value(t, cp, 0)
	cp, _ = decode_unit([]u8{0xFF, 0xBF, 0xBF, 0xBF}, nil, 0)
	testing.expect_value(t, cp, 0x1FFFFF)
	out := make([dynamic]u8)
	defer delete(out)
	fold(transmute([]u8)string("w\x80\x80x"), nil, &out)
	testing.expect_value(t, string(out[:]), "w")
	clear(&out)
	fold(transmute([]u8)string("pre\xf0\x90\x80\x80post"), nil, &out)
	testing.expect_value(t, string(out[:]), "pre\xf0\x90\x80\x80post")
	trie := make([dynamic]u8)
	defer delete(trie)
	testing.expect(t, trie_form(out[:], &trie))
	testing.expect_value(t, string(trie[:]), "pre")
}

@(test)
dictionary_unit_limit :: proc(t: ^testing.T) {
	word := make([dynamic]u8)
	defer delete(word)
	out := make([dynamic]u8)
	defer delete(out)
	for _ in 0 ..< TRIE_UNIT_LIMIT {
		append(&word, 'a')
	}
	testing.expect(t, trie_form(word[:], &out))
	append(&word, 'a')
	clear(&out)
	testing.expect(t, !trie_form(word[:], &out))
	testing.expect_value(t, unit_count(word[:]), TRIE_UNIT_LIMIT + 1)
}
