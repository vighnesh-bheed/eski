package main

import "base:runtime"
import "core:testing"
import zt "zsettype"

@(test)
zset_reply_shapes_and_copy :: proc(t: ^testing.T) {
	for version in ([2]u8{2, 3}) {
		c := Conn{resp = version}
		items := [2]zt.Item{zt.Item{str = []u8{'a'}, score = 0.1}, zt.Item{str = []u8{'b'}, score = 2}}
		reply_zset_items(&c, items[:], true)
		expected := "*4\r\n$1\r\na\r\n$3\r\n0.1\r\n$1\r\nb\r\n$1\r\n2\r\n"
		if version == 3 {
			expected = "*2\r\n*2\r\n$1\r\na\r\n,0.1\r\n*2\r\n$1\r\nb\r\n,2\r\n"
		}
		testing.expect(t, string(c.wbuf[:c.wlen]) == expected)
		c.wlen = 0
		member := []u8{'a', 0, 'b'}
		item := zt.Item{str = member}
		reply_zset_member(&c, &item)
		member[0] = 'z'
		testing.expect(t, string(c.wbuf[:c.wlen]) == "$3\r\na\x00b\r\n")
		runtime.heap_free(c.wbuf)
	}
}

@(test)
zset_zero_pop_shapes :: proc(t: ^testing.T) {
	for version in ([2]u8{2, 3}) {
		z := zt.create_listpack()
		_, _, _ = zt.add(z, 1, []u8{'m'}, {})
		c := Conn{resp = version}
		w := Zset_Write{z = z}
		deleted := zpop_emit(&c, []u8{'k'}, &w, Zpop_Order{shape = .Keyed_Run, count = 0})
		testing.expect(t, !deleted && zt.length(z) == 1)
		testing.expect(t, string(c.wbuf[:c.wlen]) == "*2\r\n$1\r\nk\r\n*0\r\n")
		runtime.heap_free(c.wbuf)
		zt.destroy(z)
	}
}

@(test)
zrandmember_rejects_reply_overflow_before_lookup :: proc(t: ^testing.T) {
	saved_allocator := context.allocator
	context.allocator = runtime.heap_allocator()
	defer {
		context.allocator = saved_allocator
	}
	for count in ([4]string{"4611686018427387904", "-4611686018427387904", "9223372036854770000", "-9223372036854770000"}) {
		c := Conn{resp = 2}
		args := [4][]u8{[]u8{'z'}, []u8{'k'}, transmute([]u8)count, []u8{'w', 'i', 't', 'h', 's', 'c', 'o', 'r', 'e', 's'}}
		cmd_zrandmember(&c, args[:])
		testing.expect(t, string(c.wbuf[:c.wlen]) == "-ERR value is out of range\r\n")
		runtime.heap_free(c.wbuf)
	}
}

