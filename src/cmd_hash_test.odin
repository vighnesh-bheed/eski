package main

import "base:runtime"
import "core:testing"
import ht "hashtype"

hash_test_charge :: proc(key: string, db: ^Db = nil) -> int {
	e := db_find_in(db if db != nil else db_cur, set_test_bytes(key))
	if entry_is_direct(e) {
		return direct_value_bytes(rawptr(e.vp.ref.addr))
	}
	return ht.Hash(entry_object(e, .Hash)).acct
}

hash_test_exact :: proc(key: string, db: ^Db = nil) -> bool {
	e := db_find_in(db if db != nil else db_cur, set_test_bytes(key))
	if e == nil || entry_type(e) != .Hash {
		return false
	}
	view: Object_View
	h := hash_of(e, &view)
	if entry_is_direct(e) {
		return h.encoding == .Listpack && e.kp.small.tag.val_form == FORM_PACKED && entry_object(e, .Hash) == nil && direct_value_bytes(rawptr(h.lp)) == ht.storage_memory(h)
	}
	return (labels_on || !hash_direct_eligible(h)) && h.acct == ht.memory_usage(h)
}

hash_test_length :: proc(key: string) -> int {
	e := db_find(set_test_bytes(key))
	if e == nil {
		return 0
	}
	view: Object_View
	return ht.length(hash_of(e, &view))
}

hash_test_setup :: proc() -> Conn {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 65536}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	return c
}

hash_test_cleanup :: proc(c: ^Conn) {
	runtime.heap_free(c.wbuf)
	db_flush_all()
	stats_reset()
	for i := 0; i < 1024 && ht.maintenance_pending(); i += 1 {
		ht.maintenance_release()
	}
}

@(test)
hash_direct_forms_and_accounting :: proc(t: ^testing.T) {
	c := hash_test_setup()
	defer hash_test_cleanup(&c)
	used, heap, objects := db_used_memory, db_cur.heap_bytes, db_cur.heap_objs
	testing.expect_value(t, set_test_call(&c, cmd_hset, []string{"HSET", "forms", "a", "1", "b", "2"}), ":2\r\n")
	e := db_find(set_test_bytes("forms"))
	testing.expect_value(t, e.kp.small.tag.val_form, u8(FORM_PACKED))
	testing.expect_value(t, entry_type(e), Obj_Type.Hash)
	testing.expect_value(t, entry_obj_encoding(e), Obj_Encoding.Listpack)
	testing.expect(t, entry_object(e, .Hash) == nil && e.val == nil && hash_test_exact("forms"))
	testing.expect_value(t, db_cur.heap_objs, objects + 1)
	testing.expect_value(t, db_cur.heap_bytes - heap, hash_test_charge("forms"))
	testing.expect_value(t, db_used_memory - used, hash_test_charge("forms"))
	testing.expect_value(t, entry_memory(e), hash_test_charge("forms"))
	testing.expect_value(t, set_test_call(&c, cmd_hget, []string{"HGET", "forms", "b"}), "$1\r\n2\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_hgetall, []string{"HGETALL", "forms"}), "*4\r\n$1\r\na\r\n$1\r\n1\r\n$1\r\nb\r\n$1\r\n2\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_hsetnx, []string{"HSETNX", "forms", "a", "9"}), ":0\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_hincrby, []string{"HINCRBY", "forms", "a", "5"}), ":6\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_hset, []string{"HSET", "forms", "s", "text"}), ":1\r\n")
	charge := hash_test_charge("forms")
	testing.expect_value(t, set_test_call(&c, cmd_hincrby, []string{"HINCRBY", "forms", "s", "1"}), "-ERR hash value is not an integer\r\n")
	testing.expect(t, hash_test_exact("forms") && hash_test_charge("forms") == charge && hash_test_length("forms") == 3)
	long := "0123456789012345678901234567890123456789012345678901234567890123456789"
	testing.expect_value(t, set_test_call(&c, cmd_hset, []string{"HSET", "forms", "long", long}), ":1\r\n")
	e = db_find(set_test_bytes("forms"))
	testing.expect_value(t, e.kp.small.tag.val_form, u8(FORM_OBJECT))
	testing.expect(t, hash_test_exact("forms"))
	testing.expect_value(t, db_cur.heap_objs, objects + 1)
	testing.expect_value(t, db_cur.heap_bytes - heap, hash_test_charge("forms"))
	testing.expect_value(t, db_used_memory - used, hash_test_charge("forms"))
	db_remove(set_test_bytes("forms"))
	testing.expect_value(t, db_cur.heap_objs, objects)
	testing.expect_value(t, db_cur.heap_bytes, heap)
	testing.expect_value(t, db_used_memory, used)
	set_test_call(&c, cmd_hset, []string{"HSET", "gone", "a", "1", "b", "2"})
	testing.expect_value(t, set_test_call(&c, cmd_hdel, []string{"HDEL", "gone", "a", "b", "c"}), ":2\r\n")
	testing.expect(t, db_find(set_test_bytes("gone")) == nil)
	testing.expect_value(t, db_cur.heap_bytes, heap)
	set_test_call(&c, cmd_hincrbyfloat, []string{"HINCRBYFLOAT", "moved", "x", "1.5"})
	charge = hash_test_charge("moved")
	other_heap := dbs[1].heap_bytes
	testing.expect(t, db_move(&dbs[0], &dbs[1], set_test_bytes("moved")))
	testing.expect_value(t, dbs[1].heap_bytes - other_heap, charge)
	testing.expect_value(t, db_cur.heap_bytes, heap)
	testing.expect(t, hash_test_exact("moved", &dbs[1]))
	db_flush_all()
	testing.expect_value(t, db_used_memory, used)
}

