package main

import "base:runtime"
import st "settype"
import ht "hashtype"

SRANDMEMBER_RANGE_ERROR :: "ERR value is out of range, value must between -9223372036854775807 and 9223372036854775807"

set_vals: [dynamic]st.Member

set_pop: st.Popped

set_srcs: [dynamic]st.Set

set_views: [dynamic]Object_View

@(private = "file")
set_commands := [?]Command {
	{"sadd", cmd_sadd, -3},
	{"srem", cmd_srem, -3},
	{"smove", cmd_smove, 4},
	{"sismember", cmd_sismember, 3},
	{"smismember", cmd_smismember, -3},
	{"scard", cmd_scard, 2},
	{"spop", cmd_spop, -2},
	{"srandmember", cmd_srandmember, -2},
	{"smembers", cmd_smembers, 2},
	{"sinter", cmd_sinter, -2},
	{"sintercard", cmd_sintercard, -3},
	{"sinterstore", cmd_sinterstore, -3},
	{"sunion", cmd_sunion, -2},
	{"sunionstore", cmd_sunionstore, -3},
	{"sdiff", cmd_sdiff, -2},
	{"sdiffstore", cmd_sdiffstore, -3},
	{"sscan", cmd_sscan, -3},
}

set_resize_db_next: int

Set_Write :: struct {
	obj:    st.Set_Object,
	s:      st.Set,
	db:     ^Db,
	kp:     ^Key_Handle,
	vp:     ^Val_Handle,
	seen:   u64,
	direct: bool,
	done:   bool,
	open:   bool,
}

set_obj_encoding :: proc "contextless" (s: st.Set) -> Obj_Encoding {
	switch s.encoding {
	case .Intset:
		return .Intset
	case .Listpack:
		return .Listpack
	case .Hashtable:
		return .Hashtable
	}
	return .Hashtable
}

set_object_release :: proc "contextless" (obj: rawptr) -> int {
	s := cast(st.Set)obj
	if s == nil {
		return 0
	}
	n := s.acct
	st.destroy(s)
	return n
}

set_object_move :: proc "contextless" (obj: rawptr, from: ^Db, to: ^Db) -> int {
	s := cast(st.Set)obj
	if s == nil {
		return 0
	}
	st.maintenance_bind(s, to.sctx)
	return s.chg if labels_on else s.acct
}

set_object_acct :: proc "contextless" (obj: rawptr) -> int {
	s := cast(st.Set)obj
	return s.acct if s != nil else 0
}

set_sync :: proc "contextless" (db: ^Db, s: st.Set) {
	st.maintenance_bind(s, db.sctx)
	n := st.memory_usage(s)
	if labels_on {
		c := st.charge(s)
		object_charged(db, n - s.acct, c - s.chg)
		s.chg = c
	} else {
		object_account(db, n - s.acct)
	}
	s.acct = n
}

set_attach :: proc "contextless" (e: ^Entry, s: st.Set) {
	s.acct = st.memory_usage(s)
	entry_object_attach(e, s, .Set, s.acct)
	st.maintenance_bind(s, e.db.sctx)
}

set_direct_eligible :: #force_inline proc "contextless" (s: st.Set) -> bool {
	return !labels_on && s.encoding != .Hashtable
}

set_form :: #force_inline proc "contextless" (s: st.Set) -> u8 {
	return FORM_INTSET if s.encoding == .Intset else FORM_PACKED
}

set_of :: #force_inline proc "contextless" (e: ^Entry, view: ^Object_View) -> st.Set {
	return cast(st.Set)entry_object_read(e, .Set, view)
}

set_attach_value :: proc "contextless" (e: ^Entry, s: st.Set) {
	if set_direct_eligible(s) {
		entry_direct_attach(e, rawptr(s.data), set_form(s), .Set, st.storage_memory(s))
		return
	}
	h := st.object_new(s.encoding)
	h^ = s^
	set_attach(e, h)
}

set_object_adopt :: proc "contextless" (e: ^Entry, h: st.Set) {
	if !set_direct_eligible(h) {
		set_attach(e, h)
		return
	}
	v := h^
	st.object_free(h)
	set_attach_value(e, &v)
}

set_loaded_value :: proc "contextless" (s: st.Set) -> (obj: rawptr, form: u8) {
	if set_direct_eligible(s) {
		return rawptr(s.data), set_form(s)
	}
	h := st.object_new(s.encoding)
	h^ = s^
	return h, 0
}