@(test)
zset_captured_error_replies :: proc(t: ^testing.T) {
	saved_allocator := context.allocator
	context.allocator = runtime.heap_allocator()
	defer {
		context.allocator = saved_allocator
	}
	cases := []struct {
		handler: Command_Proc,
		args: [][]u8,
		expected: string,
	}{
		{cmd_zincrby, [][]u8{transmute([]u8)string("\x5a\x49\x4e\x43\x52\x42\x59"), transmute([]u8)string("\x7a\x6f"), transmute([]u8)string("\x6e\x78"), transmute([]u8)string("\x61")}, "\x2d\x45\x52\x52\x20\x73\x79\x6e\x74\x61\x78\x20\x65\x72\x72\x6f\x72\x0d\x0a"},
		{cmd_zincrby, [][]u8{transmute([]u8)string("\x5a\x49\x4e\x43\x52\x42\x59"), transmute([]u8)string("\x7a\x6f"), transmute([]u8)string("\x69\x6e\x63\x72"), transmute([]u8)string("\x69\x6e\x63\x72")}, "\x2d\x45\x52\x52\x20\x73\x79\x6e\x74\x61\x78\x20\x65\x72\x72\x6f\x72\x0d\x0a"},
		{cmd_zrange, [][]u8{transmute([]u8)string("\x5a\x52\x41\x4e\x47\x45"), transmute([]u8)string("\x72\x6b"), transmute([]u8)string("\x30"), transmute([]u8)string("\x31"), transmute([]u8)string("\x52\x45\x56"), transmute([]u8)string("\x52\x45\x56")}, "\x2d\x45\x52\x52\x20\x73\x79\x6e\x74\x61\x78\x20\x65\x72\x72\x6f\x72\x0d\x0a"},
		{cmd_zpopmin, [][]u8{transmute([]u8)string("\x5a\x50\x4f\x50\x4d\x49\x4e"), transmute([]u8)string("\x70\x7a"), transmute([]u8)string("\x61")}, "\x2d\x45\x52\x52\x20\x76\x61\x6c\x75\x65\x20\x69\x73\x20\x6f\x75\x74\x20\x6f\x66\x20\x72\x61\x6e\x67\x65\x2c\x20\x6d\x75\x73\x74\x20\x62\x65\x20\x70\x6f\x73\x69\x74\x69\x76\x65\x0d\x0a"},
		{cmd_zpopmin, [][]u8{transmute([]u8)string("\x5a\x50\x4f\x50\x4d\x49\x4e"), transmute([]u8)string("\x70\x7a"), transmute([]u8)string("\x31"), transmute([]u8)string("\x32")}, "\x2d\x45\x52\x52\x20\x73\x79\x6e\x74\x61\x78\x20\x65\x72\x72\x6f\x72\x0d\x0a"},
		{cmd_zpopmax, [][]u8{transmute([]u8)string("\x5a\x50\x4f\x50\x4d\x41\x58"), transmute([]u8)string("\x70\x7a"), transmute([]u8)string("\x31\x2e\x35")}, "\x2d\x45\x52\x52\x20\x76\x61\x6c\x75\x65\x20\x69\x73\x20\x6f\x75\x74\x20\x6f\x66\x20\x72\x61\x6e\x67\x65\x2c\x20\x6d\x75\x73\x74\x20\x62\x65\x20\x70\x6f\x73\x69\x74\x69\x76\x65\x0d\x0a"},
		{cmd_zmpop, [][]u8{transmute([]u8)string("\x5a\x4d\x50\x4f\x50"), transmute([]u8)string("\x61"), transmute([]u8)string("\x70\x7a"), transmute([]u8)string("\x4d\x49\x4e")}, "\x2d\x45\x52\x52\x20\x6e\x75\x6d\x6b\x65\x79\x73\x20\x73\x68\x6f\x75\x6c\x64\x20\x62\x65\x20\x67\x72\x65\x61\x74\x65\x72\x20\x74\x68\x61\x6e\x20\x30\x0d\x0a"},
		{cmd_zrandmember, [][]u8{transmute([]u8)string("\x5a\x52\x41\x4e\x44\x4d\x45\x4d\x42\x45\x52"), transmute([]u8)string("\x72\x64\x30"), transmute([]u8)string("\x2d\x39\x32\x32\x33\x33\x37\x32\x30\x33\x36\x38\x35\x34\x37\x37\x35\x38\x30\x38")}, "\x2d\x45\x52\x52\x20\x76\x61\x6c\x75\x65\x20\x69\x73\x20\x6f\x75\x74\x20\x6f\x66\x20\x72\x61\x6e\x67\x65\x2c\x20\x76\x61\x6c\x75\x65\x20\x6d\x75\x73\x74\x20\x62\x65\x74\x77\x65\x65\x6e\x20\x2d\x39\x32\x32\x33\x33\x37\x32\x30\x33\x36\x38\x35\x34\x37\x37\x35\x38\x30\x37\x20\x61\x6e\x64\x20\x39\x32\x32\x33\x33\x37\x32\x30\x33\x36\x38\x35\x34\x37\x37\x35\x38\x30\x37\x0d\x0a"},
		{cmd_zrandmember, [][]u8{transmute([]u8)string("\x5a\x52\x41\x4e\x44\x4d\x45\x4d\x42\x45\x52"), transmute([]u8)string("\x72\x64\x30"), transmute([]u8)string("\x2d\x39\x32\x32\x33\x33\x37\x32\x30\x33\x36\x38\x35\x34\x37\x37\x35\x38\x30\x38"), transmute([]u8)string("\x57\x49\x54\x48\x53\x43\x4f\x52\x45\x53")}, "\x2d\x45\x52\x52\x20\x76\x61\x6c\x75\x65\x20\x69\x73\x20\x6f\x75\x74\x20\x6f\x66\x20\x72\x61\x6e\x67\x65\x2c\x20\x76\x61\x6c\x75\x65\x20\x6d\x75\x73\x74\x20\x62\x65\x74\x77\x65\x65\x6e\x20\x2d\x39\x32\x32\x33\x33\x37\x32\x30\x33\x36\x38\x35\x34\x37\x37\x35\x38\x30\x37\x20\x61\x6e\x64\x20\x39\x32\x32\x33\x33\x37\x32\x30\x33\x36\x38\x35\x34\x37\x37\x35\x38\x30\x37\x0d\x0a"},
		{cmd_zrandmember, [][]u8{transmute([]u8)string("\x5a\x52\x41\x4e\x44\x4d\x45\x4d\x42\x45\x52"), transmute([]u8)string("\x72\x64\x30"), transmute([]u8)string("\x2d\x39\x32\x32\x33\x33\x37\x32\x30\x33\x36\x38\x35\x34\x37\x37\x30\x30\x30\x30"), transmute([]u8)string("\x57\x49\x54\x48\x53\x43\x4f\x52\x45\x53")}, "\x2d\x45\x52\x52\x20\x76\x61\x6c\x75\x65\x20\x69\x73\x20\x6f\x75\x74\x20\x6f\x66\x20\x72\x61\x6e\x67\x65\x0d\x0a"},
		{cmd_zrandmember, [][]u8{transmute([]u8)string("\x5a\x52\x41\x4e\x44\x4d\x45\x4d\x42\x45\x52"), transmute([]u8)string("\x72\x64\x30"), transmute([]u8)string("\x39\x32\x32\x33\x33\x37\x32\x30\x33\x36\x38\x35\x34\x37\x37\x30\x30\x30\x30"), transmute([]u8)string("\x57\x49\x54\x48\x53\x43\x4f\x52\x45\x53")}, "\x2d\x45\x52\x52\x20\x76\x61\x6c\x75\x65\x20\x69\x73\x20\x6f\x75\x74\x20\x6f\x66\x20\x72\x61\x6e\x67\x65\x0d\x0a"},
	}
	for c in cases {
		conn := Conn{resp = 2}
		c.handler(&conn, c.args)
		testing.expect(t, string(conn.wbuf[:conn.wlen]) == c.expected)
		runtime.heap_free(conn.wbuf)
	}
}

