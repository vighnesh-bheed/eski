package settype

import "core:testing"
import lp "../listpack"

member_scan_check :: proc(t: ^testing.T, s: Set, held: []string, absent: []string) {
	for name in held {
		testing.expect(t, is_member(s, text_bytes(name)))
	}
	for name in absent {
		testing.expect(t, !is_member(s, text_bytes(name)))
	}
	if s.encoding != .Listpack {
		return
	}
	for name in held {
		testing.expect(t, lp.lp_find(s.data, lp.lp_first(s.data), text_bytes(name), 0) != nil)
	}
	for name in absent {
		testing.expect(t, lp.lp_find(s.data, lp.lp_first(s.data), text_bytes(name), 0) == nil)
	}
}

@(test)
listpack_membership_over_shapes_and_conversion :: proc(t: ^testing.T) {
	saved_entries, saved_value := set_max_listpack_entries, set_max_listpack_value
	defer {
		set_max_listpack_entries = saved_entries
		set_max_listpack_value = saved_value
	}
	set_max_listpack_entries = 128
	set_max_listpack_value = 64
	sixteen := [16]string{"member:1", "member:2", "member:3", "member:4", "member:5", "member:6", "member:7", "member:8", "member:9", "member:10", "member:11", "member:12", "member:13", "member:14", "member:15", "member:16"}
	early := [13]string{"", "member:", "member", "member:0", "member:17", "member:1x", "ember:1", "member:01", "5", "05", "+5", "-0", "zz"}
	extra := [6]string{"member:", "member", "5", "-12", "4096", "123456789012"}
	late := [13]string{"", "member:0", "member:17", "member:1x", "ember:1", "member:01", "05", "+5", "5 ", "-0", "zz", "4095", "12"}
	s := create_listpack()
	testing.expect(t, s.encoding == .Listpack && size(s) == 0)
	member_scan_check(t, s, nil, early[:])
	member_scan_check(t, s, nil, sixteen[:])
	for name, index in sixteen {
		testing.expect(t, add(s, text_bytes(name)))
		testing.expect(t, !add(s, text_bytes(name)))
		member_scan_check(t, s, sixteen[:index + 1], early[:])
		member_scan_check(t, s, nil, sixteen[index + 1:])
	}
	for name in extra {
		testing.expect(t, add(s, text_bytes(name)))
	}
	testing.expect(t, s.encoding == .Listpack && size(s) == 22)
	stored, numeric := lp.lp_integer_at(lp.lp_seek(s.data, 18))
	testing.expect(t, numeric && stored == 5)
	testing.expect(t, is_member_aux(s, integer_value(5)) && is_member_aux(s, integer_value(-12)) && !is_member_aux(s, integer_value(6)))
	member_scan_check(t, s, sixteen[:], late[:])
	member_scan_check(t, s, extra[:], nil)
	wide: [106][64]u8
	for &row, index in wide {
		for &b in row {
			b = 'w'
		}
		row[0] = 'A' + u8(index / 26)
		row[1] = 'a' + u8(index % 26)
		testing.expect(t, add(s, row[:]))
	}
	testing.expect(t, s.encoding == .Listpack && size(s) == 128)
	member_scan_check(t, s, sixteen[:], late[:])
	member_scan_check(t, s, extra[:], nil)
	for &row in wide {
		testing.expect(t, is_member(s, row[:]) && !is_member(s, row[:63]))
		testing.expect(t, lp.lp_find(s.data, lp.lp_first(s.data), row[:], 0) != nil)
		testing.expect(t, lp.lp_find(s.data, lp.lp_first(s.data), row[:63], 0) == nil)
	}
	testing.expect(t, add(s, text_bytes("overflow")))
	testing.expect(t, s.encoding == .Hashtable && size(s) == 129)
	member_scan_check(t, s, sixteen[:], late[:])
	member_scan_check(t, s, extra[:], nil)
	for &row in wide {
		testing.expect(t, is_member(s, row[:]) && !is_member(s, row[:63]))
	}
	testing.expect(t, is_member_aux(s, integer_value(5)) && !is_member_aux(s, integer_value(6)))
	destroy(s)
	release_pending_maintenance()
}
