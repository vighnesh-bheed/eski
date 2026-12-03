package main

import "core:slice"
import "core:sys/linux"
import lb "label"
import ow "owner"

Track_Flag :: enum u8 {
	On,
	Bcast,
	Optin,
	Optout,
	Caching,
	Noloop,
	Broken_Redir,
}

Track_Flags :: bit_set[Track_Flag;u8]

tracking_on: bool

Tracking_Eviction_Target :: struct {
    fd: linux.Fd,
    id: i64,
    priorcap: int,
}

tracking_eviction_targets: [dynamic]Tracking_Eviction_Target
tracking_eviction_epoch: u64
tracking_eviction_active: bool

tracking_eviction_begin :: proc() -> bool {
    if !tracking_on || tracking_eviction_active || lua_active != nil || tx_exec_conn != nil || aof.loading { return false }
    tracking_eviction_epoch += 1
    tracking_eviction_active = true
    return true
}

tracking_eviction_capture :: proc(t: ^Conn) {
    if !tracking_eviction_active || t == ps_exec || t.fd < 0 || t.eviction_delivery_epoch == tracking_eviction_epoch { return }
    t.eviction_delivery_epoch = tracking_eviction_epoch
    append(&tracking_eviction_targets, Tracking_Eviction_Target{t.fd, t.id, max(1024, t.wcap)})
    mem_registry_changed()
}

tracking_eviction_end :: proc() {
    tracking_eviction_active = false
    for target in tracking_eviction_targets {
        if int(target.fd) >= len(srv.conns) { continue }
        t := srv.conns[target.fd]
        if t == nil || t.id != target.id || t == ps_exec || t.lua_debug_detached || .Close_Asap in t.ps { continue }
        if !conn_flush(t) { continue }
        t = srv.conns[target.fd]
        if t == nil || t.id != target.id { continue }
        if reply_buffer_resizing && t.wlen == 0 { conn_write_resize(t, target.priorcap) }
    }
    delete(tracking_eviction_targets)
    tracking_eviction_targets = nil
    mem_registry_changed()
}


tracking_clients: int

trk_max_keys: i64 = 1000000

ERR_TRK_REDIRECT_TWICE :: "ERR A client can only redirect to a single other client"

ERR_TRK_REDIRECT_MISSING :: "ERR The client ID you want redirect to does not exist"

ERR_TRK_PREFIX_BCAST :: "ERR PREFIX option requires BCAST mode to be enabled"

ERR_TRK_SWITCH_BCAST :: "ERR You can't switch BCAST mode on/off before disabling tracking for this client, and then re-enabling it with a different mode."

ERR_TRK_OPT_BCAST :: "ERR OPTIN and OPTOUT are not compatible with BCAST"

ERR_TRK_OPT_BOTH :: "ERR You can't specify both OPTIN mode and OPTOUT mode"

ERR_TRK_SWITCH_OPT :: "ERR You can't switch OPTIN/OPTOUT mode before disabling tracking for this client, and then re-enabling it with a different mode."

ERR_TRK_CACHING_YES :: "ERR CLIENT CACHING YES is only valid when tracking is enabled in OPTIN mode."

ERR_TRK_CACHING_NO :: "ERR CLIENT CACHING NO is only valid when tracking is enabled in OPTOUT mode."

@(private = "file")
TRK_PUSH_HEAD :: ">2\r\n$10\r\ninvalidate\r\n"

@(private = "file")
TRK_MESSAGE_HEAD :: "*3\r\n$7\r\nmessage\r\n$20\r\n__redis__:invalidate\r\n"

@(private = "file")
TRK_BROKEN_HEAD :: ">2\r\n$21\r\ntracking-redir-broken\r\n:"

@(private = "file")
TRK_NULL_RESP3 :: "_\r\n"

@(private = "file")
TRK_NULL_RESP2 :: "$-1\r\n"

@(private = "file")
TRK_OPT_MODES :: Track_Flags{.Optin, .Optout}

@(private = "file")
TRK_OPTION_FLAGS :: Track_Flags{.Bcast, .Optin, .Optout, .Noloop}

@(private = "file")
TRK_LIMIT_BUDGET_NS :: 1_000_000

@(private = "file")
TRK_LIMIT_CHECK_EVERY :: 64

@(private = "file")
TRK_SCRATCH_KEEP :: 1 << 20

@(private = "file")
TRK_OVERLAP_HEAD :: "ERR Prefix '"

@(private = "file")
TRK_OVERLAP_EXISTING :: "' overlaps with an existing prefix '"

@(private = "file")
TRK_OVERLAP_PROVIDED :: "' overlaps with another provided prefix '"

@(private = "file")
TRK_OVERLAP_TAIL :: "'. Prefixes for a single client must not overlap."

@(private = "file")
Trk_Entry :: struct {
	key:  []u8,
	ids:  [dynamic]i64,
	slot: int,
}