zset_database_ready :: proc() {
	if db_cur == nil {
		db_init()
		block_init()
		zt.set_seed(8101)
		zset_seeded = true
	}
}

@(test)
zpop_resp3_count_shapes :: proc(t: ^testing.T) {
	saved_allocator := context.allocator
	context.allocator = runtime.heap_allocator()
	defer {
		context.allocator = saved_allocator
	}
	zset_database_ready()
	key := []u8{'p', 'o', 'p', '-', 's', 'h', 'a', 'p', 'e'}
	for use_sl in ([2]bool{false, true}) {
		for initial in ([2]int{1, 2}) {
			for explicit_count in ([2]bool{false, true}) {
				z := zt.create_listpack()
				if use_sl {
					zt.convert_to_skiplist(z, 0)
				}
				for i in 0 ..< initial {
					member := [1]u8{u8('a' + i)}
					_, _, _ = zt.add(z, f64(i + 1), member[:], {})
				}
				_ = zset_attach_new(key, z)
				conn := Conn{resp = 3}
				args := [3][]u8{[]u8{'z'}, key, []u8{'1'}}
				argc := explicit_count ? 3 : 2
				cmd_zpopmin(&conn, args[:argc])
				view: Object_View
				_, remaining, wrong := zset_lookup(key, true, &view)
				testing.expect(t, !wrong && (remaining == nil) == (initial == 1))
				if remaining != nil {
					testing.expect(t, zt.length(remaining) == 1)
				}
				db_remove(key)
				expected := "*2\r\n$1\r\na\r\n,1\r\n"
				if explicit_count {
					expected = "*1\r\n*2\r\n$1\r\na\r\n,1\r\n"
				}
				testing.expect(t, string(conn.wbuf[:conn.wlen]) == expected)
				runtime.heap_free(conn.wbuf)
			}
		}
	}
}

