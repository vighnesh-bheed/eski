package main

import ht "hashtype"
import lp "listpack"

hset_generic :: proc(c: ^Conn, argv: [][]u8, name: string) {
	pst.dirty_explicit = true
	if len(argv) < 4 || len(argv) % 2 != 0 {
		reply_wrong_args(c, name)
		return
	}
	key := argv[1]
	w: Hash_Write
	defer hash_write_close(&w)
	e, h, wrong := hash_lookup_write(key, &w)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if e == nil {
		h = hash_write_create(&w)
	}
	created := ht.hset(h, argv[2:])
	pst.dirty += i64((len(argv) - 2) / 2)
	hash_write_done(&w, key, e)
	signal_key(key)
	notify(.Hash, "hset", key)
	if name == "hmset" {
		reply_ok(c)
	} else {
		reply_int(c, i64(created))
	}
}

cmd_hset :: proc(c: ^Conn, argv: [][]u8) {
	hset_generic(c, argv, "hset")
}

cmd_hmset :: proc(c: ^Conn, argv: [][]u8) {
	hset_generic(c, argv, "hmset")
}

cmd_hsetnx :: proc(c: ^Conn, argv: [][]u8) {
	pst.dirty_explicit = true
	key := argv[1]
	w: Hash_Write
	defer hash_write_close(&w)
	e, h, ok := hash_write_prepare(c, key, argv[2], &w, true)
	if !ok {
		return
	}
	ht.set(h, argv[2], argv[3])
	pst.dirty += 1
	hash_write_done(&w, key, e)
	signal_key(key)
	notify(.Hash, "hset", key)
	reply_int(c, 1)
}