set_write_open :: proc "contextless" (w: ^Set_Write, e: ^Entry) -> st.Set {
	w.db, w.kp, w.vp = e.db, e.kp, e.vp
	w.done = false
	form := e.kp.small.tag.val_form
	if form == FORM_OBJECT {
		w.s = cast(st.Set)rawptr(e.vp.ref.addr)
		w.direct = false
	} else {
		w.obj = {data = ([^]u8)(rawptr(e.vp.ref.addr)), encoding = st.Encoding.Intset if form == FORM_INTSET else st.Encoding.Listpack}
		w.obj.acct = st.storage_memory(&w.obj)
		w.s = &w.obj
		w.direct = true
	}
	set_write_mark(w)
	return w.s
}

set_write_create :: proc "contextless" (w: ^Set_Write, first: []u8, size_hint: int) -> st.Set {
	st.create_into(&w.obj, first, size_hint)
	w.s = &w.obj
	w.db, w.kp, w.vp = nil, nil, nil
	w.direct = true
	w.done = false
	set_write_mark(w)
	return w.s
}

@(private = "file")
set_write_mark :: #force_inline proc "contextless" (w: ^Set_Write) {
	when ODIN_DEBUG {
		w.open = true
		w.seen = set_write_digest(w.s)
	}
}

set_write_digest :: proc "contextless" (s: st.Set) -> u64 {
	h := u64(uintptr(rawptr(s.data))) ~ u64(uintptr(s.table)) << 1 ~ u64(s.encoding) << 59
	switch s.encoding {
	case .Intset, .Listpack:
		h ~= hash_bytes(st.raw_bytes(s))
	case .Hashtable:
		h ~= u64(s.table.count) * 0x9E3779B97F4A7C15 ~ u64(s.blob_content)
	}
	return h
}

set_write_intact :: proc "contextless" (w: ^Set_Write) -> bool {
	return !w.open || w.done || set_write_digest(w.s) == w.seen
}

set_write_close :: #force_inline proc "contextless" (w: ^Set_Write) {
	when ODIN_DEBUG {
		if !set_write_intact(w) {
			store_fatal("a set changed without a commit")
		}
	}
}

set_write_commit :: proc "contextless" (w: ^Set_Write) {
	if w.done {
		return
	}
	w.done = true
	when ODIN_DEBUG {
		if w.kp == nil || (w.direct && labels_on) {
			store_fatal("invalid set commit")
		}
	}
	s := w.s
	if !w.direct {
		set_sync(w.db, s)
		if set_direct_eligible(s) {
			slot_value_rewrite(w.db, w.kp, w.vp, rawptr(s.data), set_form(s), st.storage_memory(s) - s.acct)
			st.object_free(s)
		}
		return
	}
	if set_direct_eligible(s) {
		n := st.storage_memory(s)
		slot_value_rewrite(w.db, w.kp, w.vp, rawptr(s.data), set_form(s), n - s.acct)
		s.acct = n
		return
	}
	h := st.object_new(s.encoding)
	h^ = s^
	n := st.memory_usage(h)
	slot_value_rewrite(w.db, w.kp, w.vp, h, FORM_OBJECT, n - s.acct)
	h.acct = n
	st.maintenance_bind(h, w.db.sctx)
}

set_write_commit_new :: proc "contextless" (w: ^Set_Write, e: ^Entry) {
	w.done = true
	set_attach_value(e, w.s)
}

set_write_replace :: proc "contextless" (w: ^Set_Write, keeper: st.Set) {
	slot := Entry{db = w.db, kp = w.kp, vp = w.vp}
	set_write_commit(w)
	set_attach_value(&slot, keeper)
}

set_lookup :: proc(key: []u8, read: bool, view: ^Object_View) -> (e: ^Entry, s: st.Set, wrong: bool) {
	e = db_find_read(key) if read else db_find(key)
	if e == nil {
		return
	}
	if entry_type(e) != .Set {
		return e, nil, true
	}
	return e, set_of(e, view), false
}

set_lookup_write :: proc(key: []u8, w: ^Set_Write) -> (e: ^Entry, s: st.Set, wrong: bool) {
	e = db_find(key)
	if e == nil {
		return
	}
	if entry_type(e) != .Set {
		return e, nil, true
	}
	return e, set_write_open(w, e), false
}

reply_set_value :: proc(c: ^Conn, v: st.Member) {
	buf: [21]u8
	reply_bulk(c, st.value_bytes(v, &buf))
}