@(test)
zset_nonstore_scores_and_error_precedence :: proc(t: ^testing.T) {
	saved_allocator := context.allocator
	context.allocator = runtime.heap_allocator()
	defer {
		context.allocator = saved_allocator
	}
	zset_database_ready()
	saved_entries, saved_value := zt.zset_max_listpack_entries, zt.zset_max_listpack_value
	zt.zset_max_listpack_entries = 128
	zt.zset_max_listpack_value = 64
	defer {
		zt.zset_max_listpack_entries = saved_entries
		zt.zset_max_listpack_value = saved_value
	}
	source_key := []u8{'s', 'c', 'o', 'r', 'e', '-', 's', 'r', 'c'}
	dest_key := []u8{'s', 'c', 'o', 'r', 'e', '-', 'd', 's', 't'}
	z := zt.create_listpack()
	_, _, _ = zt.add(z, 1, []u8{'a'}, {})
	_ = zset_attach_new(source_key, z)
	for resp in ([2]u8{2, 3}) {
		conn := Conn{resp = resp}
		args := [6][]u8{[]u8{'z'}, []u8{'1'}, source_key, []u8{'w', 'e', 'i', 'g', 'h', 't', 's'}, []u8{'-', '0'}, []u8{'w', 'i', 't', 'h', 's', 'c', 'o', 'r', 'e', 's'}}
		cmd_zunion(&conn, args[:])
		expected := "*2\r\n$1\r\na\r\n$2\r\n-0\r\n"
		if resp == 3 {
			expected = "*1\r\n*2\r\n$1\r\na\r\n,-0\r\n"
		}
		testing.expect(t, string(conn.wbuf[:conn.wlen]) == expected)
		runtime.heap_free(conn.wbuf)
	}
	conn := Conn{resp = 2}
	store_args := [6][]u8{[]u8{'z'}, dest_key, []u8{'1'}, source_key, []u8{'w', 'e', 'i', 'g', 'h', 't', 's'}, []u8{'-', '0'}}
	cmd_zunionstore(&conn, store_args[:])
	testing.expect(t, string(conn.wbuf[:conn.wlen]) == ":1\r\n")
	runtime.heap_free(conn.wbuf)
	view: Object_View
	_, stored, wrong := zset_lookup(dest_key, true, &view)
	testing.expect(t, !wrong && stored != nil && stored.encoding == .Listpack)
	stored_score, found := zt.score(stored, []u8{'a'})
	testing.expect(t, found && transmute(u64)stored_score == 0)
	db_remove(source_key)
	db_remove(dest_key)
	str_key, missing := []u8{'s', 't', 'r'}, []u8{'n', 'o', 'k', 'e', 'y'}
	e, _ := db_upsert(str_key)
	entry_assign(e, []u8{'v'})
	testing.expect(t, entry_type(e) == .String)
	conn = Conn{resp = 2}
	bad_union := [6][]u8{[]u8{'z'}, []u8{'2'}, str_key, missing, []u8{'w', 'e', 'i', 'g', 'h', 't', 's'}, []u8{'x'}}
	cmd_zunion(&conn, bad_union[:])
	testing.expect(t, string(conn.wbuf[:conn.wlen]) == "-WRONGTYPE Operation against a key holding the wrong kind of value\r\n")
	runtime.heap_free(conn.wbuf)
	db_remove(str_key)
	conn = Conn{resp = 2}
	bad_card := [5][]u8{[]u8{'z'}, []u8{'1'}, missing, []u8{'l', 'i', 'm', 'i', 't'}, []u8{'x'}}
	cmd_zintercard(&conn, bad_card[:])
	testing.expect(t, string(conn.wbuf[:conn.wlen]) == "-ERR LIMIT can't be negative\r\n")
	runtime.heap_free(conn.wbuf)
	for i := 0; i < 1024 && zt.maintenance_pending(); i += 1 {
		zt.maintenance_release()
	}
	testing.expect(t, !zt.maintenance_pending())
}

