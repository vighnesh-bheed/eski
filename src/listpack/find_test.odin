package listpack

import "core:testing"

@(test)
comparison_and_find_keep_numeric_adoption_strict_and_stride_relative :: proc(t: ^testing.T) {
	entries := []Element{entry_from_int(1), entry_from_bytes(transmute([]u8)string("01")), entry_from_int(2), entry_from_bytes(nil), entry_from_int(1)}
	lp := test_pack(entries)
	defer lp_free(lp)
	testing.expect(t, lp_compare(lp_first(lp), transmute([]u8)string("1")))
	for spelling in ([]string{"01", "+1", " 1", "1\x00", "1.0"}) {
		testing.expect(t, !lp_compare(lp_first(lp), transmute([]u8)spelling))
	}
	testing.expect(t, lp_compare(lp_seek(lp, 1), transmute([]u8)string("01")))
	testing.expect(t, !lp_compare(lp_seek(lp, 1), transmute([]u8)string("1")))
	testing.expect(t, lp_find(lp, lp_seek(lp, 1), transmute([]u8)string("1"), 0) == lp_seek(lp, 4))
	testing.expect(t, lp_find(lp, lp_seek(lp, 1), transmute([]u8)string("1"), 1) == nil)
	testing.expect(t, lp_find(lp, lp_first(lp), nil, 2) == lp_seek(lp, 3))
	testing.expect(t, lp_find(lp, lp_first(lp), nil, max(u32)) == nil)
	for value in ([]i64{0, -4096, 4096, min(i64), max(i64)}) {
		for count in ([]u64{0, 1, 10, 65536}) {
			testing.expect(t, lp_repeated_integer_bytes(value, count) == 7 + lp_integer_entry_size(value) * int(count))
		}
	}
}

member_scan_agrees :: proc(t: ^testing.T, lp: [^]u8, needles: [][]u8) {
	strides := [5]u32{0, 1, 2, 7, max(u32)}
	for needle in needles {
		for stride in strides {
			testing.expect(t, lp_member(lp, needle, stride) == lp_find(lp, lp_first(lp), needle, stride))
		}
	}
}

@(test)
member_scan_matches_find_over_encodings_strides_and_damage :: proc(t: ^testing.T) {
	long: [5000]u8
	for _, index in long {
		long[index] = 'a' + u8(index % 26)
	}
	texts := [15]string{"", "a", "member:1", "member:10", "member:16", "member:8", "member:", "abcdefghijklmnop", "abcdefghijklmnopq", "01", "-0", "+1", " 1", "1.0", "x"}
	numbers := [17]i64{0, 1, 8, 127, 128, -1, 4095, -4096, 4096, 32767, -32768, 8388607, -8388608, 2147483647, -2147483648, max(i64), min(i64)}
	sizes := [9]int{15, 16, 17, 63, 64, 65, 4095, 4096, 5000}
	decimals: [17][DECIMAL_BUFFER_BYTES]u8
	needles: [dynamic][]u8
	defer delete(needles)
	entries: [dynamic]Element
	defer delete(entries)
	for text in texts {
		append(&needles, transmute([]u8)text)
		append(&entries, entry_from_bytes(transmute([]u8)text))
	}
	for value, index in numbers {
		digits := ll2string(raw_data(decimals[index][:]), value)
		append(&needles, decimals[index][:digits])
		append(&entries, entry_from_int(value))
	}
	for size in sizes {
		append(&needles, long[:size])
		append(&entries, entry_from_bytes(long[:size]))
	}
	for absent in ([5]string{"absent", "member:9", "129", "08", "abcdefghijklmnoq"}) {
		append(&needles, transmute([]u8)absent)
	}
	empty: []u8
	append(&needles, empty)
	testing.expect(t, lp_member(nil, needles[0], 0) == nil && lp_member(nil, empty, 1) == nil)
	for count in 0 ..= len(entries) {
		forward := test_pack(entries[:count])
		testing.expect(t, forward != nil)
		member_scan_agrees(t, forward, needles[:])
		lp_free(forward)
	}
	mirrored: [dynamic]Element
	defer delete(mirrored)
	for index := len(entries) - 1; index >= 0; index -= 1 {
		append(&mirrored, entries[index])
	}
	for count in 0 ..= len(mirrored) {
		backward := test_pack(mirrored[:count])
		testing.expect(t, backward != nil)
		member_scan_agrees(t, backward, needles[:])
		lp_free(backward)
	}
	full := test_pack(entries[:])
	defer lp_free(full)
	testing.expect(t, lp_member(full, transmute([]u8)string("member:8"), 0) == lp_seek(full, 5))
	testing.expect(t, lp_member(full, transmute([]u8)string("member:"), 0) == lp_seek(full, 6))
	testing.expect(t, lp_member(full, transmute([]u8)string("member:1"), 0) == lp_seek(full, 2))
	testing.expect(t, lp_member(full, transmute([]u8)string("member:9"), 0) == nil)
	testing.expect(t, lp_member(full, transmute([]u8)string("8"), 0) == lp_seek(full, 17))
	testing.expect(t, lp_member(full, transmute([]u8)string("08"), 0) == nil)
	testing.expect(t, lp_member(full, transmute([]u8)string("8"), 1) == nil)
	testing.expect(t, lp_member(full, transmute([]u8)string("127"), 1) == lp_seek(full, 18))
	testing.expect(t, lp_member(full, long[:4096], 0) == lp_seek(full, 39))
	small := [6]Element{entry_from_bytes(transmute([]u8)string("aa")), entry_from_int(5), entry_from_bytes(transmute([]u8)string("bb")), entry_from_int(300), entry_from_bytes(transmute([]u8)string("cc")), entry_from_bytes(transmute([]u8)string("dd"))}
	probes := [7][]u8{transmute([]u8)string("aa"), transmute([]u8)string("5"), transmute([]u8)string("bb"), transmute([]u8)string("300"), transmute([]u8)string("cc"), transmute([]u8)string("dd"), transmute([]u8)string("zz")}
	damaged := test_pack(small[:])
	defer lp_free(damaged)
	for index in 0 ..< len(small) {
		at := lp_seek(damaged, i64(index))
		saved := at[0]
		for mark in ([3]u8{245, 250, PACK_END}) {
			at[0] = mark
			member_scan_agrees(t, damaged, probes[:])
		}
		at[0] = saved
	}
	testing.expect(t, lp_member(damaged, probes[5], 0) == lp_seek(damaged, 5))
	dependent := header_dependent_pack()
	defer lp_free(dependent)
	member_scan_agrees(t, dependent, probes[:])
	member_scan_agrees(t, dependent, needles[:])
	testing.expect(t, lp_member(dependent, nil, 0) == lp_first(dependent))
}

