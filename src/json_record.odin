package main

import "base:intrinsics"
import "base:runtime"
import "jsondoc"

JSON_RECORD_NODES :: 32
JSON_RECORD_OBJECTS :: 8
JSON_RECORD_BYTES :: 2048
JSON_RECORD_CHARGE :: 8 * JSON_RECORD_BYTES + 24 * JSON_RECORD_NODES
JSON_PACK_STAMP :: 1 << 12 - 1
JSON_PACK_QUIET :: 4
JSON_PACK_DOCUMENTS :: 640
JSON_PACK_SLOTS :: 5120

Json_Pack :: struct {
	wanted, seen, clean: int,
	part, space, sub, table, slot: int,
	ctrl: rawptr,
	began: u32,
	open, owners, busy: bool,
}

json_pack: Json_Pack

Json_Record_View :: struct {
	values: [JSON_RECORD_NODES]jsondoc.Value,
	objects: [JSON_RECORD_OBJECTS]jsondoc.Object,
	members: [JSON_RECORD_NODES - 1]jsondoc.Member,
}

Json_Record_Writer :: struct {
	data: [JSON_RECORD_BYTES]u8,
	used, nodes, objects: int,
	edited: bool,
}

json_record_emit :: proc "contextless" (w: ^Json_Record_Writer, data: []u8) -> bool {
	if len(data) > len(w.data) - w.used {
		return false
	}
	copy(w.data[w.used:], data)
	w.used += len(data)
	return true
}

json_record_byte :: proc "contextless" (w: ^Json_Record_Writer, b: u8) -> bool {
	if w.used == len(w.data) {
		return false
	}
	w.data[w.used] = b
	w.used += 1
	return true
}

json_record_string :: proc "contextless" (w: ^Json_Record_Writer, s: string) -> bool {
	return len(s) <= int(max(u8)) && json_record_byte(w, u8(len(s))) && json_record_emit(w, transmute([]u8)s)
}

json_record_node :: proc "contextless" (w: ^Json_Record_Writer, v: ^jsondoc.Value) -> bool {
	kind := v.kind
	if kind == .Array && w.edited {
		kind = .Packed
	}
	w.nodes += 1
	if w.nodes > JSON_RECORD_NODES || !json_record_byte(w, u8(kind) | u8(v.narrow) << 4) {
		return false
	}
	switch v.kind {
	case .Nil:
		return false
	case .Array:
		items := (^jsondoc.Array)(uintptr(v.payload)).items
		if !w.edited || len(items) == 0 || len(items) > JSON_SMALL_BYTES {
			return false
		}
		width, tag, packs := jsondoc.packed_plan(items)
		size := jsondoc.packed_bytes(len(items), width)
		if !packs || size > JSON_SMALL_BYTES {
			return false
		}
		for w.used % align_of(jsondoc.Packed) != 0 {
			if !json_record_byte(w, 0) {
				return false
			}
		}
		if size > len(w.data) - w.used {
			return false
		}
		p := (^jsondoc.Packed)(&w.data[w.used])
		p^ = {count = u32(len(items)), width = u8(width), tag = tag}
		for item, i in items {
			jsondoc.packed_store(p, i, item)
		}
		w.used += size
		return true
	case .Null, .False, .True:
		return true
	case .Signed, .Unsigned, .Double:
		return json_record_emit(w, ([^]u8)(&v.payload)[:size_of(u64)])
	case .Text:
		s, _ := jsondoc.value_data(v).(string)
		return json_record_string(w, s)
	case .Packed:
		p := jsondoc.as_packed(v)
		size := jsondoc.packed_bytes(int(p.count), int(p.width))
		if size > JSON_SMALL_BYTES {
			return false
		}
		for w.used % align_of(jsondoc.Packed) != 0 {
			if !json_record_byte(w, 0) {
				return false
			}
		}
		return json_record_emit(w, ([^]u8)(p)[:size])
	case .Object:
		o := jsondoc.as_object(v)
		w.objects += 1
		if w.objects > JSON_RECORD_OBJECTS || len(o.members) > jsondoc.MAP_MEMBERS ||
		   (!w.edited && (o.by_name != nil || len(o.members) != o.room)) || !json_record_byte(w, u8(len(o.members))) {
			return false
		}
		for member in o.members {
			if !json_record_string(w, jsondoc.member_name(member)) || !json_record_node(w, member.value) {
				return false
			}
		}
		return true
	}
	return false
}

Json_Record_Reader :: struct {
	data: []u8,
	at, nodes, objects, members: int,
	view: ^Json_Record_View,
}

json_record_read_string :: #force_inline proc "contextless" (r: ^Json_Record_Reader) -> string {
	size := int(r.data[r.at])
	r.at += 1
	bytes := r.data[r.at:r.at + size]
	r.at += size
	return string(bytes)
}