@(test)
zset_mpop_count_replies :: proc(t: ^testing.T) {
	saved_allocator := context.allocator
	context.allocator = runtime.heap_allocator()
	defer {
		context.allocator = saved_allocator
	}
	zset_database_ready()
	key := []u8{'m', 'p', 'o', 'p', '-', 'e', 'd', 'g', 'e'}
	for resp in ([2]u8{2, 3}) {
		for blocking in ([2]bool{false, true}) {
			for text in ([9]string{"x", "0", "-1", "+1", "01", "1.0", "9223372036854775808", "-9223372036854775809", "1"}) {
				z := zt.create_listpack()
				_, _, _ = zt.add(z, 1, []u8{'m'}, {})
				_ = zset_attach_new(key, z)
				conn := Conn{resp = resp}
				args := [7][]u8{[]u8{'z'}, []u8{'0'}, []u8{'1'}, key, []u8{'m', 'i', 'n'}, []u8{'c', 'o', 'u', 'n', 't'}, transmute([]u8)text}
				if blocking {
					cmd_bzmpop(&conn, args[:])
				} else {
					args[1] = []u8{'z', 'm', 'p', 'o', 'p'}
					cmd_zmpop(&conn, args[1:])
				}
				expected := "-ERR count should be greater than 0\r\n"
				view: Object_View
				_, remaining, wrong := zset_lookup(key, true, &view)
				if text == "1" {
					testing.expect(t, !wrong && remaining == nil)
					expected = "*2\r\n$9\r\nmpop-edge\r\n*1\r\n*2\r\n$1\r\nm\r\n$1\r\n1\r\n"
					if resp == 3 {
						expected = "*2\r\n$9\r\nmpop-edge\r\n*1\r\n*2\r\n$1\r\nm\r\n,1\r\n"
					}
				} else {
					testing.expect(t, !wrong && remaining != nil && zt.length(remaining) == 1)
				}
				db_remove(key)
				testing.expect(t, string(conn.wbuf[:conn.wlen]) == expected)
				runtime.heap_free(conn.wbuf)
			}
		}
	}
}

zset_test_cleanup :: proc() {
	db_flush_all()
	zset_reset_scratch()
	delete(zset_views)
	delete(zset_popped)
	delete(zset_pop_arena)
	zset_views = nil
	zset_popped = nil
	zset_pop_arena = nil
	stats_reset()
	for i := 0; i < 1024 && zt.maintenance_pending(); i += 1 {
		zt.maintenance_release()
	}
}

zset_test_charge :: proc(key: string, db: ^Db = nil) -> int {
	e := db_find_in(db if db != nil else db_cur, set_test_bytes(key))
	if entry_is_direct(e) {
		return direct_value_bytes(rawptr(e.vp.ref.addr))
	}
	return zset_object_acct(entry_object(e, .Zset))
}

zset_test_exact :: proc(key: string, db: ^Db = nil) -> bool {
	d := db if db != nil else db_cur
	e := db_find_in(d, set_test_bytes(key))
	if e == nil || entry_type(e) != .Zset {
		return false
	}
	if entry_is_direct(e) {
		view: Object_View
		z := zset_of(e, &view)
		return z.encoding == .Listpack && e.kp.small.tag.val_form == FORM_PACKED && entry_object(e, .Zset) == nil && direct_value_bytes(rawptr(e.vp.ref.addr)) == zt.storage_memory(z)
	}
	z := cast(zt.Zset)entry_object(e, .Zset)
	return (labels_on || z.encoding == .Skiplist) && z.acct == zt.memory_usage(z) && (z.encoding == .Listpack || z.sl.resize == nil || z.sl.resize.reg == d.zctx)
}

zset_test_heap_sum :: proc(keys: []string) -> (total: int) {
	for key in keys {
		total += zset_test_charge(key)
	}
	return
}

zset_test_length :: proc(key: string) -> int {
	e := db_find(set_test_bytes(key))
	if e == nil {
		return 0
	}
	view: Object_View
	return zt.length(zset_of(e, &view))
}

zset_test_body :: proc(reply: string) -> string {
	start := 1
	for reply[start] != '\r' {
		start += 1
	}
	size, sized := parse_i64(transmute([]u8)reply[1:start])
	if !sized {
		return ""
	}
	return reply[start + 2:start + 2 + int(size)]
}