reply_set_members :: proc(c: ^Conn, s: st.Set) {
	reply_set(c, st.size(s))
	it := st.iterator(s)
	for {
		value, ok := st.next(&it)
		if !ok {
			break
		}
		reply_set_value(c, value)
	}
}

set_scratch_trim :: proc() {
	clear(&set_vals)
	clear(&set_srcs)
	clear(&set_views)
	st.popped_reset(&set_pop)
	if cap(set_vals) > 65536 {
		delete(set_vals)
		set_vals = nil
	}
	if cap(set_srcs) > 65536 {
		delete(set_srcs)
		set_srcs = nil
	}
	if cap(set_views) > 65536 {
		delete(set_views)
		set_views = nil
	}
	if cap(set_pop.arena) > 1 << 20 {
		delete(set_pop.arena)
		set_pop.arena = nil
	}
	if cap(set_pop.items) > 65536 {
		delete(set_pop.items)
		set_pop.items = nil
	}
}

set_sort_len :: proc(e: ^Entry) -> i64 {
	if e == nil {
		return 0
	}
	view: Object_View
	return i64(st.size(set_of(e, &view)))
}

set_sort_load :: proc(e: ^Entry) {
	if e == nil {
		return
	}
	view: Object_View
	s := set_of(e, &view)
	if s == nil {
		return
	}
	it := st.iterator(s)
	for {
		value, ok := st.next(&it)
		if !ok {
			break
		}
		buffer: [21]u8
		sort_add_element(st.value_bytes(value, &buffer))
	}
}

set_copy_dup :: proc(src: ^Entry) -> (obj: rawptr, extra: u64, ok: bool) {
	view: Object_View
	s := set_of(src, &view)
	if s == nil {
		return nil, 0, false
	}
	copy: st.Set_Object
	st.dup_into(s, &copy)
	form: u8
	obj, form = set_loaded_value(&copy)
	return obj, u64(form), true
}

set_copy_attach :: proc(dst: ^Entry, obj: rawptr, extra: u64) {
	if extra > FORM_OBJECT {
		entry_direct_attach(dst, obj, u8(extra), .Set, direct_value_bytes(obj))
		return
	}
	set_object_adopt(dst, cast(st.Set)obj)
}

cmd_sadd :: proc(c: ^Conn, argv: [][]u8) {
	pst.dirty_explicit = true
	key := argv[1]
	w: Set_Write
	defer set_write_close(&w)
	e, s, wrong := set_lookup_write(key, &w)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if s == nil {
		s = set_write_create(&w, argv[2], len(argv) - 2)
	} else {
		st.maybe_convert(s, len(argv) - 2)
	}
	added := 0
	for member in argv[2:] {
		added += int(st.add(s, member))
	}
	pst.dirty += i64(added)
	if e == nil {
		e, _ = db_upsert(key)
		set_write_commit_new(&w, e)
	} else {
		set_write_commit(&w)
	}
	if added > 0 {
		signal_key(key)
		notify(.Set, "sadd", key)
	}
	reply_int(c, i64(added))
}

cmd_srem :: proc(c: ^Conn, argv: [][]u8) {
	pst.dirty_explicit = true
	key := argv[1]
	w: Set_Write
	defer set_write_close(&w)
	_, s, wrong := set_lookup_write(key, &w)
	if wrong {
		reply_wrongtype(c)
		return
	}
	removed := 0
	if s != nil {
		for member in argv[2:] {
			removed += int(st.remove(s, member))
		}
	}
	pst.dirty += i64(removed)
	if removed > 0 {
		empty := st.size(s) == 0
		set_write_commit(&w)
		if empty {
			db_remove(key)
		}
		signal_key(key)
		notify(.Set, "srem", key)
		if empty {
			notify(.Generic, "del", key)
		}
	}
	reply_int(c, i64(removed))
}

