package main

import lb "label"
import ow "owner"
import vt "vsettype"

ERR_LABEL_NO_KEY :: "ERR no such key"
ERR_LABEL_DECLASSIFY_DIRECTION :: "ERR the target label must be below the copy's label"
ERR_LABEL_VSET_ELEMENT :: "ERR name an element to relabel a vector set"
ERR_LABEL_NOT_VSET :: "ERR an element can only be named for a vector set"

label_key_subcommand :: proc(sub: []u8) -> string {
	switch {
	case eq_nocase(sub, "of"):
		return "label|of"
	case eq_nocase(sub, "declassify"):
		return "label|declassify"
	case eq_nocase(sub, "copies"):
		return "label|copies"
	case eq_nocase(sub, "quota"):
		return "label|quota"
	}
	return ""
}

label_reply_id :: proc(c: ^Conn, id: lb.Id, o := ow.SHARED) {
	clear(&label_text)
	access_format(&label_text, id)
	scope_format(&label_text, ow.Scope{id, o})
	reply_bulk(c, label_text[:])
}

label_cmd_of :: proc(c: ^Conn, argv: [][]u8) {
	if len(argv) != 3 && len(argv) != 4 {
		reply_wrong_args(c, "label|of")
		return
	}
	e := db_find_read_notouch(argv[2])
	if e == nil {
		reply_null(c)
		return
	}
	if len(argv) == 3 {
		label_reply_id(c, e.db.label, e.db.owner)
		return
	}
	obj := entry_object(e, .Vectorset)
	if obj == nil {
		reply_wrongtype(c)
		return
	}
	s := cast(vt.Vset)obj
	a := label_vt_access()
	v, err := vt.view_open(s, &a, vset_scratch_get())
	if err != .None {
		reply_null(c)
		return
	}
	r, found := vt.view_find(&v, argv[3])
	if !found {
		reply_null(c)
		return
	}
	label_reply_id(c, vt.ref_label(s, r), ow.Owner(vt.ref_owner(s, r)))
}

Label_Target :: struct {
	id:      lb.Id,
	element: []u8,
	has:     bool,
}

label_parse_target :: proc(c: ^Conn, argv: [][]u8, from: int) -> (t: Label_Target, ok: bool) {
	if from >= len(argv) {
		reply_error(c, ERR_SYNTAX)
		return
	}
	marking := argv[from]
	trust: []u8
	has_trust := false
	i := from + 1
	for i < len(argv) {
		switch {
		case eq_nocase(argv[i], "trust") && i + 1 < len(argv) && !has_trust:
			trust = argv[i + 1]
			has_trust = true
			i += 2
		case eq_nocase(argv[i], "element") && i + 1 < len(argv) && !t.has:
			t.element = argv[i + 1]
			t.has = true
			i += 2
		case:
			reply_error(c, ERR_SYNTAX)
			return
		}
	}
	l, parsed := label_key_parse_label(marking, trust, has_trust)
	if !parsed || !lb.ceiling_admits(access_ceiling(c.user), l) {
		reply_error(c, ERR_LABEL_INVALID)
		return
	}
	id, interned := access_intern(l)
	if !interned {
		reply_error(c, ERR_LABEL_INVALID)
		return
	}
	t.id = id
	return t, true
}

label_target_access :: proc(target: lb.Id, vis: ^lb.Visibility) -> vt.Access {
	if owner_user() && access.owner_entry != nil {
		return vt.Access{label = target, owner = vt.Owner(access.owner), visibility = vis, table = &label_table, stream = &owner_stream_peek(access.owner_entry, target).vset}
	}
	return vt.Access{label = target, visibility = vis, table = &label_table, stream = &label_stream_of(target).vset}
}

label_scope_room :: proc(dbi: int, id: lb.Id) -> string {
	if owner_user() {
		if access.owner_entry == nil {
			return ERR_OWNER_INVALID
		}
		if owner_space_part(owner_space_of(access.owner_entry, dbi), id) == nil && owner_partitions_max > 0 && i64(owner_parts_total) >= owner_partitions_max {
			return ERR_OWNER_PARTITIONS
		}
		return ""
	}
	if label_part(dbi, id) == nil && i64(label_partitions) >= label_partitions_max {
		return ERR_LABEL_PARTITIONS
	}
	return ""
}

label_target_vset_save :: proc(target: lb.Id, word: u64) {
	if owner_user() && access.owner_entry != nil {
		if word != owner_stream_peek(access.owner_entry, target).vset {
			owner_stream_of(access.owner_entry, target).vset = word
		}
		return
	}
	label_stream_of(target).vset = word
}

label_scope_make :: proc(dbi: int, id: lb.Id) -> (^Db, string) {
	if owner_user() {
		if access.owner_entry == nil {
			return nil, ERR_OWNER_INVALID
		}
		p, ok := owner_part_make(access.owner_entry, dbi, id)
		if !ok {
			return nil, ERR_OWNER_PARTITIONS
		}
		owner_touch(owner_db(p))
		return owner_db(p), ""
	}
	p, ok := label_part_make(dbi, id)
	if !ok {
		return nil, ERR_LABEL_PARTITIONS
	}
	return p, ""
}

