package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "rdb"
import va "vsetargs"
import vt "vsettype"

@(private = "file")
Vset_Test :: struct {
	c:    Conn,
	used: int,
}

@(private = "file")
vt_open :: proc(t: ^Vset_Test, resp: u8 = 2) {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	t.used = db_used_memory
	t.c = Conn{fd = -1, db = db_cur, resp = resp, wcap = 1 << 20}
	t.c.wbuf = cast([^]u8)runtime.heap_alloc(t.c.wcap)
}

@(private = "file")
vt_close :: proc(t: ^Vset_Test) {
	db_flush_all()
	runtime.heap_free(t.c.wbuf)
	stats_reset()
}

@(private = "file")
vt_args :: proc(args: ..string) -> [][]u8 {
	out := make([][]u8, len(args), context.temp_allocator)
	for a, i in args {
		out[i] = transmute([]u8)a
	}
	return out
}

@(private = "file")
vt_call :: proc(t: ^Vset_Test, handler: Command_Proc, argv: [][]u8) -> string {
	t.c.wlen = 0
	t.c.wpos = 0
	saved := context.allocator
	context.allocator = runtime.heap_allocator()
	db_cur = t.c.db
	handler(&t.c, argv)
	context.allocator = saved
	return strings.clone(string(t.c.wbuf[:t.c.wlen]), context.temp_allocator)
}

@(private = "file")
vt_run :: proc(t: ^Vset_Test, handler: Command_Proc, args: ..string) -> string {
	return vt_call(t, handler, vt_args(..args))
}

@(private = "file")
vt_bulk :: proc(reply: string) -> []u8 {
	if len(reply) < 4 || reply[0] != '$' {
		return nil
	}
	at := strings.index(reply, "\r\n")
	n := 0
	for ch in reply[1:at] {
		n = n * 10 + int(ch - '0')
	}
	return transmute([]u8)reply[at + 2:][:n]
}

@(private = "file")
vt_set :: proc(key: string) -> vt.Vset {
	e := db_find_notouch(transmute([]u8)key)
	if e == nil || entry_type(e) != .Vectorset {
		return nil
	}
	return cast(vt.Vset)entry_object(e, .Vectorset)
}

@(private = "file")
vt_args_equal :: proc(a: []va.Cmd_Arg, b: []Cmd_Arg) -> bool {
	if len(a) != len(b) {
		return false
	}
	for x, i in a {
		y := b[i]
		xt, xh := x.token.?
		yt, yh := y.token.?
		xk, xkh := x.key_spec.?
		yk, ykh := y.key_spec.?
		if x.name != y.name || x.display != y.display || xh != yh || xt != yt || x.summary != y.summary || x.since != y.since {
			return false
		}
		if xkh != ykh || xk != yk || int(x.kind) != int(y.kind) || transmute(u8)x.flags != transmute(u8)y.flags {
			return false
		}
		if !vt_args_equal(x.args, y.args) {
			return false
		}
	}
	return true
}

@(test)
vset_module_type_id_names_eski :: proc(t: ^testing.T) {
	name: [9]u8
	testing.expect_value(t, rdb.module_name_by_id(VSET_RDB_MODULE_ID, &name), VSET_RDB_TYPE_NAME)
	testing.expect_value(t, VSET_RDB_MODULE_ID & 1023, u64(2))
	testing.expect_value(t, VSET_RDB_MODULE_ID_V1 & 1023, u64(1))
	reference: [9]u8
	testing.expect_value(t, rdb.module_name_by_id(0xbde72da2bb1eb400, &reference), "vectorset")
	testing.expect(t, VSET_RDB_MODULE_ID != 0xbde72da2bb1eb400)
}

@(private = "file")
Vset_Login :: struct {
	user:    string,
	rules:   []string,
	allowed: []string,
	denial:  Acl_Verdict,
}

@(private = "file")
vt_probe :: proc(name: string) -> [][]u8 {
	switch name {
	case "VADD":
		return vt_args("VADD", "v", "VALUES", "2", "1", "0", "x")
	case "VCARD", "VDIM", "VINFO", "VRANDMEMBER":
		return vt_args(name, "v")
	case "VRANGE":
		return vt_args("VRANGE", "v", "-", "+")
	case "VSETATTR":
		return vt_args("VSETATTR", "v", "a", "{}")
	case "VSIM":
		return vt_args("VSIM", "v", "VALUES", "2", "1", "0")
	}
	return vt_args(name, "v", "a")
}

@(private = "file")
vt_has :: proc(list: []string, name: string) -> bool {
	for n in list {
		if n == name {
			return true
		}
	}
	return false
}

@(private = "file")
vt_listed :: proc(reply: string, name: string) -> bool {
	return strings.contains(reply, strings.concatenate({"\r\n", name, "\r\n"}, context.temp_allocator))
}

