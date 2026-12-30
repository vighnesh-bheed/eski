package main

import "base:intrinsics"
import ht "hashtype"
import ld "ldfloat"
import lp "listpack"
import st "settype"
import zt "zsettype"


ERR_WRONGTYPE :: ht.WRONGTYPE_ERROR

FIELD_SWEEP_BATCH :: 1000

hash_db_next: int

hash_tick_due: i64
hash_owners_first: bool

stat_expired_subkeys: i64

@(private)
hash_ints: [dynamic]i64

@(private)
hash_fields: [dynamic]ht.Value

@(private)
hash_values: [dynamic]ht.Value

@(private)
hash_expired: [dynamic]ht.Expired_Hash

@(private)
hash_ldbuf: [ld.MAX_LONG_DOUBLE_CHARS]u8

@(cold)
reply_wrongtype :: #force_no_inline proc(c: ^Conn) {
	reply_error(c, ERR_WRONGTYPE)
}

entry_is_string :: #force_inline proc "contextless" (e: ^Entry) -> bool {
	return e.kp.small.tag.val_form < FORM_OBJECT
}

hash_store_init :: proc() {
	ht.set_hash_seed(rng_next())
	lp.lp_srand(rng_next())
	ht.field_expired_hook = aof_hash_field_expired
}

@(private)
hash_now :: #force_inline proc "contextless" () -> u64 {
	return u64(expire_now())
}

@(private)
hash_key_ref_free :: proc "contextless" (h: ht.Hash) {
	k := ht.key_ref(h)
	if k != nil {
		intrinsics.atomic_sub_explicit(&storage_metadata_owned, (^int)(k)^ + 16, .Relaxed)
		mem_free(k)
		ht.set_key_ref(h, nil)
	}
}

@(private)
hash_key_ref_new :: proc "contextless" (key: []u8, registry: ^ht.Registry) -> rawptr {
	n := len(key)
	p := mem_alloc(n + 16)
	if p == nil { store_fatal("out of memory") }
	intrinsics.atomic_add_explicit(&storage_metadata_owned, n + 16, .Relaxed)
	(^int)(p)^ = n
	(^^ht.Registry)(rawptr(uintptr(p) + 8))^ = registry
	if n > 0 { intrinsics.mem_copy_non_overlapping(&p[16], raw_data(key), n) }
	return p
}

@(private)
hash_key_ref_bytes :: #force_inline proc "contextless" (ref: rawptr) -> []u8 {
	p := ([^]u8)(ref)
	return p[16:16 + (^int)(p)^]
}

hash_key_ref_registry :: proc "contextless" (ref: rawptr) -> ^ht.Registry {
	return (^^ht.Registry)(rawptr(uintptr(ref) + 8))^
}

hash_key_ref_move :: proc "contextless" (ref: rawptr, registry: ^ht.Registry) {
	if ref != nil { (^^ht.Registry)(rawptr(uintptr(ref) + 8))^ = registry }
}

object_release :: proc "contextless" (type: Obj_Type, obj: rawptr) -> int {
	if type == .Vectorset {
		return vset_object_release(obj)
	}
	if type == .Json {
		return json_object_release(obj)
	}
	if type != .Hash || obj == nil {
		return 0
	}
	h := ht.Hash(obj)
	n := h.acct
	hash_key_ref_free(h)
	ht.destroy(h)
	return n
}

object_move :: proc "contextless" (type: Obj_Type, obj: rawptr, from: ^Db, to: ^Db) -> int {
	if type == .Vectorset {
		return vset_object_moved(obj)
	}
	if type == .Json {
		return object_held_of(type, obj)
	}
	if type != .Hash || obj == nil {
		return 0
	}
	h := ht.Hash(obj)
	hash_move_registry(h, from, to)
	return h.chg if labels_on else h.acct
}

@(private)
hash_sort_buf: [lp.DECIMAL_BUFFER_BYTES]u8

hash_sort_field :: proc(key: []u8, e: ^Entry, field: []u8) -> (val: []u8, ok: bool) {
	view: Object_View
	h := hash_of(e, &view)
	if h == nil {
		return nil, false
	}
	elsewhere := label_entry_foreign(e)
	v, read := ht.get(h, field, hash_now(), !elsewhere)
	if .Live not_in read {
		if elsewhere {
			if _, _, held := ht.get_raw(h, field); held {
				sort_stepped_expired = true
			}
		}
		hash_lazy(key, e, h, read)
		return nil, false
	}
	return ht.value_bytes(v, &hash_sort_buf), true
}