@(test)
zset_direct_forms_and_accounting :: proc(t: ^testing.T) {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	defer zset_test_cleanup()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 65536}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer runtime.heap_free(c.wbuf)
	used, heap, objects := db_used_memory, db_cur.heap_bytes, db_cur.heap_objs
	testing.expect_value(t, set_test_call(&c, cmd_zadd, []string{"ZADD", "forms", "1", "a", "2", "b"}), ":2\r\n")
	e := db_find(set_test_bytes("forms"))
	testing.expect_value(t, e.kp.small.tag.val_form, u8(FORM_PACKED))
	testing.expect_value(t, entry_type(e), Obj_Type.Zset)
	testing.expect_value(t, entry_obj_encoding(e), Obj_Encoding.Listpack)
	testing.expect(t, entry_object(e, .Zset) == nil && e.val == nil)
	testing.expect(t, zset_test_exact("forms"))
	testing.expect_value(t, db_cur.heap_objs, objects + 1)
	testing.expect_value(t, db_cur.heap_bytes - heap, zset_test_charge("forms"))
	testing.expect_value(t, db_used_memory - used, zset_test_charge("forms"))
	testing.expect_value(t, entry_memory(e), zset_test_charge("forms"))
	reply := set_test_call(&c, cmd_zincrby, []string{"ZINCRBY", "forms", "inf", "a"})
	testing.expect(t, len(reply) > 0 && reply[0] == '$')
	charge := zset_test_charge("forms")
	testing.expect_value(t, set_test_call(&c, cmd_zincrby, []string{"ZINCRBY", "forms", "-inf", "a"}), "-ERR resulting score is not a number (NaN)\r\n")
	testing.expect(t, zset_test_exact("forms") && zset_test_charge("forms") == charge && zset_test_length("forms") == 2)
	testing.expect_value(t, set_test_call(&c, cmd_zadd, []string{"ZADD", "forms", "INCR", "-inf", "a"}), "-ERR resulting score is not a number (NaN)\r\n")
	testing.expect(t, zset_test_exact("forms") && zset_test_charge("forms") == charge)
	long := "0123456789012345678901234567890123456789012345678901234567890123456789"
	testing.expect_value(t, set_test_call(&c, cmd_zadd, []string{"ZADD", "forms", "3", long}), ":1\r\n")
	e = db_find(set_test_bytes("forms"))
	testing.expect_value(t, e.kp.small.tag.val_form, u8(FORM_OBJECT))
	testing.expect_value(t, entry_obj_encoding(e), Obj_Encoding.Skiplist)
	testing.expect(t, zset_test_exact("forms"))
	testing.expect_value(t, db_cur.heap_objs, objects + 1)
	testing.expect_value(t, db_cur.heap_bytes - heap, zset_test_charge("forms"))
	testing.expect_value(t, db_used_memory - used, zset_test_charge("forms"))
	testing.expect_value(t, zset_test_length("forms"), 3)
	db_remove(set_test_bytes("forms"))
	testing.expect_value(t, db_cur.heap_objs, objects)
	testing.expect_value(t, db_cur.heap_bytes, heap)
	testing.expect_value(t, db_used_memory, used)
	set_test_call(&c, cmd_zadd, []string{"ZADD", "gone", "1", "a", "2", "b"})
	testing.expect_value(t, set_test_call(&c, cmd_zrem, []string{"ZREM", "gone", "a", "b"}), ":2\r\n")
	testing.expect(t, db_find(set_test_bytes("gone")) == nil)
	testing.expect_value(t, db_cur.heap_bytes, heap)
	testing.expect_value(t, db_used_memory, used)
	set_test_call(&c, cmd_zadd, []string{"ZADD", "ranged", "1", "a", "2", "b", "3", "c"})
	testing.expect_value(t, set_test_call(&c, cmd_zremrangebyscore, []string{"ZREMRANGEBYSCORE", "ranged", "2", "2"}), ":1\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_zremrangebylex, []string{"ZREMRANGEBYLEX", "ranged", "[z", "+"}), ":0\r\n")
	testing.expect(t, zset_test_exact("ranged") && zset_test_length("ranged") == 2)
	testing.expect_value(t, set_test_call(&c, cmd_zremrangebyrank, []string{"ZREMRANGEBYRANK", "ranged", "0", "-1"}), ":2\r\n")
	testing.expect(t, db_find(set_test_bytes("ranged")) == nil)
	testing.expect_value(t, db_cur.heap_bytes, heap)
	set_test_call(&c, cmd_zadd, []string{"ZADD", "moved", "1", "a"})
	charge = zset_test_charge("moved")
	other_heap := dbs[1].heap_bytes
	testing.expect(t, db_move(&dbs[0], &dbs[1], set_test_bytes("moved")))
	testing.expect_value(t, dbs[1].heap_bytes - other_heap, charge)
	testing.expect_value(t, db_cur.heap_bytes, heap)
	testing.expect(t, zset_test_exact("moved", &dbs[1]))
	db_flush_all()
	testing.expect_value(t, db_used_memory, used)
}

@(test)
zset_write_guard_lifecycle :: proc(t: ^testing.T) {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	defer zset_test_cleanup()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 65536}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer runtime.heap_free(c.wbuf)
	set_test_call(&c, cmd_zadd, []string{"ZADD", "guard", "1", "a", "2", "b"})
	w: Zset_Write
	z := zset_write_open(&w, db_find(set_test_bytes("guard")))
	testing.expect(t, w.direct && z == &w.obj && zset_write_intact(&w))
	_, _, _ = zt.add(z, 3, set_test_bytes("c"), {})
	when ODIN_DEBUG {
		testing.expect(t, !zset_write_intact(&w))
	}
	zset_write_commit(&w)
	testing.expect(t, zset_write_intact(&w) && zset_test_exact("guard"))
	testing.expect_value(t, zset_test_length("guard"), 3)
	created: Zset_Write
	fresh := zset_write_create(&created, 1, 1)
	_, _, _ = zt.add(fresh, 1, set_test_bytes("q"), {})
	when ODIN_DEBUG {
		testing.expect(t, !zset_write_intact(&created))
	}
	e, _ := db_upsert(set_test_bytes("created"))
	zset_write_commit_new(&created, e)
	testing.expect(t, zset_write_intact(&created) && zset_test_exact("created"))
	wrapper := zt.create_listpack()
	_, _, _ = zt.add(wrapper, 1, set_test_bytes("w1"), {})
	e, _ = db_upsert(set_test_bytes("wrapped"))
	zset_attach(e, wrapper)
	testing.expect_value(t, db_find(set_test_bytes("wrapped")).kp.small.tag.val_form, u8(FORM_OBJECT))
	keys := []string{"guard", "created", "wrapped"}
	testing.expect_value(t, db_cur.heap_bytes, zset_test_heap_sum(keys))
	testing.expect_value(t, set_test_call(&c, cmd_zadd, []string{"ZADD", "wrapped", "2", "w2"}), ":1\r\n")
	testing.expect_value(t, db_find(set_test_bytes("wrapped")).kp.small.tag.val_form, u8(FORM_PACKED))
	testing.expect(t, zset_test_exact("wrapped"))
	testing.expect_value(t, db_cur.heap_bytes, zset_test_heap_sum(keys))
	adopted := zt.create_listpack()
	_, _, _ = zt.add(adopted, 1, set_test_bytes("1"), {})
	e, _ = db_upsert(set_test_bytes("adopted"))
	zset_object_adopt(e, adopted)
	testing.expect_value(t, db_find(set_test_bytes("adopted")).kp.small.tag.val_form, u8(FORM_PACKED))
	testing.expect(t, zset_test_exact("adopted"))
	loaded: zt.Zset_Object
	zt.init_skiplist(&loaded, 0)
	_, _, _ = zt.add(&loaded, 1, set_test_bytes("x"), {})
	obj, form := zset_loaded_value(&loaded)
	testing.expect_value(t, form, u8(0))
	e, _ = db_upsert(set_test_bytes("big"))
	zset_copy_attach(e, set_test_bytes("big"), obj, u64(form))
	testing.expect(t, zset_test_exact("big"))
	promoted: Zset_Write
	grown := zset_write_open(&promoted, db_find(set_test_bytes("guard")))
	long := "0123456789012345678901234567890123456789012345678901234567890123456789"
	_, _, _ = zt.add(grown, 4, set_test_bytes(long), {})
	testing.expect_value(t, grown.encoding, zt.Encoding.Skiplist)
	zset_write_commit(&promoted)
	testing.expect_value(t, db_find(set_test_bytes("guard")).kp.small.tag.val_form, u8(FORM_OBJECT))
	testing.expect(t, zset_test_exact("guard"))
	testing.expect_value(t, zset_test_length("guard"), 4)
	testing.expect_value(t, db_cur.heap_bytes, zset_test_heap_sum([]string{"guard", "created", "wrapped", "adopted", "big"}))
}