json_record_read_node :: proc "contextless" (r: ^Json_Record_Reader, parent: ^jsondoc.Value) -> ^jsondoc.Value {
	v := &r.view.values[r.nodes]
	r.nodes += 1
	tag := r.data[r.at]
	r.at += 1
	v^ = {parent = parent}
	v.kind = jsondoc.Kind(tag & 15)
	v.narrow = jsondoc.Float_Format(tag >> 4)
	v.charge = 8
	switch v.kind {
	case .Nil, .Array:
		unreachable()
	case .Null, .False, .True:
	case .Signed, .Unsigned, .Double:
		intrinsics.mem_copy_non_overlapping(&v.payload, &r.data[r.at], size_of(u64))
		r.at += size_of(u64)
		if v.kind != .Signed {
			v.charge = 16
		}
	case .Text:
		s := json_record_read_string(r)
		v.payload = u64(uintptr(raw_data(s)))
		v.charge += len(s)
		v.borrowed_text = true
	case .Packed:
		r.at = (r.at + align_of(jsondoc.Packed) - 1) &~ (align_of(jsondoc.Packed) - 1)
		p := (^jsondoc.Packed)(&r.data[r.at])
		v.payload = u64(uintptr(p))
		r.at += jsondoc.packed_bytes(int(p.count), int(p.width))
		v.charge = jsondoc.packed_charge(v)
	case .Object:
		o := &r.view.objects[r.objects]
		r.objects += 1
		count := int(r.data[r.at])
		r.at += 1
		o^ = {members = r.view.members[r.members:r.members + count], room = count}
		r.members += count
		v.payload = u64(uintptr(o))
		for &member in o.members {
			name := json_record_read_string(r)
			child := json_record_read_node(r, v)
			member = {u64(uintptr(raw_data(name))) | u64(len(name)) << 48, child}
			v.charge += jsondoc.member_charge(name) + child.charge
		}
	}
	return v
}

json_read_root :: #force_inline proc "contextless" (object: ^Json_Object, view: ^Json_Record_View) -> ^jsondoc.Value {
	if object == nil {
		return nil
	}
	if !object.encoded {
		return object.doc.root
	}
	assert_contextless(view != nil)
	reader := Json_Record_Reader{data = object.doc.record[:object.bytes - size_of(Json_Object)], view = view}
	root := json_record_read_node(&reader, nil)
	assert_contextless(reader.at == len(reader.data))
	return root
}

json_record_span :: proc "contextless" (v: ^jsondoc.Value, tag: uintptr) -> int {
	#partial switch v.kind {
	case .Signed, .Unsigned, .Double:
		return 1 + size_of(u64)
	case .Text:
		return 2 + v.charge - 8
	case .Packed:
		p := jsondoc.as_packed(v)
		return int(uintptr(p) - tag) + jsondoc.packed_bytes(int(p.count), int(p.width))
	case .Object:
		size := 2
		for member in jsondoc.as_object(v).members {
			name := jsondoc.member_name(member)
			size += 1 + len(name) + json_record_span(member.value, uintptr(raw_data(name)) + uintptr(len(name)))
		}
		return size
	}
	return 1
}

json_record_held :: proc "contextless" (v: ^jsondoc.Value) -> int {
	if host := jsondoc.as_packed(v.parent); host != nil {
		return int(host.width)
	}
	tag: uintptr
	if holder := jsondoc.as_object(v.parent); holder != nil {
		for member in holder.members {
			if member.value == v {
				name := jsondoc.member_name(member)
				tag = uintptr(raw_data(name)) + uintptr(len(name))
				break
			}
		}
	}
	return json_record_span(v, tag)
}

json_record_pack :: proc(object: ^Json_Object, edited := false) -> bool {
	if object.encoded || object.doc.root == nil || object.doc.root.kind != .Object || object.chunk == nil ||
	   (!edited && (object.editing || object.spare != 0 || object.chunk.next != nil)) {
		return false
	}
	w: Json_Record_Writer = ---
	w.used, w.nodes, w.objects, w.edited = 0, 0, 0, edited
	if !json_record_node(&w, object.doc.root) || w.used >= object.bytes - size_of(Json_Object) || !json_heap_allowed() {
		return false
	}
	p := ([^]u8)(runtime.heap_alloc(w.used, false))
	if p == nil {
		return false
	}
	if (uintptr(p) + uintptr(w.used)) >> JSON_ADDRESS_BITS != 0 {
		runtime.heap_free(p)
		return false
	}
	copy(p[:w.used], w.data[:w.used])
	charge := object.doc.root.charge
	json_object_clear_tree(object)
	object.doc.record = p
	object.bytes += w.used
	object.live = charge
	object.encoded = true
	object.editing = false
	object.waiting = false
	heap_slack_add(p, w.used)
	json_count(heap_allocs = 1)
	return true
}