hash_copy_dup :: proc(src: ^Entry) -> (obj: rawptr, min_expire: u64, ok: bool) {
	view: Object_View
	h := hash_of(src, &view)
	if h == nil {
		return nil, ht.DEADLINE_UNSET, false
	}
	if entry_is_direct(src) {
		return lp.lp_dup(h.lp), HASH_COPY_PACKED, true
	}
	d, at := ht.duplicate(h)
	d.acct = ht.memory_usage(d)
	return d, at, true
}

hash_copy_attach :: proc(dst: ^Entry, key: []u8, obj: rawptr, min_expire: u64) {
	if min_expire == HASH_COPY_PACKED {
		entry_direct_attach(dst, obj, FORM_PACKED, .Hash, direct_value_bytes(obj))
		view := ht.Hash_Object{lp = ([^]u8)(obj)}
		search_hash_changed(dst.db, key, &view)
		return
	}
	h := ht.Hash(obj)
	if min_expire == ht.DEADLINE_UNSET && hash_direct_eligible(h) {
		v := h^
		ht.object_free(h)
		entry_direct_attach(dst, rawptr(v.lp), FORM_PACKED, .Hash, ht.storage_memory(&v))
		search_hash_changed(dst.db, key, &v)
		return
	}
	entry_object_attach(dst, h, .Hash, h.acct)
	ht.maintenance_bind(h, dst.db.hreg)
	if min_expire != ht.DEADLINE_UNSET {
		ht.set_key_ref(h, hash_key_ref_new(key, dst.db.hreg))
		ht.registry_add(dst.db.hreg, h, min_expire)
	}
	search_hash_changed(dst.db, key, h)
}

hash_loaded_value :: proc "contextless" (h: ht.Hash) -> (obj: rawptr, form: u8) {
	if hash_direct_eligible(h) {
		return rawptr(h.lp), FORM_PACKED
	}
	o := ht.object_new()
	o^ = h^
	return o, 0
}

c_atoi :: proc "contextless" (s: []u8) -> i64 {
	i := 0
	for i < len(s) && (s[i] == ' ' || (s[i] >= '\t' && s[i] <= '\r')) {
		i += 1
	}
	neg := false
	if i < len(s) && (s[i] == '+' || s[i] == '-') {
		neg = s[i] == '-'
		i += 1
	}
	v: i64 = 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		v = v * 10 + i64(s[i] - '0')
		i += 1
	}
	return -v if neg else v
}

hash_memory :: proc "contextless" (obj: rawptr) -> int {
	return ht.memory_usage(ht.Hash(obj))
}

hash_subexpiry :: proc "contextless" (db: ^Db) -> int {
	return ht.registry_len(db.hreg)
}

@(private)
hash_sync :: #force_inline proc "contextless" (db: ^Db, h: ht.Hash) {
	m := ht.memory_usage(h)
	d := m - h.acct
	if labels_on {
		c := ht.charge(h)
		object_charged(db, d, c - h.chg)
		h.chg = c
		h.acct = m
	} else if d != 0 {
		h.acct = m
		object_account(db, d)
	}
	ht.maintenance_bind(h, db.hreg)
}

@(private)
hash_done :: #force_inline proc "contextless" (e: ^Entry, h: ht.Hash, index_change: bool = true) {
	hash_sync(e.db, h)
	if index_change && search_active_in(e.db) {
		search_hash_changed(e.db, key_bytes(e.kp, &e.db.slab), h)
	}
}

HASH_COPY_PACKED :: ht.DEADLINE_UNSET - 1

Hash_Write :: struct {
	obj:    ht.Hash_Object,
	h:      ht.Hash,
	db:     ^Db,
	kp:     ^Key_Handle,
	vp:     ^Val_Handle,
	seen:   u64,
	direct: bool,
	done:   bool,
	open:   bool,
}

hash_direct_eligible :: #force_inline proc "contextless" (h: ht.Hash) -> bool {
	return !labels_on && h.encoding == .Listpack && h.hfe == nil
}

hash_of :: #force_inline proc "contextless" (e: ^Entry, view: ^Object_View) -> ht.Hash {
	return ht.Hash(entry_object_read(e, .Hash, view))
}

hash_write_open :: proc "contextless" (w: ^Hash_Write, e: ^Entry) -> ht.Hash {
	w.db, w.kp, w.vp = e.db, e.kp, e.vp
	w.done = false
	if e.kp.small.tag.val_form == FORM_OBJECT {
		w.h = ht.Hash(rawptr(e.vp.ref.addr))
		w.direct = false
	} else {
		w.obj = {lp = ([^]u8)(rawptr(e.vp.ref.addr)), encoding = .Listpack}
		w.obj.acct = ht.storage_memory(&w.obj)
		w.h = &w.obj
		w.direct = true
	}
	hash_write_mark(w)
	return w.h
}