cmd_hget :: proc(c: ^Conn, argv: [][]u8) {
	key := argv[1]
	view: Object_View
	e, h, wrong := hash_lookup(key, true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if h == nil {
		reply_null(c)
		return
	}
	v, read := ht.get(h, argv[2], hash_now(), !expiry_deletion_paused() && !label_entry_foreign(e))
	if .Live in read {
		reply_hash_value(c, v)
	} else {
		reply_null(c)
		hash_lazy(key, e, h, read)
	}
}

cmd_hmget :: proc(c: ^Conn, argv: [][]u8) {
	key := argv[1]
	view: Object_View
	e, h, wrong := hash_lookup(key, true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	reply_array(c, len(argv) - 2)
	if h == nil {
		for _ in argv[2:] {
			reply_null(c)
		}
		return
	}
	changed := false
	empty := false
	notify_expired := false
	now := hash_now()
	for field in argv[2:] {
		if empty {
			reply_null(c)
			continue
		}
		v, read := ht.get(h, field, now, !expiry_deletion_paused() && !label_entry_foreign(e))
		if .Live in read {
			reply_hash_value(c, v)
		} else {
			reply_null(c)
			if .Reaped in read {
				stat_expired_subkeys += 1
				signal_key_expired(key, cur_db())
				changed = true
				empty = .Emptied in read
				notify_expired = notify_expired || .Emptied not_in read
			}
		}
	}
	if changed {
		if empty {
			db_remove(key)
		} else {
			hash_sync(e.db, h)
			search_hash_changed(e.db, key, h)
		}
		if notify_expired {
			notify(.Hash, "hexpired", key)
			if empty {
				notify(.Generic, "del", key)
			}
		}
	}
}

hgetall_generic :: proc(c: ^Conn, argv: [][]u8, keys, vals: bool) {
	view: Object_View
	_, h, wrong := hash_lookup(argv[1], true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	n := 0
	now := hash_now()
	if h != nil {
		n = ht.length_live(h, now)
	}
	if keys && vals {
		reply_map(c, n)
	} else {
		reply_array(c, n)
	}
	if h == nil {
		return
	}
	it := ht.iterator_live(h, now)
	for ht.next(&it) {
		if keys {
			reply_hash_value(c, ht.current_field(&it))
		}
		if vals {
			reply_hash_value(c, ht.current_value(&it))
		}
	}
}

cmd_hgetall :: proc(c: ^Conn, argv: [][]u8) {
	hgetall_generic(c, argv, true, true)
}

cmd_hkeys :: proc(c: ^Conn, argv: [][]u8) {
	hgetall_generic(c, argv, true, false)
}

cmd_hvals :: proc(c: ^Conn, argv: [][]u8) {
	hgetall_generic(c, argv, false, true)
}

cmd_hlen :: proc(c: ^Conn, argv: [][]u8) {
	view: Object_View
	_, h, wrong := hash_lookup(argv[1], true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	reply_int(c, i64(ht.length(h)))
}

cmd_hexists :: proc(c: ^Conn, argv: [][]u8) {
	key := argv[1]
	view: Object_View
	e, h, wrong := hash_lookup(key, true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if h == nil {
		reply_int(c, 0)
		return
	}
	found, read := ht.exists(h, argv[2], hash_now(), !expiry_deletion_paused() && !label_entry_foreign(e))
	reply_int(c, i64(found))
	hash_lazy(key, e, h, read)
}

cmd_hstrlen :: proc(c: ^Conn, argv: [][]u8) {
	key := argv[1]
	view: Object_View
	e, h, wrong := hash_lookup(key, true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if h == nil {
		reply_int(c, 0)
		return
	}
	n, read := ht.field_strlen(h, argv[2], hash_now(), !expiry_deletion_paused() && !label_entry_foreign(e))
	reply_int(c, i64(n))
	hash_lazy(key, e, h, read)
}

cmd_hdel :: proc(c: ^Conn, argv: [][]u8) {
	pst.dirty_explicit = true
	key := argv[1]
	w: Hash_Write
	defer hash_write_close(&w)
	e, h, wrong := hash_lookup_write(key, &w)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if h == nil {
		reply_int(c, 0)
		return
	}
	n, empty := ht.hdel(h, argv[2:])
	pst.dirty += i64(n)
	if n > 0 {
		hash_write_done(&w, key, e, !empty)
		if empty {
			search_hash_changed(w.db, key, nil, true)
			db_remove(key)
		}
		signal_key(key)
		notify(.Hash, "hdel", key)
		if empty {
			notify(.Generic, "del", key)
		}
	}
	reply_int(c, i64(n))
}

hash_write_prepare :: proc(c: ^Conn, key: []u8, field: []u8, w: ^Hash_Write, absent: bool) -> (e: ^Entry, h: ht.Hash, ok: bool) {
	wrong: bool
	e, h, wrong = hash_lookup_write(key, w)
	if wrong {
		reply_wrongtype(c)
		return nil, nil, false
	}
	if e == nil {
		return nil, hash_write_create(w), true
	}
	_, read := ht.get(h, field, hash_now())
	if absent && .Live in read {
		reply_int(c, 0)
		return nil, nil, false
	}
	if .Reaped in read {
		stat_expired_subkeys += 1
		if .Emptied in read {
			hash_write_reset(w, e, key)
		}
		hash_notify_lazy(key, read)
		if .Emptied in read {
			notify(.New, "new", key)
		}
	}
	return e, h, true
}

cmd_hincrby :: proc(c: ^Conn, argv: [][]u8) {
	incr, err := ht.parse_incrby_increment(argv[3])
	if err != .None {
		reply_hash_error(c, err)
		return
	}
	key := argv[1]
	w: Hash_Write
	defer hash_write_close(&w)
	e, h, ok := hash_write_prepare(c, key, argv[2], &w, false)
	if !ok {
		return
	}
	result, incr_err := ht.incrby(h, argv[2], incr, hash_now())
	if incr_err != .None {
		hash_write_abandon(&w, e)
		reply_hash_error(c, incr_err)
		return
	}
	hash_write_done(&w, key, e)
	signal_key(key)
	notify(.Hash, "hincrby", key)
	reply_int(c, result)
}

cmd_hincrbyfloat :: proc(c: ^Conn, argv: [][]u8) {
	incr, err := ht.parse_incrbyfloat_increment(argv[3])
	if err != .None {
		reply_hash_error(c, err)
		return
	}
	key := argv[1]
	w: Hash_Write
	defer hash_write_close(&w)
	e, h, ok := hash_write_prepare(c, key, argv[2], &w, false)
	if !ok {
		return
	}
	result, incr_err := ht.incrbyfloat(h, argv[2], incr, hash_ldbuf[:], hash_now())
	if incr_err != .None {
		hash_write_abandon(&w, e)
		reply_hash_error(c, incr_err)
		return
	}
	hash_write_done(&w, key, e)
	signal_key(key)
	notify(.Hash, "hincrbyfloat", key)
	reply_bulk(c, result)
}

reply_random_pairs :: proc(c: ^Conn, with_values: bool) {
	for field, i in hash_fields {
		if with_values && c.resp == 3 {
			reply_array(c, 2)
		}
		reply_hash_value(c, field)
		if with_values {
			reply_hash_value(c, hash_values[i])
		}
	}
}

@(private = "file")
hrandfield_keep_streaming :: proc(c: ^Conn) -> bool {
	if !lua_capture_allow(c, 0) {
		return false
	}
	over := c.fd >= 0 && obuf_normal_limited && .Subscribed not_in c.ps && obuf_class_over(c, .Normal, &c.obuf_soft)
	if over {
		c.close_after = true
	}
	return !over
}

@(private = "file")
hrandfield_page :: proc(c: ^Conn, h: ht.Hash, size: int, with_values: bool) {
	clear(&hash_fields)
	clear(&hash_values)
	ht.random_with_repeats(h, size, with_values, &hash_fields, &hash_values)
	reply_random_pairs(c, with_values)
}

@(private = "file")
hrandfield_counted :: proc(c: ^Conn, key: []u8, count: i64, with_values: bool) {
	view: Object_View
	e, h, wrong := hash_lookup(key, true, &view)
	switch {
	case wrong:
		reply_wrongtype(c)
		return
	case h == nil || hash_read_expired(key, e, h):
		reply_array(c, 0)
		return
	}
	snap, made := hash_live_snapshot(e, h)
	defer if made {
		ht.destroy(snap)
	}
	h = snap
	defer {
		clear(&hash_fields)
		clear(&hash_values)
	}
	per_pick := 2 if with_values && c.resp != 3 else 1
	if count >= 0 {
		wanted := min(count, i64(ht.length(h)))
		reply_array(c, int(wanted) * per_pick)
		if wanted > 0 {
			clear(&hash_fields)
			clear(&hash_values)
			ht.random_unique(h, int(wanted), with_values, &hash_fields, &hash_values)
			reply_random_pairs(c, with_values)
		}
		return
	}
	picks := -count
	reply_array(c, int(picks) * per_pick)
	pages := (picks - 1) / ht.RANDOM_PICK_BATCH + 1
	tail := int(picks - (pages - 1) * ht.RANDOM_PICK_BATCH)
	for page in 1 ..= pages {
		hrandfield_page(c, h, ht.RANDOM_PICK_BATCH if page < pages else tail, with_values)
		if !hrandfield_keep_streaming(c) {
			break
		}
	}
}

cmd_hrandfield :: proc(c: ^Conn, argv: [][]u8) {
	args, err := ht.parse_hrandfield_args(argv[2:])
	if err != .None {
		reply_hash_error(c, err)
		return
	}
	key := argv[1]
	if args.has_count {
		hrandfield_counted(c, key, args.count, args.with_values)
		return
	}
	view: Object_View
	e, h, wrong := hash_lookup(key, true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	if h == nil || hash_read_expired(key, e, h) {
		reply_null(c)
		return
	}
	snap, made := hash_live_snapshot(e, h)
	defer if made {
		ht.destroy(snap)
	}
	field, _ := ht.random_element(snap)
	reply_hash_value(c, field)
}

cmd_hscan :: proc(c: ^Conn, argv: [][]u8) {
	cursor, valid := ht.parse_scan_cursor(argv[2])
	if !valid {
		reply_hash_error(c, .Invalid_Cursor)
		return
	}
	view: Object_View
	_, h, wrong := hash_lookup(argv[1], true, &view)
	if wrong {
		reply_wrongtype(c)
		return
	}
	clear(&hash_fields)
	if h == nil {
		reply_array(c, 2)
		reply_bulk(c, transmute([]u8)string("0"))
		reply_array(c, 0)
		return
	}
	opts, err := ht.parse_scan_options(argv[3:], true)
	if err != .None {
		reply_hash_error(c, err)
		return
	}
	next_cursor := ht.scan(h, cursor, opts, &hash_fields, hash_now())
	buf: [21]u8
	n := format_u64(raw_data(buf[:]), next_cursor)
	reply_array(c, 2)
	reply_bulk(c, buf[:n])
	reply_array(c, len(hash_fields))
	for v in hash_fields {
		reply_hash_value(c, v)
	}
	clear(&hash_fields)
}

@(private = "file")
hash_read_expired :: proc(key: []u8, e: ^Entry, h: ht.Hash) -> bool {
	if label_entry_foreign(e) {
		return ht.length_live(h, hash_now()) == 0
	}
	return hash_expire_if_needed(key, e, h)
}

@(private = "file")
hash_snapshot_field: [lp.DECIMAL_BUFFER_BYTES]u8

@(private = "file")
hash_snapshot_value: [lp.DECIMAL_BUFFER_BYTES]u8

@(private = "file")
hash_live_snapshot :: proc(e: ^Entry, h: ht.Hash) -> (snap: ht.Hash, made: bool) {
	if !label_entry_foreign(e) {
		return h, false
	}
	now := hash_now()
	if ht.length_live(h, now) == ht.length(h) {
		return h, false
	}
	snap = ht.create()
	it := ht.iterator_live(h, now)
	for ht.next(&it) {
		f := ht.value_bytes(ht.current_field(&it), &hash_snapshot_field)
		v := ht.value_bytes(ht.current_value(&it), &hash_snapshot_value)
		ht.set(snap, f, v)
	}
	return snap, true
}