@(test)
hash_write_guard_lifecycle :: proc(t: ^testing.T) {
	c := hash_test_setup()
	defer hash_test_cleanup(&c)
	set_test_call(&c, cmd_hset, []string{"HSET", "guard", "a", "1"})
	w: Hash_Write
	h := hash_write_open(&w, db_find(set_test_bytes("guard")))
	testing.expect(t, w.direct && h == &w.obj && hash_write_intact(&w))
	ht.set(h, set_test_bytes("b"), set_test_bytes("2"))
	when ODIN_DEBUG {
		testing.expect(t, !hash_write_intact(&w))
	}
	hash_write_commit(&w)
	testing.expect(t, hash_write_intact(&w) && hash_test_exact("guard") && hash_test_length("guard") == 2)
	created: Hash_Write
	fresh := hash_write_create(&created)
	ht.set(fresh, set_test_bytes("q"), set_test_bytes("1"))
	when ODIN_DEBUG {
		testing.expect(t, !hash_write_intact(&created))
	}
	e, _ := db_upsert(set_test_bytes("created"))
	hash_write_commit_new(&created, e)
	testing.expect(t, hash_write_intact(&created) && hash_test_exact("created"))
	wrapper := ht.create()
	ht.set(wrapper, set_test_bytes("w1"), set_test_bytes("1"))
	wrapper.acct = ht.memory_usage(wrapper)
	e, _ = db_upsert(set_test_bytes("wrapped"))
	entry_object_attach(e, wrapper, .Hash, wrapper.acct)
	testing.expect_value(t, db_find(set_test_bytes("wrapped")).kp.small.tag.val_form, u8(FORM_OBJECT))
	testing.expect_value(t, set_test_call(&c, cmd_hset, []string{"HSET", "wrapped", "w2", "2"}), ":1\r\n")
	testing.expect_value(t, db_find(set_test_bytes("wrapped")).kp.small.tag.val_form, u8(FORM_PACKED))
	testing.expect(t, hash_test_exact("wrapped"))
	adopted := ht.create()
	ht.set(adopted, set_test_bytes("x"), set_test_bytes("1"))
	adopted.acct = ht.memory_usage(adopted)
	e, _ = db_upsert(set_test_bytes("adopted"))
	hash_copy_attach(e, set_test_bytes("adopted"), adopted, ht.DEADLINE_UNSET)
	testing.expect_value(t, db_find(set_test_bytes("adopted")).kp.small.tag.val_form, u8(FORM_PACKED))
	testing.expect(t, hash_test_exact("adopted"))
	testing.expect_value(t, set_test_call(&c, cmd_hpexpire, []string{"HPEXPIRE", "guard", "100000", "FIELDS", "1", "a"}), "*1\r\n:1\r\n")
	held := ht.Hash(entry_object(db_find(set_test_bytes("guard")), .Hash))
	testing.expect(t, held != nil && ht.is_registered(held) && held.hfe.reg == db_cur.hreg && hash_test_exact("guard"))
	testing.expect_value(t, set_test_call(&c, cmd_hpersist, []string{"HPERSIST", "guard", "FIELDS", "1", "a"}), "*1\r\n:1\r\n")
	testing.expect(t, entry_object(db_find(set_test_bytes("guard")), .Hash) == rawptr(held) && hash_test_exact("guard"))
	testing.expect_value(t, set_test_call(&c, cmd_hpexpire, []string{"HPEXPIRE", "adopted", "100000", "FIELDS", "1", "none"}), "*1\r\n:-2\r\n")
	testing.expect_value(t, db_find(set_test_bytes("adopted")).kp.small.tag.val_form, u8(FORM_OBJECT))
	testing.expect(t, hash_test_exact("adopted"))
	keys := []string{"guard", "created", "wrapped", "adopted"}
	total := 0
	for key in keys {
		total += hash_test_charge(key)
	}
	testing.expect_value(t, db_cur.heap_bytes, total)
}