@(test)
zset_direct_pop_store_and_dump :: proc(t: ^testing.T) {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	defer zset_test_cleanup()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 65536}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer runtime.heap_free(c.wbuf)
	heap := db_cur.heap_bytes
	arguments := make([dynamic]string)
	defer delete(arguments)
	append(&arguments, "ZADD", "pops")
	names: [100][8]u8
	scores: [100][8]u8
	for i in 0 ..< 100 {
		n := format_u64(raw_data(names[i][1:]), u64(i))
		names[i][0] = 'm'
		s := format_u64(raw_data(scores[i][:]), u64(i))
		append(&arguments, string(scores[i][:s]), string(names[i][:n + 1]))
	}
	set_test_call(&c, cmd_zadd, arguments[:])
	testing.expect_value(t, db_find(set_test_bytes("pops")).kp.small.tag.val_form, u8(FORM_PACKED))
	reply := set_test_call(&c, cmd_zpopmin, []string{"ZPOPMIN", "pops", "95"})
	prefix := "*190\r\n$2\r\nm0\r\n$1\r\n0\r\n$2\r\nm1\r\n$1\r\n1\r\n"
	testing.expect(t, len(reply) > len(prefix) && reply[:len(prefix)] == prefix)
	testing.expect_value(t, zset_test_length("pops"), 5)
	testing.expect(t, zset_test_exact("pops"))
	testing.expect_value(t, db_cur.heap_bytes - heap, zset_test_charge("pops"))
	first := make([]u8, len(set_test_call(&c, cmd_dump, []string{"DUMP", "pops"})))
	defer delete(first)
	copy(first, c.wbuf[:c.wlen])
	body := zset_test_body(string(first))
	testing.expect(t, len(body) > 0)
	testing.expect_value(t, set_test_call(&c, cmd_restore, []string{"RESTORE", "restored", "0", body}), "+OK\r\n")
	testing.expect_value(t, db_find(set_test_bytes("restored")).kp.small.tag.val_form, u8(FORM_PACKED))
	testing.expect(t, zset_test_exact("restored"))
	testing.expect_value(t, set_test_call(&c, cmd_dump, []string{"DUMP", "restored"}), string(first))
	testing.expect_value(t, db_cur.heap_bytes - heap, zset_test_heap_sum([]string{"pops", "restored"}))
	reply = set_test_call(&c, cmd_zpopmax, []string{"ZPOPMAX", "restored", "10"})
	prefix = "*10\r\n$3\r\nm99\r\n$2\r\n99\r\n"
	testing.expect(t, len(reply) > len(prefix) && reply[:len(prefix)] == prefix)
	testing.expect(t, db_find(set_test_bytes("restored")) == nil)
	testing.expect_value(t, db_cur.heap_bytes - heap, zset_test_charge("pops"))
	testing.expect_value(t, set_test_call(&c, cmd_zunionstore, []string{"ZUNIONSTORE", "pops", "2", "pops", "pops"}), ":5\r\n")
	testing.expect(t, zset_test_exact("pops") && zset_test_length("pops") == 5)
	testing.expect_value(t, set_test_call(&c, cmd_zscore, []string{"ZSCORE", "pops", "m95"}), "$3\r\n190\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_zrangestore, []string{"ZRANGESTORE", "pops", "pops", "0", "1"}), ":2\r\n")
	testing.expect(t, zset_test_exact("pops") && zset_test_length("pops") == 2)
	testing.expect_value(t, set_test_call(&c, cmd_zinterstore, []string{"ZINTERSTORE", "inter", "1", "pops"}), ":2\r\n")
	testing.expect(t, zset_test_exact("inter"))
	testing.expect_value(t, set_test_call(&c, cmd_zdiffstore, []string{"ZDIFFSTORE", "inter", "2", "inter", "pops"}), ":0\r\n")
	testing.expect(t, db_find(set_test_bytes("inter")) == nil)
	testing.expect_value(t, set_test_call(&c, cmd_zremrangebyrank, []string{"ZREMRANGEBYRANK", "pops", "0", "-1"}), ":2\r\n")
	testing.expect(t, db_find(set_test_bytes("pops")) == nil)
	testing.expect_value(t, db_cur.heap_bytes, heap)
	set_test_call(&c, cmd_zadd, []string{"ZADD", "ints", "1", "100", "2", "x", "3", "-7"})
	testing.expect_value(t, set_test_call(&c, cmd_zmpop, []string{"ZMPOP", "1", "ints", "MIN", "COUNT", "2"}), "*2\r\n$4\r\nints\r\n*2\r\n*2\r\n$3\r\n100\r\n$1\r\n1\r\n*2\r\n$1\r\nx\r\n$1\r\n2\r\n")
	testing.expect(t, zset_test_exact("ints") && zset_test_length("ints") == 1)
	testing.expect_value(t, set_test_call(&c, cmd_copy, []string{"COPY", "ints", "copied"}), ":1\r\n")
	testing.expect(t, zset_test_exact("copied"))
	testing.expect_value(t, set_test_call(&c, cmd_zpopmin, []string{"ZPOPMIN", "copied"}), "*2\r\n$2\r\n-7\r\n$1\r\n3\r\n")
	testing.expect(t, db_find(set_test_bytes("copied")) == nil)
	testing.expect_value(t, db_cur.heap_bytes - heap, zset_test_charge("ints"))
}