@(private = "file")
Trk_Batch_Key :: struct {
	key:   string,
	by:    i64,
	label: lb.Id,
	owner: ow.Owner,
}

@(private = "file")
Trk_Prefix :: struct {
	labelled_seen: bool,
	batch_bytes: int,
	prefix:  []u8,
	clients: [dynamic]^Conn,
	seen:    map[string]int,
	batch:   [dynamic]Trk_Batch_Key,
}

@(private = "file")
Trk_Deferred :: struct {
	id:   i64,
	off:  int,
	len:  int,
	hold: bool,
}

@(private = "file")
trk_table: map[string]^Trk_Entry

@(private = "file")
trk_dense: [dynamic]^Trk_Entry

@(private = "file")
trk_items: int

@(private = "file")
trk_conns: map[i64]^Conn

@(private = "file")
trk_prefixes: [dynamic]^Trk_Prefix

@(private = "file")
trk_bcast_index: map[string]^Trk_Prefix

@(private = "file")
trk_bcast_lens: [dynamic]int

trk_bcast_lens_count: map[int]int
trk_entry_bytes: int

@(private = "file")
trk_bcast_dirty: bool

@(private = "file")
trk_deferred: [dynamic]Trk_Deferred

@(private = "file")
trk_deferred_bytes: [dynamic]u8

@(private = "file")
trk_keys: [dynamic]int

@(private = "file")
trk_payload: [dynamic]u8

@(private = "file")
trk_payload_own: [dynamic]u8

@(private = "file")
trk_frame: [dynamic]u8

@(private = "file")
trk_parsed: [dynamic][]u8

@(private = "file")
trk_targets: [dynamic]^Conn

@(private = "file")
trk_seen_key: [dynamic]u8

@(private = "file")
trk_redirects: map[i64]^Conn

@(private = "file")
trk_error: [dynamic]u8

@(private = "file")
trk_shrink :: proc(b: ^[dynamic]u8) {
	if cap(b) > TRK_SCRATCH_KEEP {
		delete(b^)
		b^ = nil
	} else {
		clear(b)
	}
}

@(private = "file")
trk_put_int :: proc(b: ^[dynamic]u8, v: i64) {
	digits: [24]u8
	n := format_i64(raw_data(digits[:]), v)
	append(b, ..digits[:n])
}

@(private = "file")
trk_put_bulk :: proc(b: ^[dynamic]u8, s: []u8) {
	append(b, '$')
	trk_put_int(b, i64(len(s)))
	append(b, "\r\n")
	append(b, ..s)
	append(b, "\r\n")
}

@(private = "file")
trk_clone :: proc(s: []u8) -> []u8 {
	out := make([]u8, len(s))
	copy(out, s)
	return out
}

@(private = "file")
trk_starts_with :: proc(s: []u8, p: []u8) -> bool {
	return len(s) >= len(p) && string(s[:len(p)]) == string(p)
}

@(private = "file")
trk_prefix_overlap :: proc(a: []u8, b: []u8) -> bool {
	if len(a) <= len(b) {
		return trk_starts_with(b, a)
	}
	return trk_starts_with(a, b)
}

@(private = "file")
trk_flags :: #force_inline proc(c: ^Conn) -> Track_Flags {
	if c.pubsub == nil {
		return {}
	}
	return c.pubsub.trk
}

@(private = "file")
trk_update :: proc() {
	tracking_on = tracking_clients > 0
	if !tracking_on {
		trk_table_reset()
		tracking_release_idle()
	}
	key_hooks_update()
	hooks_update()
}

@(private = "file")
trk_free_entry :: proc(e: ^Trk_Entry) {
	trk_entry_bytes -= size_of(Trk_Entry) + len(e.key) + cap(e.ids) * size_of(i64)
	delete(e.key)
	delete(e.ids)
	free(e)
}

@(private = "file")
trk_table_reset :: proc() {
	for e in trk_dense {
		trk_free_entry(e)
	}
	clear(&trk_dense)
	clear(&trk_table)
	trk_items = 0
}

@(private = "file")
trk_unlink :: proc(e: ^Trk_Entry) {
	delete_key(&trk_table, string(e.key))
	last := trk_dense[len(trk_dense) - 1]
	trk_dense[e.slot] = last
	last.slot = e.slot
	pop(&trk_dense)
	trk_items -= len(e.ids)
}