@(test)
hash_direct_dump_restore_and_copy :: proc(t: ^testing.T) {
	c := hash_test_setup()
	defer hash_test_cleanup(&c)
	set_test_call(&c, cmd_hset, []string{"HSET", "src", "f1", "v1", "f2", "200", "f3", ""})
	reply := set_test_call(&c, cmd_dump, []string{"DUMP", "src"})
	first := make([]u8, len(reply))
	defer delete(first)
	copy(first, c.wbuf[:c.wlen])
	start := 1
	for first[start] != '\r' {
		start += 1
	}
	size, sized := parse_i64(first[1:start])
	testing.expect(t, sized)
	body := string(first[start + 2:start + 2 + int(size)])
	testing.expect_value(t, set_test_call(&c, cmd_restore, []string{"RESTORE", "restored", "0", body}), "+OK\r\n")
	testing.expect_value(t, db_find(set_test_bytes("restored")).kp.small.tag.val_form, u8(FORM_PACKED))
	testing.expect(t, hash_test_exact("restored"))
	testing.expect_value(t, set_test_call(&c, cmd_dump, []string{"DUMP", "restored"}), string(first))
	testing.expect_value(t, set_test_call(&c, cmd_copy, []string{"COPY", "src", "copied"}), ":1\r\n")
	testing.expect_value(t, db_find(set_test_bytes("copied")).kp.small.tag.val_form, u8(FORM_PACKED))
	testing.expect(t, hash_test_exact("copied"))
	testing.expect_value(t, set_test_call(&c, cmd_hset, []string{"HSET", "src", "f4", "x"}), ":1\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_hgetall, []string{"HGETALL", "copied"}), "*6\r\n$2\r\nf1\r\n$2\r\nv1\r\n$2\r\nf2\r\n$3\r\n200\r\n$2\r\nf3\r\n$0\r\n\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_hlen, []string{"HLEN", "src"}), ":4\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_hstrlen, []string{"HSTRLEN", "copied", "f2"}), ":3\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_hscan, []string{"HSCAN", "copied", "0", "MATCH", "f1"}), "*2\r\n$1\r\n0\r\n*2\r\n$2\r\nf1\r\n$2\r\nv1\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_httl, []string{"HTTL", "copied", "FIELDS", "1", "f1"}), "*1\r\n:-1\r\n")
	total := hash_test_charge("src") + hash_test_charge("restored") + hash_test_charge("copied")
	testing.expect_value(t, db_cur.heap_bytes, total)
}
