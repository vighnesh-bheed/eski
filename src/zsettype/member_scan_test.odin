package zsettype

import "core:testing"
import lp "../listpack"

member_scan_scores :: proc(t: ^testing.T, z: Zset, names: []string, absent: []string) {
	for name, index in names {
		member := transmute([]u8)name
		value, found := score(z, member)
		testing.expect(t, found && value == f64(index + 1))
		if z.encoding == .Listpack {
			old := lp.lp_find(z.lp, lp.lp_first(z.lp), member, 1)
			at, held, present := zzl_find(z.lp, member)
			testing.expect(t, present && at != nil && at == old && held == value)
		}
	}
	for name in absent {
		member := transmute([]u8)name
		_, found := score(z, member)
		testing.expect(t, !found)
		if z.encoding == .Listpack {
			testing.expect(t, lp.lp_find(z.lp, lp.lp_first(z.lp), member, 1) == nil)
		}
	}
}

@(test)
listpack_scores_over_shapes_and_conversion :: proc(t: ^testing.T) {
	saved_entries, saved_value := zset_max_listpack_entries, zset_max_listpack_value
	defer {
		zset_max_listpack_entries = saved_entries
		zset_max_listpack_value = saved_value
	}
	zset_max_listpack_entries = 128
	zset_max_listpack_value = 64
	names := [22]string{"member:1", "member:2", "member:3", "member:4", "member:5", "member:6", "member:7", "member:8", "member:9", "member:10", "member:11", "member:12", "member:13", "member:14", "member:15", "member:16", "member:", "member", "5", "3", "-12", "123456789012"}
	absent := [12]string{"", "member:0", "member:17", "member:1x", "ember:1", "member:01", "05", "+5", "5 ", "-0", "zz", "1"}
	z := create_listpack()
	member_scan_scores(t, z, nil, absent[:])
	member_scan_scores(t, z, nil, names[:])
	for name, index in names {
		_, _, ok := add(z, f64(index + 1), transmute([]u8)name, {})
		testing.expect(t, ok && z.encoding == .Listpack && length(z) == index + 1)
		member_scan_scores(t, z, names[:index + 1], absent[:])
		member_scan_scores(t, z, nil, names[index + 1:])
	}
	wide: [106][64]u8
	for &row, index in wide {
		for &b in row {
			b = 'w'
		}
		row[0] = 'A' + u8(index / 26)
		row[1] = 'a' + u8(index % 26)
		_, _, ok := add(z, f64(1000 + index), row[:], {})
		testing.expect(t, ok)
	}
	testing.expect(t, z.encoding == .Listpack && length(z) == 128)
	member_scan_scores(t, z, names[:], absent[:])
	for &row, index in wide {
		value, found := score(z, row[:])
		testing.expect(t, found && value == f64(1000 + index))
		testing.expect(t, lp.lp_find(z.lp, lp.lp_first(z.lp), row[:], 1) != nil)
		_, shorter := score(z, row[:63])
		testing.expect(t, !shorter && lp.lp_find(z.lp, lp.lp_first(z.lp), row[:63], 1) == nil)
	}
	_, _, grown := add(z, 5000, transmute([]u8)string("overflow"), {})
	testing.expect(t, grown && z.encoding == .Skiplist && length(z) == 129)
	member_scan_scores(t, z, names[:], absent[:])
	for &row, index in wide {
		value, found := score(z, row[:])
		testing.expect(t, found && value == f64(1000 + index))
		_, shorter := score(z, row[:63])
		testing.expect(t, !shorter)
	}
	destroy(z)
	for i := 0; i < 4096 && maintenance_pending(); i += 1 {
		maintenance_release()
	}
	testing.expect(t, !maintenance_pending())
}