@(test)
vset_vlinks_lists_twins_on_small_sets :: proc(t: ^testing.T) {
	v: Vset_Test
	vt_open(&v)
	defer vt_close(&v)
	vt_run(&v, cmd_vadd, "VADD", "l", "VALUES", "2", "1", "0", "a")
	vt_run(&v, cmd_vadd, "VADD", "l", "VALUES", "2", "0", "1", "b")
	for name in ([]string{"e", "f", "g", "h", "i"}) {
		vt_run(&v, cmd_vadd, "VADD", "l", "VALUES", "2", "1", "0.1", name)
	}
	names := []string{"a", "b", "e", "f", "g", "h", "i"}
	for name in names {
		reply := vt_run(&v, cmd_vlinks, "VLINKS", "l", name)
		layer0 := reply[strings.last_index(reply, "*"):]
		testing.expectf(t, strings.has_prefix(layer0, "*6\r\n"), "%s layer 0 is %q", name, layer0)
		for other in names {
			if other != name {
				needle := strings.concatenate({"$1\r\n", other, "\r\n"}, context.temp_allocator)
				testing.expectf(t, strings.contains(layer0, needle), "%s does not list %s: %q", name, other, layer0)
			}
		}
	}
}

@(private = "file")
vt_payload :: proc(t: ^Vset_Test, key: string) -> []u8 {
	dumped := vt_run(t, cmd_dump, "DUMP", key)
	whole := vt_bulk(dumped)
	at := strings.index(string(whole), "EVS")
	if at < 0 {
		return nil
	}
	return whole[at:len(whole) - 1 - VSET_DUMP_TRAILER]
}

@(private = "file")
vt_fill :: proc(t: ^Vset_Test, key: string, n: int) {
	for i in 0 ..< n {
		a := f32(i % 7) / 7
		b := f32(i % 5) / 5
		vt_run(t, cmd_vadd, "VADD", key, "VALUES", "3", fmt.tprintf("%f", a), fmt.tprintf("%f", b), fmt.tprintf("%d", i), fmt.tprintf("e%d", i))
	}
}

@(test)
vset_payload_must_be_a_plain_string_inside_the_module_value :: proc(t: ^testing.T) {
	v: Vset_Test
	vt_open(&v)
	defer vt_close(&v)
	vt_fill(&v, "a", 60)
	payload := vt_payload(&v, "a")
	forms := [3]string{"plain", "compressed", "integer"}
	for form in 0 ..< 3 {
		w: rdb.Writer
		rdb.writer_init_mem(&w, form == 1, false)
		rdb.put_len(&w, VSET_MODULE_OPCODE_STRING)
		body := payload
		switch form {
		case 0:
			rdb.put_len(&w, u64(len(body)))
			rdb.put_raw(&w, body)
		case 1:
			zeros := make([]u8, 4000, context.temp_allocator)
			rdb.put_string(&w, zeros)
		case 2:
			rdb.put_string(&w, transmute([]u8)string("1234"))
		}
		r: rdb.Reader
		rdb.reader_init_mem(&r, rdb.writer_bytes(&w), false)
		data, good := vset_rdb_value(&r)
		if form == 0 {
			testing.expect(t, good && string(data) == string(payload))
		} else {
			testing.expectf(t, !good, "%s: the string is refused", forms[form])
			testing.expectf(t, strings.contains(rdb.reader_reason(&r), "plain string"), "%s: the reason is %q", forms[form], rdb.reader_reason(&r))
		}
		rdb.reader_destroy(&r)
		rdb.writer_destroy(&w)
	}
}

@(test)
vset_dataset_seed_follows_the_stream_seed_setting :: proc(t: ^testing.T) {
	v: Vset_Test
	vt_open(&v)
	defer vt_close(&v)
	kept_seed, kept_held := vset_seed_get()
	kept_setting := label_stream_seed
	defer {
		label_stream_seed = kept_setting
		if kept_held {
			vset_seed_put(kept_seed)
		} else {
			vset_seed_clear()
		}
	}
	key := transmute([]u8)string("graphs")
	label_stream_seed = 77
	vset_seed_clear()
	first := vset_seed_current()
	first_creation := vset_plain_seed(key)
	vset_seed_clear()
	second := vset_seed_current()
	testing.expect(t, first != 0 && first == second, "the same setting gives the same dataset seed")
	testing.expect_value(t, vset_plain_seed(key), first_creation)
	label_stream_seed = 78
	vset_seed_clear()
	testing.expect(t, vset_seed_current() != first, "another setting gives another dataset seed")
	label_stream_seed = 77
	vset_seed_put(5)
	testing.expect_value(t, vset_seed_current(), u64(5))
	label_stream_seed = 0
	vset_seed_clear()
	a := vset_seed_current()
	vset_seed_clear()
	b := vset_seed_current()
	testing.expect(t, a != 0 && b != 0 && a != b, "without the setting each draw is random")
}