hash_write_create :: proc "contextless" (w: ^Hash_Write) -> ht.Hash {
	ht.init(&w.obj)
	w.h = &w.obj
	w.db, w.kp, w.vp = nil, nil, nil
	w.direct = true
	w.done = false
	hash_write_mark(w)
	return w.h
}

@(private = "file")
hash_write_mark :: #force_inline proc "contextless" (w: ^Hash_Write) {
	when ODIN_DEBUG {
		w.open = true
		w.seen = hash_write_digest(w.h)
	}
}

hash_write_digest :: proc "contextless" (h: ht.Hash) -> u64 {
	d := u64(uintptr(rawptr(h.lp))) ~ u64(uintptr(h.table)) << 1 ~ u64(uintptr(h.hfe)) << 2 ~ u64(h.encoding) << 59
	if h.encoding != .Hashtable {
		return d ~ hash_bytes(ht.listpack_bytes(h))
	}
	if h.table == nil {
		return d ~ hash_bytes(h.lp[:int(ht.compact_of(h).used)])
	}
	t := h.table
	return d ~ u64(t.count) * 0x9E3779B97F4A7C15 ~ u64(t.blob_bytes) << 13 ~ u64(t.blob_content) << 29 ~ u64(t.vol_len) << 41 ~ u64(t.cap) << 7
}

hash_write_intact :: proc "contextless" (w: ^Hash_Write) -> bool {
	return !w.open || w.done || hash_write_digest(w.h) == w.seen
}

hash_write_close :: #force_inline proc "contextless" (w: ^Hash_Write) {
	when ODIN_DEBUG {
		if !hash_write_intact(w) {
			store_fatal("a hash changed without a commit")
		}
	}
}

hash_write_commit :: proc "contextless" (w: ^Hash_Write) {
	if w.done {
		return
	}
	w.done = true
	when ODIN_DEBUG {
		if w.kp == nil || (w.direct && labels_on) {
			store_fatal("invalid hash commit")
		}
	}
	h := w.h
	if !w.direct {
		hash_sync(w.db, h)
		if hash_direct_eligible(h) {
			slot_value_rewrite(w.db, w.kp, w.vp, rawptr(h.lp), FORM_PACKED, ht.storage_memory(h) - h.acct)
			w.obj = h^
			ht.object_free(h)
			w.h = &w.obj
		}
		return
	}
	if hash_direct_eligible(h) {
		n := ht.storage_memory(h)
		slot_value_rewrite(w.db, w.kp, w.vp, rawptr(h.lp), FORM_PACKED, n - h.acct)
		h.acct = n
		return
	}
	o := ht.object_new()
	o^ = h^
	n := ht.memory_usage(o)
	slot_value_rewrite(w.db, w.kp, w.vp, o, FORM_OBJECT, n - h.acct)
	o.acct = n
	ht.maintenance_bind(o, w.db.hreg)
	w.h = o
}

hash_write_commit_new :: proc "contextless" (w: ^Hash_Write, e: ^Entry) {
	w.done = true
	w.db = e.db
	if hash_direct_eligible(w.h) {
		entry_direct_attach(e, rawptr(w.h.lp), FORM_PACKED, .Hash, ht.storage_memory(w.h))
		return
	}
	o := ht.object_new()
	o^ = w.h^
	o.acct = ht.memory_usage(o)
	entry_object_attach(e, o, .Hash, o.acct)
	ht.maintenance_bind(o, e.db.hreg)
	w.h = o
}

hash_write_promote :: proc "contextless" (w: ^Hash_Write) -> ht.Hash {
	if !w.direct {
		return w.h
	}
	o := ht.object_new()
	o^ = w.obj
	n := ht.memory_usage(o)
	slot_value_rewrite(w.db, w.kp, w.vp, o, FORM_OBJECT, n - w.obj.acct)
	o.acct = n
	w.h = o
	w.direct = false
	hash_write_mark(w)
	return o
}

hash_write_done :: proc(w: ^Hash_Write, key: []u8, e: ^Entry, index_change := true) {
	if e == nil {
		created, _ := db_upsert(key)
		hash_write_commit_new(w, created)
	} else {
		hash_write_commit(w)
	}
	if index_change {
		search_hash_changed(w.db, key, w.h)
	}
}

hash_write_abandon :: proc(w: ^Hash_Write, e: ^Entry) {
	if e == nil {
		ht.discard(w.h)
		w.done = true
		return
	}
	hash_write_commit(w)
}

@(private)
hash_write_reset :: proc(w: ^Hash_Write, e: ^Entry, key: []u8) {
	hash_key_ref_free(w.h)
	ht.reset(w.h)
	entry_set_expire(e, 0)
	search_hash_changed(w.db, key, nil)
}