json_record_free :: proc "contextless" (data: [^]u8, size: int) {
	heap_slack_drop(data, size)
	runtime.heap_free(data)
	json_count(heap_frees = 1)
}

json_record_open :: proc(object: ^Json_Object) -> bool {
	if !object.encoded {
		return true
	}
	view: Json_Record_View = ---
	root := json_read_root(object, &view)
	old := object.doc.record
	held := object.bytes - size_of(Json_Object)
	charge := object.live
	object.encoded = false
	object.live = 0
	object.doc.root = nil
	allocator := json_object_allocator(object)
	json_reserve(allocator, root)
	object.doc.root = jsondoc.clone(root, allocator)
	if object.doc.root == nil {
		json_object_clear_tree(object)
		object.doc.record = old
		object.live = charge
		object.encoded = true
		return false
	}
	json_record_free(old, held)
	object.bytes -= held
	return true
}

json_pack_note :: #force_inline proc "contextless" (object: ^Json_Object) {
	if object.encoded || object.doc.root == nil || object.doc.root.kind != .Object || object.doc.root.charge > JSON_RECORD_CHARGE {
		return
	}
	object.stamp = u64(access_seconds_now) & JSON_PACK_STAMP
	object.waiting = true
	json_pack.wanted += 1
}

@(private = "file")
json_pack_partition :: proc "contextless" (state: ^Json_Pack) -> (db: ^Db, hop: bool) {
	if !state.owners {
		if state.part < len(db_parts) {
			return db_parts[state.part], false
		}
		state.owners = true
		state.part, state.space, state.sub = 0, 0, 0
	}
	if state.part >= len(owner_dbs) {
		return nil, false
	}
	spaces := owner_dbs[state.part].spaces
	if state.space >= len(spaces) {
		state.part += 1
		state.space, state.sub = 0, 0
		return nil, true
	}
	space := spaces[state.space]
	if state.sub >= int(space.nparts) {
		state.space += 1
		state.sub = 0
		return nil, true
	}
	return owner_db(owner_space_at(space, state.sub)), false
}

@(private = "file")
json_pack_next :: proc "contextless" (state: ^Json_Pack) {
	if state.owners {
		state.sub += 1
	} else {
		state.part += 1
	}
	state.table, state.slot = 0, 0
	state.ctrl = nil
}

json_pack_cron :: proc() {
	state := &json_pack
	if state.wanted == 0 || pst.child_pid > 0 {
		return
	}
	now := access_seconds_now
	if !state.open {
		if state.began == now {
			return
		}
		state.open, state.busy = true, false
		state.began = now
		state.seen = state.wanted
	}
	rate := max(int(config_hz_current), 1)
	slots := max(JSON_PACK_SLOTS / rate, GROUP_SLOTS)
	packs := max(JSON_PACK_DOCUMENTS / rate, 1)
	for slots > 0 && packs > 0 {
		db, hop := json_pack_partition(state)
		if db == nil {
			if hop {
				slots -= 1
				continue
			}
			state.open, state.owners = false, false
			state.part, state.space, state.sub = 0, 0, 0
			state.table, state.slot = 0, 0
			state.ctrl = nil
			if state.busy || state.wanted != state.seen {
				state.clean = 0
			} else if state.clean == 0 {
				state.clean = 1
			} else {
				state.wanted, state.clean = 0, 0
			}
			return
		}
		if state.table == 1 && db.rehash_idx < 0 {
			state.table = 0
		}
		t := &db.t[state.table]
		if state.ctrl != rawptr(t.ctrl) {
			state.ctrl = rawptr(t.ctrl)
			state.slot = 0
		}
		lanes := len(t.slots)
		for state.slot < lanes && slots > 0 && packs > 0 {
			i := state.slot
			state.slot += 1
			slots -= 1
			if t.ctrl[i] & 0x80 == 0 {
				continue
			}
			if t.slots[i].key.small.tag.val_form != FORM_OBJECT || t.slots[i].val.slab.info.type != .Json {
				continue
			}
			object := cast(^Json_Object)rawptr(t.slots[i].val.ref.addr)
			if !object.waiting {
				continue
			}
			state.busy = true
			if (u64(now) - object.stamp) & JSON_PACK_STAMP < JSON_PACK_QUIET {
				continue
			}
			packs -= 1
			object.waiting = false
			held := object.bytes
			if json_record_pack(object, true) {
				moved := object.bytes - held
				object_charged(db, moved, 0 if labels_on else moved)
			}
		}
		if state.slot >= lanes {
			if state.table == 0 && db.rehash_idx >= 0 {
				state.table, state.slot = 1, 0
				state.ctrl = nil
			} else {
				json_pack_next(state)
			}
			slots -= 1
		}
	}
}