cmd_smove :: proc(c: ^Conn, argv: [][]u8) {
	pst.dirty_explicit = true
	source, destination, member := argv[1], argv[2], argv[3]
	source_view, destination_view: Object_View
	_, src, wrong := set_lookup(source, false, &source_view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if src == nil {
		reply_int(c, 0)
		return
	}
	_, dst, bad := set_lookup(destination, false, &destination_view)
	if bad {
		reply_wrongtype(c)
		return
	}
	if !st.is_member(src, member) {
		reply_int(c, 0)
		return
	}
	if string(source) == string(destination) {
		reply_int(c, 1)
		return
	}
	ws: Set_Write
	defer set_write_close(&ws)
	src = set_write_open(&ws, db_find(source))
	st.remove(src, member)
	empty := st.size(src) == 0
	set_write_commit(&ws)
	if empty {
		db_remove(source)
	}
	signal_key(source)
	notify(.Set, "srem", source)
	if empty {
		notify(.Generic, "del", source)
	}
	wd: Set_Write
	defer set_write_close(&wd)
	de: ^Entry
	if dst == nil {
		dst = set_write_create(&wd, member, 1)
	} else {
		de = db_find(destination)
		dst = set_write_open(&wd, de)
	}
	added := st.add(dst, member)
	pst.dirty += 1 + i64(added)
	if de == nil {
		de, _ = db_upsert(destination)
		set_write_commit_new(&wd, de)
	} else {
		set_write_commit(&wd)
	}
	if added {
		signal_key(destination)
		notify(.Set, "sadd", destination)
	}
	reply_int(c, 1)
}

cmd_sismember :: proc(c: ^Conn, argv: [][]u8) {
	view: Object_View
	_, s, wrong := set_lookup(argv[1], true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	reply_int(c, i64(s != nil && st.is_member(s, argv[2])))
}

cmd_smismember :: proc(c: ^Conn, argv: [][]u8) {
	view: Object_View
	_, s, wrong := set_lookup(argv[1], true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	reply_array(c, len(argv) - 2)
	for member in argv[2:] {
		reply_int(c, i64(s != nil && st.is_member(s, member)))
	}
}

cmd_scard :: proc(c: ^Conn, argv: [][]u8) {
	view: Object_View
	_, s, wrong := set_lookup(argv[1], true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	reply_int(c, i64(st.size(s)))
}

spop_with_count :: proc(c: ^Conn, argv: [][]u8) {
	requested, valid := parse_i64(argv[2])
	if !valid {
		reply_error(c, "ERR value is out of range, must be positive")
		return
	}
	if requested < 0 {
		reply_error(c, "ERR value is out of range, must be positive")
		return
	}
	w: Set_Write
	defer set_write_close(&w)
	_, s, wrong := set_lookup_write(argv[1], &w)
	if wrong {
		reply_wrongtype(c)
		return
	}
	n := min(requested, i64(st.size(s)))
	reply_set(c, int(n))
	pst.dirty += n
	if n == 0 {
		return
	}
	st.popped_reset(&set_pop)
	all := int(n) == st.size(s)
	if all {
		sources := []st.Set{s}
		snapshot: st.Set_Object
		st.union_diff_into(sources, .Union, &snapshot)
		it := st.iterator(&snapshot)
		for {
			value, ok := st.next(&it)
			if !ok {
				break
			}
			st.popped_push(&set_pop, value)
		}
		st.release_storage(&snapshot)
	} else {
		keeper: st.Set_Object
		if st.spop_count_into(s, int(n), &set_pop, &keeper) {
			set_write_replace(&w, &keeper)
		}
	}
	for index in 0 ..< st.popped_len(&set_pop) {
		reply_set_value(c, st.popped_get(&set_pop, index))
	}
	set_write_commit(&w)
	if all {
		db_remove(argv[1])
		signal_key(argv[1])
		notify(.Set, "spop", argv[1])
		notify(.Generic, "del", argv[1])
		st.popped_reset(&set_pop)
		return
	}
	signal_key(argv[1])
	notify(.Set, "spop", argv[1])
	st.popped_reset(&set_pop)
}

cmd_spop :: proc(c: ^Conn, argv: [][]u8) {
	pst.dirty_explicit = true
	if len(argv) > 3 {
		reply_error(c, "ERR syntax error")
		return
	}
	if len(argv) == 3 {
		spop_with_count(c, argv)
		return
	}
	w: Set_Write
	defer set_write_close(&w)
	_, s, wrong := set_lookup_write(argv[1], &w)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if s == nil {
		reply_null(c)
		return
	}
	st.popped_reset(&set_pop)
	st.pop_random(s, &set_pop)
	pst.dirty += 1
	reply_set_value(c, st.popped_get(&set_pop, 0))
	empty := st.size(s) == 0
	set_write_commit(&w)
	if empty {
		db_remove(argv[1])
	}
	signal_key(argv[1])
	notify(.Set, "spop", argv[1])
	if empty {
		notify(.Generic, "del", argv[1])
	}
	st.popped_reset(&set_pop)
}

srandmember_with_count :: proc(c: ^Conn, argv: [][]u8) {
	count, valid := parse_i64(argv[2])
	if !valid {
		reply_error(c, "ERR value is not an integer or out of range")
		return
	}
	if count == min(i64) {
		reply_error(c, SRANDMEMBER_RANGE_ERROR)
		return
	}
	view: Object_View
	_, s, wrong := set_lookup(argv[1], true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if s == nil {
		reply_array(c, 0)
		return
	}
	n := min(count, i64(st.size(s))) if count >= 0 else -count
	reply_array(c, int(n))
	clear(&set_vals)
	if count >= 0 {
		st.random_unique(s, int(n), &set_vals)
		for value in set_vals {
			reply_set_value(c, value)
		}
	} else {
		remaining := n
		for remaining > 0 {
			clear(&set_vals)
			batch := min(remaining, st.SRANDMEMBER_REPLY_BATCH)
			st.random_with_repeats(s, int(batch), &set_vals)
			for value in set_vals {
				reply_set_value(c, value)
			}
			remaining -= batch
		}
	}
	clear(&set_vals)
}

cmd_srandmember :: proc(c: ^Conn, argv: [][]u8) {
	if len(argv) > 3 {
		reply_error(c, "ERR syntax error")
		return
	}
	if len(argv) == 3 {
		srandmember_with_count(c, argv)
		return
	}
	view: Object_View
	_, s, wrong := set_lookup(argv[1], true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if s == nil {
		reply_null(c)
	} else {
		reply_set_value(c, st.random_element(s))
	}
}

set_gather :: proc(c: ^Conn, keys: [][]u8) -> (ok: bool, empty: int) {
	clear(&set_srcs)
	resize(&set_views, len(keys))
	for key, index in keys {
		_, s, wrong := set_lookup(key, true, &set_views[index])
		if wrong {
			reply_wrongtype(c)
			clear(&set_srcs)
			return false, empty
		}
		append(&set_srcs, s)
		empty += int(s == nil)
	}
	return true, empty
}

set_store_delete :: proc(key: []u8) {
	removed, expired := db_remove(key)
	pst.dirty_explicit = true
	if removed {
		if !expired { pst.dirty += 1 }
		signal_key(key)
		notify(.Generic, "del", key)
	}
}

set_store_result :: proc(c: ^Conn, key: []u8, d: st.Set, event: string) {
	pst.dirty_explicit = true
	n := st.size(d)
	if n == 0 {
		st.release_storage(d)
		set_store_delete(key)
	} else {
		pst.dirty += 1
		e, _ := db_upsert(key)
		set_attach_value(e, d)
		entry_set_expire(e, 0)
		signal_key(key)
		notify(.Set, event, key)
	}
	reply_int(c, i64(n))
}

sinter_generic :: proc(c: ^Conn, keys: [][]u8, dstkey: []u8, store: bool) {
	if store { pst.dirty_explicit = true }
	ok, _ := set_gather(c, keys)
	if !ok {
		return
	}
	if store {
		result: st.Set_Object
		st.inter_store_into(set_srcs[:], &result)
		clear(&set_srcs)
		set_store_result(c, dstkey, &result, "sinterstore")
	} else {
		clear(&set_vals)
		st.inter_collect(set_srcs[:], &set_vals)
		reply_set(c, len(set_vals))
		for value in set_vals {
			reply_set_value(c, value)
		}
		clear(&set_vals)
		clear(&set_srcs)
	}
}

sunion_diff_generic :: proc(c: ^Conn, keys: [][]u8, dstkey: []u8, store: bool, op: st.Op) {
	if store { pst.dirty_explicit = true }
	ok, _ := set_gather(c, keys)
	if !ok {
		return
	}
	result: st.Set_Object
	st.union_diff_into(set_srcs[:], op, &result)
	clear(&set_srcs)
	if store {
		set_store_result(c, dstkey, &result, "sunionstore" if op == .Union else "sdiffstore")
	} else {
		reply_set_members(c, &result)
		st.release_storage(&result)
	}
}

cmd_smembers :: proc(c: ^Conn, argv: [][]u8) {
	view: Object_View
	_, s, wrong := set_lookup(argv[1], true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	reply_set_members(c, s)
}

cmd_sinter :: proc(c: ^Conn, argv: [][]u8) {
	sinter_generic(c, argv[1:], nil, false)
}

cmd_sinterstore :: proc(c: ^Conn, argv: [][]u8) {
	sinter_generic(c, argv[2:], argv[1], true)
}

cmd_sunion :: proc(c: ^Conn, argv: [][]u8) {
	sunion_diff_generic(c, argv[1:], nil, false, .Union)
}

cmd_sunionstore :: proc(c: ^Conn, argv: [][]u8) {
	sunion_diff_generic(c, argv[2:], argv[1], true, .Union)
}

cmd_sdiff :: proc(c: ^Conn, argv: [][]u8) {
	sunion_diff_generic(c, argv[1:], nil, false, .Diff)
}

cmd_sdiffstore :: proc(c: ^Conn, argv: [][]u8) {
	sunion_diff_generic(c, argv[2:], argv[1], true, .Diff)
}

cmd_sintercard :: proc(c: ^Conn, argv: [][]u8) {
	numkeys, valid := parse_i64(argv[1])
	if !valid || numkeys <= 0 {
		reply_error(c, "ERR numkeys should be greater than 0")
		return
	}
	if numkeys > i64(len(argv) - 2) {
		reply_error(c, "ERR Number of keys can't be greater than number of args")
		return
	}
	limit := i64(0)
	end := 2 + int(numkeys)
	for position := end; position < len(argv); position += 2 {
		if position + 1 >= len(argv) || !eq_nocase(argv[position], "limit") {
			reply_error(c, "ERR syntax error")
			return
		}
		limit, valid = parse_i64(argv[position + 1])
		if !valid || limit < 0 {
			reply_error(c, "ERR LIMIT can't be negative")
			return
		}
	}
	ok, _ := set_gather(c, argv[2:end])
	if ok {
		reply_int(c, i64(st.inter_card(set_srcs[:], int(limit))))
		clear(&set_srcs)
	}
}

reply_cursor :: proc(c: ^Conn, v: u64) {
	buffer: [21]u8
	n := format_u64(raw_data(buffer[:]), v)
	reply_bulk(c, buffer[:n])
}

cmd_sscan :: proc(c: ^Conn, argv: [][]u8) {
	cursor, valid := ht.parse_scan_cursor(argv[2])
	if !valid {
		reply_error(c, "ERR invalid cursor")
		return
	}
	view: Object_View
	_, s, wrong := set_lookup(argv[1], true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if s == nil {
		reply_array(c, 2)
		reply_cursor(c, 0)
		reply_array(c, 0)
		return
	}
	opts, err := ht.parse_scan_options(argv[3:], false)
	if err != .None {
		reply_hash_error(c, err)
		return
	}
	clear(&set_vals)
	next_cursor := st.scan(s, cursor, opts.count, &set_vals)
	if opts.use_pattern {
		write := 0
		for value in set_vals {
			buffer: [21]u8
			if glob_match(opts.pattern, st.value_bytes(value, &buffer), false) {
				set_vals[write] = value
				write += 1
			}
		}
		resize(&set_vals, write)
	}
	reply_array(c, 2)
	reply_cursor(c, next_cursor)
	reply_array(c, len(set_vals))
	for value in set_vals {
		reply_set_value(c, value)
	}
	clear(&set_vals)
}

@(init)
register_set_commands :: proc "contextless" () {
	register_commands(set_commands[:])
}

set_resize_tick :: proc "contextless" () {
	if !st.maintenance_pending() {
		return
	}
	deadline := now_ns() + 150_000
	scans, moves, grants := 4096, 256, 64
	empty, visits := 0, 0
	finished := false
	for grants > 0 && empty < len(db_parts) && visits < 128 && !finished {
		visits += 1
		d := db_parts[set_resize_db_next]
		set_resize_db_next = (set_resize_db_next + 1) % len(db_parts)
		if d.sctx.resize_head == nil {
			empty += 1
			continue
		}
		empty = 0
		for _ in 0 ..< 16 {
			h, work := st.maintenance_step(d.sctx, min(scans, st.RESIZE_WRITE_SCANS), min(moves, st.RESIZE_WRITE_MOVES))
			if h == nil {
				break
			}
			grants -= 1
			scans -= work.scanned
			moves -= work.moved
			set_sync((^Db)(d.sctx.owner), h)
			if grants == 0 || scans == 0 || moves == 0 || now_ns() >= deadline {
				finished = true
				break
			}
		}
	}
	if owners_on && len(owner_active[.Set_Resize]) > 0 && now_ns() < deadline {
		context = runtime.default_context()
		owner_resize_tick(.Set_Resize, deadline)
	}
	st.maintenance_release(deadline_ns = now_ns() + 50_000)
}