@(test)
member_scan_compares_every_length_and_position :: proc(t: ^testing.T) {
	stored: [70]u8
	probe: [70]u8
	for length in 0 ..< len(stored) {
		for index in 0 ..< length {
			stored[index] = 'k'
			probe[index] = 'k'
		}
		for position in -1 ..< length {
			if position >= 0 {
				stored[position] = 'q'
			}
			entries := [3]Element{entry_from_bytes(transmute([]u8)string("head")), entry_from_bytes(stored[:length]), entry_from_int(7)}
			pack := test_pack(entries[:])
			testing.expect(t, pack != nil)
			for stride in ([3]u32{0, 1, 2}) {
				testing.expect(t, lp_member(pack, probe[:length], stride) == lp_find(pack, lp_first(pack), probe[:length], stride))
			}
			testing.expect(t, (lp_member(pack, probe[:length], 0) != nil) == (position < 0))
			lp_free(pack)
			if position >= 0 {
				stored[position] = 'k'
			}
		}
	}
	raw: [32]u8
	for length in 8 ..= 16 {
		total := PACK_HEADER_BYTES + length + 4
		raw = {}
		write_unsigned(raw[:], 0, 4, u64(total))
		write_unsigned(raw[:], 4, 2, 1)
		raw[PACK_HEADER_BYTES] = 224
		raw[PACK_HEADER_BYTES + 1] = u8(length)
		for index in 0 ..< length {
			raw[PACK_HEADER_BYTES + 2 + index] = 'k'
		}
		raw[PACK_HEADER_BYTES + 2 + length] = u8(length + 2)
		raw[total - 1] = PACK_END
		for position in -1 ..< length {
			if position >= 0 {
				raw[PACK_HEADER_BYTES + 2 + position] = 'q'
			}
			pack := raw_data(raw[:])
			testing.expect(t, lp_member(pack, probe[:length], 0) == lp_find(pack, lp_first(pack), probe[:length], 0))
			testing.expect(t, (lp_member(pack, probe[:length], 0) != nil) == (position < 0))
			if position >= 0 {
				raw[PACK_HEADER_BYTES + 2 + position] = 'k'
			}
		}
	}
}