hash_lookup :: proc(key: []u8, read: bool, view: ^Object_View) -> (e: ^Entry, h: ht.Hash, wrong: bool) {
	e = db_find_read(key) if read else db_find(key)
	if e == nil {
		return
	}
	h = hash_of(e, view)
	wrong = h == nil
	return
}

hash_lookup_write :: proc(key: []u8, w: ^Hash_Write) -> (e: ^Entry, h: ht.Hash, wrong: bool) {
	e = db_find(key)
	if e == nil {
		return
	}
	if entry_type(e) != .Hash {
		return e, nil, true
	}
	return e, hash_write_open(w, e), false
}

@(private)
reply_hash_value :: #force_inline proc(c: ^Conn, v: ht.Value) {
	if v.is_int {
		reply_bulk_int(c, v.ival)
	} else {
		reply_bulk(c, v.str)
	}
}

@(private)
reply_hash_error :: proc(c: ^Conn, err: ht.Error) {
	reply_error_parts(c, "ERR ", ht.error_message(err))
}

@(private)
format_u64 :: proc "contextless" (dst: [^]u8, v: u64) -> int {
	tmp: [24]u8
	n := 0
	x := v
	for {
		tmp[n] = u8('0' + x % 10)
		n += 1
		x /= 10
		if x == 0 {
			break
		}
	}
	for i in 0 ..< n {
		dst[i] = tmp[n - 1 - i]
	}
	return n
}

@(private)
hash_commands := [?]Command {
	{"hset", cmd_hset, -4},
	{"hmset", cmd_hmset, -4},
	{"hsetnx", cmd_hsetnx, 4},
	{"hget", cmd_hget, 3},
	{"hmget", cmd_hmget, -3},
	{"hgetall", cmd_hgetall, 2},
	{"hkeys", cmd_hkeys, 2},
	{"hvals", cmd_hvals, 2},
	{"hlen", cmd_hlen, 2},
	{"hexists", cmd_hexists, 3},
	{"hstrlen", cmd_hstrlen, 3},
	{"hdel", cmd_hdel, -3},
	{"hincrby", cmd_hincrby, 4},
	{"hincrbyfloat", cmd_hincrbyfloat, 4},
	{"hrandfield", cmd_hrandfield, -2},
	{"hscan", cmd_hscan, -3},
	{"hexpire", cmd_hexpire, -6},
	{"hpexpire", cmd_hpexpire, -6},
	{"hexpireat", cmd_hexpireat, -6},
	{"hpexpireat", cmd_hpexpireat, -6},
	{"httl", cmd_httl, -5},
	{"hpttl", cmd_hpttl, -5},
	{"hexpiretime", cmd_hexpiretime, -5},
	{"hpexpiretime", cmd_hpexpiretime, -5},
	{"hpersist", cmd_hpersist, -5},
}

@(init)
register_hash_commands :: proc "contextless" () {
	register_commands(hash_commands[:])
}

COLLECTION_WRITE_SCALE :: 16

hash_resize_db_next: int

collections_resize_by_writes :: proc "contextless" (only: bool) {
	scale := COLLECTION_WRITE_SCALE if only else 1
	ht.resize_write_scale = scale
	st.resize_write_scale = scale
	zt.resize_write_scale = scale
}

collections_upkeep_due :: proc "contextless" () -> bool {
	if labels_on {
		return ht.maintenance_retiring() || st.maintenance_retiring() || zt.maintenance_retiring()
	}
	return ht.maintenance_pending() || st.maintenance_pending() || zt.maintenance_pending()
}

hash_resize_tick :: proc "contextless" () {
	if !ht.maintenance_pending() {
		return
	}
	deadline := now_ns() + 150_000
	scans, moves, grants := 4096, 256, 64
	empty, visits := 0, 0
	finished := labels_on
	for grants > 0 && empty < len(db_parts) && visits < 128 && !finished {
		visits += 1
		d := db_parts[hash_resize_db_next]
		hash_resize_db_next = (hash_resize_db_next + 1) % len(db_parts)
		if d.hreg.resize_head == nil {
			empty += 1
			continue
		}
		empty = 0
		for _ in 0 ..< 16 {
			h, work := ht.maintenance_step(d.hreg, min(scans, ht.RESIZE_WRITE_SCANS), min(moves, ht.RESIZE_WRITE_MOVES))
			if h == nil {
				break
			}
			grants -= 1
			scans -= work.scanned
			moves -= work.moved
			hash_sync((^Db)(d.hreg.owner), h)
			if grants == 0 || scans == 0 || moves == 0 || now_ns() >= deadline {
				finished = true
				break
			}
		}
	}
	ht.maintenance_release(deadline_ns = now_ns() + 50_000)
}