label_cmd_copies :: proc(c: ^Conn, argv: [][]u8) {
	if !owners_on && len(argv) != 2 && len(argv) != 3 {
		reply_wrong_args(c, "label|copies")
		return
	}
	args := argv[2:]
	id: []u8
	scoped := false
	if owners_on && len(args) > 0 {
		switch {
		case eq_nocase(args[0], "shared"):
			args = args[1:]
		case eq_nocase(args[0], "owner") && len(args) >= 2:
			scoped = true
			id = args[1]
			args = args[2:]
		}
		if len(args) > 1 {
			reply_wrong_args(c, "label|copies")
			return
		}
	}
	if !access.top {
		reply_error(c, access_top_refusal())
		return
	}
	if scoped {
		if !ow.text_valid(id) {
			reply_error(c, ERR_OWNER_INVALID)
			return
		}
		label_copies_owner(c, owner_lookup(id), args)
		return
	}
	ld := &label_dbs[c.db.id]
	if len(args) == 0 {
		names := make([dynamic]string, context.temp_allocator)
		for name in ld.copies {
			append(&names, name)
		}
		label_reply_names(c, names[:])
		return
	}
	key := args[0]
	l := lookup_make(key)
	found := make([dynamic]^Db, context.temp_allocator)
	types := make([dynamic]Obj_Type, context.temp_allocator)
	for p in ld.order {
		if db_size_of(p) == 0 {
			continue
		}
		t, i := db_locate_slot(p, &l)
		if i < 0 || !label_slot_live(p, t, i) {
			continue
		}
		append(&found, p)
		append(&types, entry_type(db_view_slot(p, t, i)))
	}
	reply_array(c, len(found))
	for p, k in found {
		reply_array(c, 2)
		label_reply_id(c, p.label)
		reply_simple(c, type_name(types[k]))
	}
}

label_reply_names :: proc(c: ^Conn, names: []string) {
	for i in 1 ..< len(names) {
		x := names[i]
		j := i
		for j > 0 && x < names[j - 1] {
			names[j] = names[j - 1]
			j -= 1
		}
		names[j] = x
	}
	reply_array(c, len(names))
	for name in names {
		reply_bulk_str(c, name)
	}
}

label_copies_owner :: proc(c: ^Conn, e: ^Owner_Entry, args: [][]u8) {
	sp := owner_space_of(e, c.db.id)
	if len(args) == 0 {
		names := make([dynamic]string, context.temp_allocator)
		if sp != nil && sp.copies != nil {
			for name in sp.copies {
				append(&names, name)
			}
		}
		label_reply_names(c, names[:])
		return
	}
	l := lookup_make(args[0])
	found := make([dynamic]^Db, context.temp_allocator)
	types := make([dynamic]Obj_Type, context.temp_allocator)
	for i in 0 ..< owner_ever_len(sp) {
		q := owner_space_part(sp, owner_ever_at(sp, i))
		if q == nil || db_size_of(owner_db(q)) == 0 {
			continue
		}
		t, j := db_locate_slot(owner_db(q), &l)
		if j < 0 || !label_slot_live(owner_db(q), t, j) {
			continue
		}
		append(&found, owner_db(q))
		append(&types, entry_type(db_view_slot(owner_db(q), t, j)))
	}
	reply_array(c, len(found))
	for p, k in found {
		reply_array(c, 2)
		label_reply_id(c, p.label, p.owner)
		reply_simple(c, type_name(types[k]))
	}
}

label_cmd_quota :: proc(c: ^Conn, argv: [][]u8) {
	if len(argv) < 3 {
		reply_wrong_args(c, "label|quota")
		return
	}
	if !access.top {
		reply_error(c, access_top_refusal())
		return
	}
	marking := argv[2]
	trust: []u8
	has_trust := false
	limit: i64 = -1
	i := 3
	for i < len(argv) {
		switch {
		case eq_nocase(argv[i], "trust") && i + 1 < len(argv) && !has_trust:
			trust = argv[i + 1]
			has_trust = true
			i += 2
		case eq_nocase(argv[i], "limit") && i + 1 < len(argv) && limit < 0:
			n, parsed := parse_i64(argv[i + 1])
			if !parsed || n < 0 {
				reply_error(c, ERR_NOT_INT)
				return
			}
			limit = n
			i += 2
		case:
			reply_error(c, ERR_SYNTAX)
			return
		}
	}
	l, parsed := label_key_parse_label(marking, trust, has_trust)
	if !parsed {
		reply_error(c, ERR_LABEL_INVALID)
		return
	}
	id, interned := access_intern(l)
	if !interned {
		reply_error(c, ERR_LABEL_INVALID)
		return
	}
	if limit >= 0 {
		if limit == 0 {
			delete_key(&label_quotas, id)
		} else {
			label_quotas[id] = int(limit)
		}
		if !aof.loading {
			label_audit(c, "label-quota", "label", string(marking), "limit", string(argv[len(argv) - 1]))
		}
		digits: [24]u8
		n := format_i64(&digits[0], limit)
		record := [7][]u8{argv[0], argv[1], marking, aof_bytes("TRUST"), trust, aof_bytes("LIMIT"), digits[:n]}
		if has_trust {
			aof_emit_explicit(c, record[:], true)
		} else {
			record[3] = record[5]
			record[4] = record[6]
			aof_emit_explicit(c, record[:5], true)
		}
		reply_ok(c)
		return
	}
	reply_array(c, 2)
	reply_int(c, i64(label_quotas[id]) if id in label_quotas else 0)
	reply_int(c, i64(label_used(id)))
}

label_key_parse_label :: proc(marking: []u8, trust: []u8, has_trust: bool) -> (l: lb.Label, ok: bool) {
	parsed, f := lb.parse(&label_scheme, string(marking))
	if f.error != .None {
		return {}, false
	}
	if has_trust {
		for b in marking {
			if b == ';' {
				return {}, false
			}
		}
		t, found := lb.config_find_trust(&label_scheme, string(trust))
		if !found {
			return {}, false
		}
		parsed.trust = u8(t)
	}
	return parsed, true
}