@(private = "file")
trk_remember :: proc(id: i64, key: []u8) {
	e, found := trk_table[string(key)]
	if !found {
		e = new(Trk_Entry)
		e.key = trk_clone(key)
		trk_entry_bytes += size_of(Trk_Entry) + len(e.key)
		e.slot = len(trk_dense)
		append(&trk_dense, e)
		trk_table[string(e.key)] = e
	}
	lo, hi := 0, len(e.ids)
	for lo < hi {
		mid := (lo + hi) / 2
		if e.ids[mid] < id {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(e.ids) && e.ids[lo] == id {
		return
	}
	old_capacity := cap(e.ids)
	inject_at(&e.ids, lo, id)
	trk_entry_bytes += (cap(e.ids) - old_capacity) * size_of(i64)
	trk_items += 1
}

@(private = "file")
trk_conn_lookup :: proc(id: i64) -> ^Conn {
	if t, ok := trk_redirects[id]; ok {
		return t
	}
	t := conn_by_id(id)
	if t == nil || t.kind != .Redis {
		return nil
	}
	ps_state(t)
	trk_redirects[id] = t
	return t
}

@(private = "file")
trk_drain_deferred :: proc(final: bool, keep: ^Conn = nil) {
	kept := 0
	used := 0
	for d in trk_deferred {
		t := trk_conn_lookup(d.id)
		if t == nil {
			continue
		}
		if t == keep || (d.hold && (!final || t.blocked == .Lazyfree)) {
			copy(trk_deferred_bytes[used:], trk_deferred_bytes[d.off:][:d.len])
			trk_deferred[kept] = Trk_Deferred{d.id, used, d.len, d.hold}
			kept += 1
			used += d.len
			continue
		}
		push_write(t, trk_deferred_bytes[d.off:][:d.len])
	}
	resize(&trk_deferred, kept)
	if kept == 0 {
		trk_shrink(&trk_deferred_bytes)
	} else {
		resize(&trk_deferred_bytes, used)
	}
}

@(private = "file")
trk_write :: proc(t: ^Conn, frame: []u8, hold := false) {
	tracking_eviction_capture(t)
	if t == ps_exec || (ps_exec == nil && t.ps & {.Subscribed, .Tracking} == {}) {
		off := len(trk_deferred_bytes)
		append(&trk_deferred_bytes, ..frame)
		append(&trk_deferred, Trk_Deferred{t.id, off, len(frame), hold})
		return
	}
	if ps_exec != nil && len(trk_deferred) > 0 {
		trk_drain_deferred(false, ps_exec)
	}
	push_write(t, frame)
}

@(private = "file")
trk_deliver :: proc(c: ^Conn, st: ^Ps_State, payload: []u8, null: bool) {
	t := c
	if st.trk_redirect != 0 {
		t = trk_conn_lookup(st.trk_redirect)
		if t == nil {
			st.trk += {.Broken_Redir}
			if c.resp >= RESP3 {
				b := &trk_frame
				clear(b)
				append(b, TRK_BROKEN_HEAD)
				trk_put_int(b, st.trk_redirect)
				append(b, "\r\n")
				trk_write(c, b[:])
			}
			return
		}
	}
	b := &trk_frame
	clear(b)
	if t.resp >= RESP3 {
		append(b, TRK_PUSH_HEAD)
	} else if .Subscribed in t.ps && st.trk_redirect != 0 {
		append(b, TRK_MESSAGE_HEAD)
	} else {
		return
	}
	if !null {
		append(b, ..payload)
	} else if c.resp >= RESP3 {
		append(b, TRK_NULL_RESP3)
	} else {
		append(b, TRK_NULL_RESP2)
	}
	trk_write(t, b[:], null)
}

@(private = "file")
trk_key_payload :: proc(b: ^[dynamic]u8, key: []u8) -> []u8 {
	clear(b)
	append(b, "*1\r\n")
	trk_put_bulk(b, key)
	return b[:]
}

@(private = "file")
trk_find_bcast :: proc(p: []u8) -> (idx: int, found: bool) {
	lo, hi := 0, len(trk_prefixes)
	for lo < hi {
		mid := (lo + hi) / 2
		if string(trk_prefixes[mid].prefix) < string(p) {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo, lo < len(trk_prefixes) && string(trk_prefixes[lo].prefix) == string(p)
}

@(private = "file")
trk_lens_change :: proc(n, change: int) {
	count := trk_bcast_lens_count[n] + change
	if count == 0 { delete_key(&trk_bcast_lens_count, n) } else { trk_bcast_lens_count[n] = count }
	at := 0
	for at < len(trk_bcast_lens) && trk_bcast_lens[at] < n { at += 1 }
	if count == 0 { ordered_remove(&trk_bcast_lens, at) } else if count == change { inject_at(&trk_bcast_lens, at, n) }
}

@(private = "file")
trk_batch_reset :: proc(bs: ^Trk_Prefix) {
	trk_metadata_adjust(bs, -1)
	for k in bs.batch {
		delete(k.key)
	}
	if bs.labelled_seen {
		for k in bs.seen {
			delete(k)
		}
		bs.labelled_seen = false
	}
	clear(&bs.batch)
	clear(&bs.seen)
	bs.batch_bytes = 0
	trk_metadata_adjust(bs, 1)
}

@(private = "file")
trk_free_bcast :: proc(idx: int) {
	bs := trk_prefixes[idx]
	ordered_remove(&trk_prefixes, idx)
	delete_key(&trk_bcast_index, string(bs.prefix))
	trk_batch_reset(bs)
	delete(bs.batch)
	delete(bs.seen)
	delete(bs.clients)
	trk_lens_change(len(bs.prefix), -1)
	delete(bs.prefix)
	free(bs)
}

@(private = "file")
trk_enable_prefix :: proc(c: ^Conn, st: ^Ps_State, p: []u8) {
	idx, found := trk_find_bcast(p)
	bs: ^Trk_Prefix
	if found {
		bs = trk_prefixes[idx]
	} else {
		bs = new(Trk_Prefix)
		bs.prefix = trk_clone(p)
		inject_at(&trk_prefixes, idx, bs)
		trk_bcast_index[string(bs.prefix)] = bs
		trk_lens_change(len(p), 1)
	}
	for x in bs.clients {
		if x == c {
			return
		}
	}
	trk_metadata_adjust(bs, -1)
	append(&bs.clients, c)
	at := trk_client_prefix_at(st, bs.prefix)
	inject_at(&st.trk_prefixes, at, bs.prefix)
	trk_metadata_adjust(bs, 1)
	trk_metadata_hold(st, bs, 1)
	client_metadata_sync(c)
}

@(private = "file")
trk_remember_broadcast :: proc(key: []u8, by: ^Conn, label: lb.Id, owner: ow.Owner) {
	by_id: i64 = 0
	if by != nil {
		by_id = by.id
	}
	for n in trk_bcast_lens {
		if n > len(key) {
			break
		}
		bs, ok := trk_bcast_index[string(key[:n])]
		if !ok {
			continue
		}
		if labels_on && label != lb.ID_NONE {
			trk_remember_labelled(bs, key, by_id, label, owner)
			continue
		}
		if at, seen := bs.seen[string(key)]; seen {
			bs.batch[at].by = by_id
			continue
		}
		trk_metadata_adjust(bs, -1)
		k := string(trk_clone(key))
		bs.seen[k] = len(bs.batch)
		append(&bs.batch, Trk_Batch_Key{k, by_id, lb.ID_NONE, ow.SHARED})
		bs.batch_bytes += len(k)
		trk_metadata_adjust(bs, 1)
		trk_bcast_dirty = true
	}
}

@(private = "file")
trk_batch_payload :: proc(b: ^[dynamic]u8, bs: ^Trk_Prefix, skip: i64) -> int {
	count := 0
	for k in bs.batch {
		if skip == 0 || k.by != skip {
			count += 1
		}
	}
	clear(b)
	append(b, '*')
	trk_put_int(b, i64(count))
	append(b, "\r\n")
	for k in bs.batch {
		if skip == 0 || k.by != skip {
			trk_put_bulk(b, transmute([]u8)k.key)
		}
	}
	return count
}

@(private = "file")
trk_flush_bcast :: proc() {
	trk_bcast_dirty = false
	for bs in trk_prefixes {
		if len(bs.batch) == 0 {
			continue
		}
		slice.sort_by(bs.batch[:], proc(x, y: Trk_Batch_Key) -> bool {
			return x.key < y.key
		})
		if labels_on {
			for c in bs.clients {
				if trk_batch_payload_labelled(&trk_payload_own, bs, c) > 0 {
					trk_deliver(c, c.pubsub, trk_payload_own[:], false)
				}
			}
			trk_batch_reset(bs)
			continue
		}
		all := trk_batch_payload(&trk_payload, bs, 0)
		for c in bs.clients {
			st := c.pubsub
			if .Noloop in st.trk {
				if trk_batch_payload(&trk_payload_own, bs, c.id) > 0 {
					trk_deliver(c, st, trk_payload_own[:], false)
				}
			} else if all > 0 {
				trk_deliver(c, st, trk_payload[:], false)
			}
		}
		trk_batch_reset(bs)
	}
	trk_shrink(&trk_payload)
	trk_shrink(&trk_payload_own)
	trk_shrink(&trk_frame)
}

@(private = "file")
trk_enable :: proc(c: ^Conn, redirect: i64, options: Track_Flags, prefixes: [][]u8) {
	st := ps_state(c)
	if .On not_in st.trk {
		tracking_clients += 1
		trk_conns[c.id] = c
		c.ps += {.Tracking}
	}
	st.trk = {.On} + (options & TRK_OPTION_FLAGS)
	st.trk_redirect = redirect
	if .Bcast in options {
		if len(prefixes) == 0 {
			trk_enable_prefix(c, st, nil)
		} else {
			for p in prefixes {
				trk_enable_prefix(c, st, p)
			}
		}
	}
	trk_update()
}

tracking_disable :: proc(c: ^Conn) {
	mem_registry_changed()
	delete_key(&trk_redirects, c.id)
	st := c.pubsub
	if st == nil {
		return
	}
	if .On not_in st.trk {
		st.trk = {}
		c.ps -= {.Tracking}
		return
	}
	for p in st.trk_prefixes {
		idx, found := trk_find_bcast(p)
		if !found {
			continue
		}
		bs := trk_prefixes[idx]
		trk_metadata_adjust(bs, -1)
		for x, i in bs.clients {
			if x == c {
				ordered_remove(&bs.clients, i)
				break
			}
		}
		trk_metadata_adjust(bs, 1)
		trk_metadata_hold(st, bs, -1)
		if len(bs.clients) == 0 {
			trk_free_bcast(idx)
		}
	}
	clear(&st.trk_prefixes)
	client_metadata_sync(c)
	st.trk = {}
	st.trk_redirect = 0
	c.ps -= {.Tracking}
	delete_key(&trk_conns, c.id)
	tracking_clients -= 1
	trk_update()
}

@(private = "file")
trk_put_clean :: proc(b: ^[dynamic]u8, s: []u8) {
	for ch in s {
		append(b, ' ' if ch == '\r' || ch == '\n' else ch)
	}
}

@(private = "file")
trk_reply_overlap :: proc(c: ^Conn, a: []u8, b: []u8, existing: bool) {
	msg := &trk_error
	clear(msg)
	append(msg, TRK_OVERLAP_HEAD)
	trk_put_clean(msg, a)
	append(msg, TRK_OVERLAP_EXISTING if existing else TRK_OVERLAP_PROVIDED)
	trk_put_clean(msg, b)
	append(msg, TRK_OVERLAP_TAIL)
	reply_error_bytes(c, msg[:])
	trk_shrink(msg)
}

@(private = "file")
trk_check_overlaps :: proc(c: ^Conn, prefixes: [][]u8) -> bool {
	st := c.pubsub
	for p, i in prefixes {
		if st != nil {
			if len(st.trk_prefixes) > 0 && len(st.trk_prefixes[0]) == 0 {
				trk_reply_overlap(c, p, st.trk_prefixes[0], true)
				return false
			}
			at := trk_client_prefix_at(st, p)
			for index in max(0, at - 1)..<min(len(st.trk_prefixes), at + 1) {
				q := st.trk_prefixes[index]
				if trk_prefix_overlap(p, q) { trk_reply_overlap(c, p, q, true); return false }
			}
		}
		for k in i + 1 ..< len(prefixes) {
			if trk_prefix_overlap(p, prefixes[k]) {
				trk_reply_overlap(c, p, prefixes[k], false)
				return false
			}
		}
	}
	return true
}

client_tracking :: proc(c: ^Conn, argv: [][]u8) {
	defer mem_registry_changed()
	options: Track_Flags
	redirect: i64
	has_redirect := false
	prefixes := &trk_parsed
	clear(prefixes)
	for j := 3; j < len(argv); j += 1 {
		a := argv[j]
		more := j + 1 < len(argv)
		if more && eq_nocase(a, "redirect") {
			j += 1
			if has_redirect {
				reply_error(c, ERR_TRK_REDIRECT_TWICE)
				return
			}
			v, ok := parse_i64(argv[j])
			if !ok {
				reply_error(c, ERR_NOT_INT)
				return
			}
			if trk_conn_lookup(v) == nil {
				reply_error(c, ERR_TRK_REDIRECT_MISSING)
				return
			}
			redirect = v
			has_redirect = true
		} else if eq_nocase(a, "bcast") {
			options += {.Bcast}
		} else if eq_nocase(a, "optin") {
			options += {.Optin}
		} else if eq_nocase(a, "optout") {
			options += {.Optout}
		} else if eq_nocase(a, "noloop") {
			options += {.Noloop}
		} else if more && eq_nocase(a, "prefix") {
			j += 1
			append(prefixes, argv[j])
		} else {
			reply_error(c, ERR_SYNTAX)
			return
		}
	}
	on := eq_nocase(argv[2], "on")
	if !on && !eq_nocase(argv[2], "off") {
		reply_error(c, ERR_SYNTAX)
		return
	}
	if !on {
		tracking_disable(c)
		reply_ok(c)
		return
	}
	cur := trk_flags(c)
	was_on := .On in cur
	if len(prefixes) > 0 && .Bcast not_in options {
		reply_error(c, ERR_TRK_PREFIX_BCAST)
		return
	}
	if was_on && (.Bcast in cur) != (.Bcast in options) {
		reply_error(c, ERR_TRK_SWITCH_BCAST)
		return
	}
	if .Bcast in options && options & TRK_OPT_MODES != {} {
		reply_error(c, ERR_TRK_OPT_BCAST)
		return
	}
	if options & TRK_OPT_MODES == TRK_OPT_MODES {
		reply_error(c, ERR_TRK_OPT_BOTH)
		return
	}
	if was_on && ((.Optin in options && .Optout in cur) || (.Optout in options && .Optin in cur)) {
		reply_error(c, ERR_TRK_SWITCH_OPT)
		return
	}
	if .Bcast in options && !trk_check_overlaps(c, prefixes[:]) {
		return
	}
	trk_enable(c, redirect, options, prefixes[:])
	clear(prefixes)
	reply_ok(c)
}

client_caching :: proc(c: ^Conn, argv: [][]u8) {
	flags := trk_flags(c)
	if .On not_in flags {
		reply_error(c, ERR_CACHING)
		return
	}
	a := argv[2]
	if eq_nocase(a, "yes") {
		if .Optin not_in flags {
			reply_error(c, ERR_TRK_CACHING_YES)
			return
		}
	} else if eq_nocase(a, "no") {
		if .Optout not_in flags {
			reply_error(c, ERR_TRK_CACHING_NO)
			return
		}
	} else {
		reply_error(c, ERR_SYNTAX)
		return
	}
	c.pubsub.trk += {.Caching}
	reply_ok(c)
}

tracking_redirect_of :: proc(c: ^Conn) -> i64 {
	st := c.pubsub
	if st == nil || .On not_in st.trk {
		return -1
	}
	return st.trk_redirect
}

client_getredir :: proc(c: ^Conn, argv: [][]u8) {
	reply_int(c, tracking_redirect_of(c))
}

tracking_client_flags :: proc(b: ^[dynamic]u8, c: ^Conn) {
	flags := trk_flags(c)
	if .On not_in flags {
		return
	}
	append(b, 't')
	if .Broken_Redir in flags {
		append(b, 'R')
	}
	if .Bcast in flags {
		append(b, 'B')
	}
}

client_trackinginfo :: proc(c: ^Conn, argv: [][]u8) {
	flags := trk_flags(c)
	reply_map(c, 3)
	reply_bulk_str(c, "flags")
	if .On not_in flags {
		reply_set(c, 1)
		reply_bulk_str(c, "off")
	} else {
		n := 1
		names: [8]string
		names[0] = "on"
		if .Bcast in flags {
			names[n] = "bcast"
			n += 1
		}
		if .Optin in flags {
			names[n] = "optin"
			n += 1
			if .Caching in flags {
				names[n] = "caching-yes"
				n += 1
			}
		}
		if .Optout in flags {
			names[n] = "optout"
			n += 1
			if .Caching in flags {
				names[n] = "caching-no"
				n += 1
			}
		}
		if .Noloop in flags {
			names[n] = "noloop"
			n += 1
		}
		if .Broken_Redir in flags {
			names[n] = "broken_redirect"
			n += 1
		}
		reply_set(c, n)
		for name in names[:n] {
			reply_bulk_str(c, name)
		}
	}
	reply_bulk_str(c, "redirect")
	reply_int(c, tracking_redirect_of(c))
	reply_bulk_str(c, "prefixes")
	if .On not_in flags {
		reply_array(c, 0)
		return
	}
	st := c.pubsub
	reply_array(c, len(st.trk_prefixes))
	for p in st.trk_prefixes {
		reply_bulk(c, p)
	}
}

tracking_invalidate_key :: proc(key: []u8, attributed: bool, bcast := true, label := lb.ID_NONE, owner := ow.SHARED) {
	mem_registry_changed()
	by: ^Conn = nil
	if attributed {
		by = ps_exec
	}
	if bcast && len(trk_prefixes) > 0 {
		trk_remember_broadcast(key, by, label, owner)
	}
	if len(trk_table) == 0 {
		return
	}
	e, found := trk_table[string(key)]
	if !found {
		return
	}
	if labels_on && label != lb.ID_NONE {
		trk_invalidate_labelled(e, by, label, owner)
		return
	}
	trk_unlink(e)
	payload := trk_key_payload(&trk_payload, e.key)
	for id in e.ids {
		c, ok := trk_conns[id]
		if !ok {
			continue
		}
		st := c.pubsub
		if .Bcast in st.trk {
			continue
		}
		if c == by && .Noloop in st.trk {
			continue
		}
		trk_deliver(c, st, payload, false)
	}
	trk_free_entry(e)
	if cap(trk_payload) > TRK_SCRATCH_KEEP || cap(trk_frame) > TRK_SCRATCH_KEEP {
		trk_shrink(&trk_payload)
		trk_shrink(&trk_frame)
	}
}

tracking_flush :: proc() {
	if tracking_clients > 0 {
		targets := &trk_targets
		clear(targets)
		for _, c in trk_conns {
			append(targets, c)
		}
		slice.sort_by(targets[:], proc(a, b: ^Conn) -> bool {
			return a.id < b.id
		})
		for c in targets {
			trk_deliver(c, c.pubsub, nil, true)
		}
		clear(targets)
	}
	trk_table_reset()
	mem_registry_changed()
}

tracking_pending :: #force_inline proc() -> bool {
	return len(trk_deferred) > 0
}

tracking_flush_pending :: proc(c: ^Conn) {
	if len(trk_deferred) > 0 {
		trk_drain_deferred(false)
		mem_registry_changed()
	}
}

tracking_after_command :: proc(c: ^Conn, cmd: ^Command, argv: [][]u8) {
	st := c.pubsub
	if st == nil || .On not_in st.trk {
		return
	}
	if .Multi in c.txf || cmd.handler == cmd_client || cmd.handler == cmd_multi {
		return
	}
	tracking_remember_keys(c, cmd, argv)
	st.trk -= {.Caching}
}

tracking_remember_keys :: proc(c: ^Conn, cmd: ^Command, argv: [][]u8) {
	st := c.pubsub
	if st == nil || cmd == nil || lua_is_eval(cmd) {
		return
	}
	flags := st.trk
	if .On not_in flags || .Bcast in flags {
		return
	}
	if .Optin in flags && .Caching not_in flags {
		return
	}
	if .Optout in flags && .Caching in flags {
		return
	}
	spec := cmd_spec_lookup(cmd, argv)
	if spec == nil || .Readonly not_in spec.flags {
		return
	}
	clear(&trk_keys)
	command_keys(spec, argv, &trk_keys)
	for i in trk_keys {
		if i >= 0 && i < len(argv) {
			trk_remember(c.id, argv[i])
		}
	}
	mem_registry_changed()
}

tracking_limit :: proc() {
	if trk_max_keys <= 0 || i64(len(trk_dense)) <= trk_max_keys {
		return
	}
	deadline := now_ns() + TRK_LIMIT_BUDGET_NS
	evicted := 0
	for i64(len(trk_dense)) > trk_max_keys {
		e := trk_dense[int(rng_next() % u64(len(trk_dense)))]
		tracking_invalidate_key(e.key, false, false)
		evicted += 1
		if evicted % TRK_LIMIT_CHECK_EVERY == 0 && now_ns() > deadline {
			break
		}
	}
}

tracking_before_sleep :: proc() {
	mem_registry_changed()
	if trk_bcast_dirty {
		trk_flush_bcast()
	}
	tracking_limit()
	if len(trk_deferred) > 0 {
		trk_drain_deferred(true)
	}
}

tracking_info_stats :: proc(b: ^[dynamic]u8) {
	info_line_int(b, "tracking_total_keys", i64(len(trk_table)))
	info_line_int(b, "tracking_total_items", i64(trk_items))
	info_line_int(b, "tracking_total_prefixes", i64(len(trk_prefixes)))
}

tracking_registry_memory :: proc "contextless" () -> int {
	return cap(tracking_eviction_targets) * size_of(Tracking_Eviction_Target) + trk_entry_bytes + client_map_memory(trk_table) + client_map_memory(trk_conns) + client_map_memory(trk_bcast_index) + client_map_memory(trk_bcast_lens_count) + client_map_memory(trk_redirects) + cap(trk_dense) * size_of(^Trk_Entry) + cap(trk_prefixes) * size_of(^Trk_Prefix) + cap(trk_bcast_lens) * size_of(int) + cap(trk_deferred) * size_of(Trk_Deferred) + cap(trk_deferred_bytes) + cap(trk_keys) * size_of(int) + cap(trk_payload) + cap(trk_payload_own) + cap(trk_frame) + cap(trk_parsed) * size_of([]u8) + cap(trk_targets) * size_of(^Conn) + cap(trk_error)
}

trk_client_prefix_at :: proc(st: ^Ps_State, p: []u8) -> int {
	lo, hi := 0, len(st.trk_prefixes)
	for lo < hi { mid := (lo + hi) / 2; if string(st.trk_prefixes[mid]) < string(p) { lo = mid + 1 } else { hi = mid } }
	return lo
}

trk_metadata_adjust :: proc(bs: ^Trk_Prefix, sign: int) {
	if len(bs.clients) == 0 { return }
	client_shared_entries += sign * (size_of(Trk_Prefix) + (cap(bs.clients) - len(bs.clients)) * size_of(^Conn) + cap(bs.batch) * size_of(Trk_Batch_Key) + bs.batch_bytes + client_map_memory(bs.seen))
}

trk_metadata_hold :: proc "contextless" (st: ^Ps_State, bs: ^Trk_Prefix, sign: int) {
	st.metadata_held += sign * (size_of(^Conn) + len(bs.prefix))
}

tracking_release_idle :: proc() {
	if tracking_clients != 0 || len(trk_prefixes) != 0 { return }
	mem_registry_changed()
	delete(trk_table); trk_table = nil
	delete(trk_dense); trk_dense = nil
	delete(trk_conns); trk_conns = nil
	delete(trk_prefixes); trk_prefixes = nil
	delete(trk_bcast_index); trk_bcast_index = nil
	delete(trk_bcast_lens); trk_bcast_lens = nil
	delete(trk_bcast_lens_count); trk_bcast_lens_count = nil
	delete(trk_parsed); trk_parsed = nil
}

@(private = "file")
trk_remember_labelled :: proc(bs: ^Trk_Prefix, key: []u8, by_id: i64, label: lb.Id, owner: ow.Owner) {
	clear(&trk_seen_key)
	append(&trk_seen_key, ..key)
	append(&trk_seen_key, u8(u16(label) >> 8), u8(u16(label) & 0xFF))
	if owners_on {
		o := u32(owner)
		append(&trk_seen_key, u8(o >> 24), u8(o >> 16), u8(o >> 8), u8(o))
	}
	if at, seen := bs.seen[string(trk_seen_key[:])]; seen {
		bs.batch[at].by = by_id
		return
	}
	trk_metadata_adjust(bs, -1)
	composite := string(trk_clone(trk_seen_key[:]))
	k := string(trk_clone(key))
	bs.seen[composite] = len(bs.batch)
	bs.labelled_seen = true
	append(&bs.batch, Trk_Batch_Key{k, by_id, label, owner})
	bs.batch_bytes += len(k) + len(composite)
	trk_metadata_adjust(bs, 1)
	trk_bcast_dirty = true
}

@(private = "file")
trk_scope_sees :: proc(c: ^Conn, l: lb.Label, owner: ow.Owner) -> bool {
	if !lb.dominates(access_conn_session(c), l) {
		return false
	}
	if !owners_on {
		return true
	}
	if !ow.sees(access_conn_owner(c), owner) {
		return false
	}
	if c.pubsub != nil && c.pubsub.trk_redirect != 0 {
		if t := trk_conn_lookup(c.pubsub.trk_redirect); t != nil {
			return lb.dominates(access_conn_session(t), l) && ow.sees(access_conn_owner(t), owner)
		}
	}
	return true
}

@(private = "file")
trk_batch_payload_labelled :: proc(b: ^[dynamic]u8, bs: ^Trk_Prefix, c: ^Conn) -> int {
	skip: i64 = c.id if .Noloop in c.pubsub.trk else 0
	count := 0
	last := ""
	have_last := false
	for k in bs.batch {
		if skip != 0 && k.by == skip {
			continue
		}
		l, ok := access_label_of(k.label)
		if !ok || !trk_scope_sees(c, l, k.owner) {
			continue
		}
		if have_last && last == k.key {
			continue
		}
		last = k.key
		have_last = true
		count += 1
	}
	clear(b)
	append(b, '*')
	trk_put_int(b, i64(count))
	append(b, "\r\n")
	have_last = false
	for k in bs.batch {
		if skip != 0 && k.by == skip {
			continue
		}
		l, ok := access_label_of(k.label)
		if !ok || !trk_scope_sees(c, l, k.owner) {
			continue
		}
		if have_last && last == k.key {
			continue
		}
		last = k.key
		have_last = true
		trk_put_bulk(b, transmute([]u8)k.key)
	}
	return count
}

@(private = "file")
trk_invalidate_labelled :: proc(e: ^Trk_Entry, by: ^Conn, label: lb.Id, owner: ow.Owner) {
	l, _ := access_label_of(label)
	payload := trk_key_payload(&trk_payload, e.key)
	kept := 0
	for id in e.ids {
		c, ok := trk_conns[id]
		if !ok {
			continue
		}
		if !trk_scope_sees(c, l, owner) {
			e.ids[kept] = id
			kept += 1
			continue
		}
		st := c.pubsub
		if .Bcast in st.trk {
			continue
		}
		if c == by && .Noloop in st.trk {
			continue
		}
		trk_deliver(c, st, payload, false)
	}
	if kept == 0 {
		trk_unlink(e)
		trk_free_entry(e)
		return
	}
	trk_items -= len(e.ids) - kept
	resize(&e.ids, kept)
}

label_tracking_flush :: proc(label: lb.Id, owner := ow.SHARED) {
	if tracking_clients == 0 {
		return
	}
	l, _ := access_label_of(label)
	targets := &trk_targets
	clear(targets)
	for _, c in trk_conns {
		if trk_scope_sees(c, l, owner) {
			append(targets, c)
		}
	}
	slice.sort_by(targets[:], proc(a, b: ^Conn) -> bool {
		return a.id < b.id
	})
	for c in targets {
		trk_deliver(c, c.pubsub, nil, true)
	}
	if len(targets) > 0 {
		i := 0
		for i < len(trk_dense) {
			e := trk_dense[i]
			kept := 0
			for id in e.ids {
				drop := false
				for c in targets {
					if c.id == id {
						drop = true
						break
					}
				}
				if !drop {
					e.ids[kept] = id
					kept += 1
				}
			}
			if kept == 0 {
				trk_unlink(e)
				trk_free_entry(e)
				continue
			}
			trk_items -= len(e.ids) - kept
			resize(&e.ids, kept)
			i += 1
		}
	}
	clear(targets)
	mem_registry_changed()
}

tracking_bcast_settle :: proc() {
	if trk_bcast_dirty {
		trk_flush_bcast()
	}
}
