package main

import "core:sys/linux"
import ht "hashtype"
import lb "label"
import lp "listpack"
import ow "owner"
import st "settype"
import vt "vsettype"
import zt "zsettype"

ERR_LABEL_NAME_IN_USE :: "INUSE name in use at "
ERR_LABEL_ELEMENT_IN_USE :: "INUSE element in use at "
ERR_LABEL_PARTITIONS :: "ERR label partition limit reached"
LABEL_ROLE_SENTINEL :: u8(1)
LABEL_ROLE_ORDERED :: u8(2)
LABEL_PARTITIONS_DEFAULT :: 1024
LABEL_WRITE_FLAGS :: Key_Flags{.Rw, .Ow, .Rm, .Insert, .Delete, .Update}

Label_Copy :: struct {
	label: lb.Id,
	seq:   u64,
}

Label_Copies :: struct {
	name:   []u8,
	copies: [dynamic]Label_Copy,
}

Label_Db :: struct {
	by_id:    [dynamic]^Db,
	order:    [dynamic]^Db,
	copies:   map[string]^Label_Copies,
	sentinel: ^Db,
}

Label_Stream :: struct {
	main:  u64,
	hash:  u64,
	list:  u64,
	set:   u64,
	zset:  u64,
	vset:  u64,
	ready: bool,
}

Vset_Charge :: struct {
	label: lb.Id,
	owner: ow.Owner,
	bytes: int,
}

Vset_Snap :: struct {
	charges: []Vset_Charge,
	mem:     int,
	owner:   ow.Owner,
	shared:  bool,
}

label_dbs: []Label_Db
label_partitions: int
label_partitions_max: i64 = LABEL_PARTITIONS_DEFAULT
label_stream_seed: i64
label_active: bool
label_copy_seq: u64
label_streams: [dynamic]Label_Stream
label_stream_owner := -1
label_server_stream: Label_Stream
label_stream_secret: u64
label_refs: [dynamic]Key_Ref
label_text: [dynamic]u8
label_charges_before: [dynamic]Vset_Charge
label_charges_after: [dynamic]Vset_Charge
label_ids: [dynamic]lb.Id
label_cmd_writes: bool
label_own_names: [dynamic][]u8

keyspace_labels_enable :: proc() {
	if label_dbs != nil || len(dbs) == 0 {
		return
	}
	keyspace_fence()
	label_spec_init()
	label_dbs = make([]Label_Db, len(dbs))
	for &ld, i in label_dbs {
		append(&ld.by_id, &dbs[i])
		dbs[i].label = lb.BOTTOM_ID
		ld.sentinel = label_db_new(i, lb.BOTTOM_ID)
		ld.sentinel.role = LABEL_ROLE_SENTINEL
		if db_size_of(&dbs[i]) > 0 {
			label_order_insert(&ld, &dbs[i])
		}
	}
	secret: [8]u8
	linux.getrandom(secret[:], {})
	label_stream_secret = (^u64)(&secret[0])^ ~ u64(srv.now_ms) * 0x9E37_79B9_7F4A_7C15
	if label_stream_seed != 0 {
		label_stream_secret = label_mix(u64(label_stream_seed))
	}
	label_stream_owner = -1
	tracking_bcast_settle()
	hooks_update()
}

label_db_new :: proc(id: int, label: lb.Id) -> ^Db {
	d := new(Db)
	d.hreg = new(ht.Registry)
	d.hreg.owner = d
	d.sctx = new(st.Context)
	d.sctx.owner = d
	d.zctx = new(zt.Context)
	d.zctx.owner = d
	db_part_init(d, id)
	d.label = label
	return d
}

label_part :: #force_inline proc "contextless" (dbi: int, id: lb.Id) -> ^Db {
	ld := &label_dbs[dbi]
	if int(id) < len(ld.by_id) {
		return ld.by_id[id]
	}
	return nil
}

label_part_make :: proc(dbi: int, id: lb.Id) -> (^Db, bool) {
	if p := label_part(dbi, id); p != nil {
		return p, true
	}
	if i64(label_partitions) >= label_partitions_max {
		return nil, false
	}
	ld := &label_dbs[dbi]
	if int(id) >= len(ld.by_id) {
		resize(&ld.by_id, int(id) + 1)
	}
	p := label_db_new(dbi, id)
	ld.by_id[id] = p
	append(&db_parts, p)
	label_partitions += 1
	return p, true
}

label_vt_order :: #force_inline proc "contextless" () -> vt.Access {
	return vt.Access{table = &label_table}
}

label_less :: proc "contextless" (x, y: lb.Id) -> bool {
	a := label_vt_order()
	return vt.label_order_less(&a, x, y)
}

label_order_insert :: proc(ld: ^Label_Db, p: ^Db) {
	p.role |= LABEL_ROLE_ORDERED
	at := len(ld.order)
	for q, i in ld.order {
		if label_less(p.label, q.label) {
			at = i
			break
		}
	}
	inject_at(&ld.order, at, p)
}

label_stream_of :: proc(id: lb.Id) -> ^Label_Stream {
	if int(id) >= len(label_streams) {
		resize(&label_streams, int(id) + 1)
	}
	s := &label_streams[id]
	if !s.ready {
		l, _ := access_label_of(id)
		base := lb.label_hash(l) ~ label_stream_secret
		s.main = label_mix(base + 1) | 1
		s.hash = label_mix(base + 2)
		s.list = label_mix(base + 3) | 1
		s.set = label_mix(base + 4)
		s.zset = label_mix(base + 5) | 1
		s.vset = label_mix(base + 6)
		s.ready = true
	}
	return s
}

label_mix :: proc "contextless" (x: u64) -> u64 {
	z := x * 0x9E37_79B9_7F4A_7C15
	z = (z ~ (z >> 30)) * 0xBF58_476D_1CE4_E5B9
	z = (z ~ (z >> 27)) * 0x94D0_49BB_1331_11EB
	return z ~ (z >> 31)
}

label_stream_save :: proc() {
	dst := &label_server_stream
	if owner_stream_cur != nil {
		dst = owner_stream_cur
	} else if label_stream_owner >= 0 {
		dst = &label_streams[label_stream_owner]
	}
	dst.main = rng_state
	dst.hash = ht.random_state
	dst.list = lp.random_state
	dst.set = st.set_random_state
	dst.zset = zt.sl_rng
	dst.ready = true
}

label_stream_put :: proc(s: ^Label_Stream) {
	rng_state = s.main
	ht.random_state = s.hash
	lp.random_state = s.list
	st.set_random_state = s.set
	zt.sl_rng = s.zset
}

label_stream_leave_cur :: proc() {
	label_stream_save()
	if owner_stream_cur == &owner_stream_pending {
		owner_stream_commit()
	}
}

label_stream_load :: proc(id: lb.Id) {
	if owner_stream_cur == nil && label_stream_owner == int(id) {
		return
	}
	label_stream_leave_cur()
	s := label_stream_of(id)
	label_stream_put(s)
	label_stream_owner = int(id)
	owner_stream_cur = nil
	owner_stream_cur_entry = nil
}

owner_stream_load :: proc(e: ^Owner_Entry, id: lb.Id, memo: ^Owner_Stream_Memo = nil) {
	if owner_stream_cur != nil && owner_stream_cur_entry == e && owner_stream_cur_label == id {
		return
	}
	label_stream_leave_cur()
	s := owner_stream_lazy(e, id, memo)
	label_stream_put(s)
	label_stream_owner = -2
	owner_stream_cur = s
	owner_stream_cur_entry = e
	owner_stream_cur_label = id
}

label_stream_server :: proc() {
	if label_stream_owner == -1 && owner_stream_cur == nil {
		return
	}
	label_stream_leave_cur()
	label_stream_put(&label_server_stream)
	label_stream_owner = -1
	owner_stream_cur = nil
	owner_stream_cur_entry = nil
}

keyspace_label_leave :: #force_inline proc() {
	label_active = false
	if owners_on && len(owner_touched) > 0 {
		owner_settle()
	}
	if label_stream_owner != -1 || owner_stream_cur != nil {
		label_stream_server()
	}
}

label_command_writes :: #force_inline proc(cmd: ^Command, spec: ^Cmd_Spec) -> bool {
	return (spec != nil && .Write in spec.flags) || cmd.handler == cmd_debug
}

LABEL_SPEC_SLOTS :: 1024

Label_Spec_Memo :: struct {
	cmd:       ^Command,
	spec:      ^Cmd_Spec,
	container: bool,
}

label_spec_memo: [LABEL_SPEC_SLOTS]Label_Spec_Memo

label_spec_slot :: #force_inline proc "contextless" (cmd: ^Command) -> ^Label_Spec_Memo #no_bounds_check {
	h := int((u64(uintptr(cmd)) >> 3) * 0x9E37_79B9_7F4A_7C15 >> 54)
	for label_spec_memo[h].cmd != nil && label_spec_memo[h].cmd != cmd {
		h = (h + 1) & (LABEL_SPEC_SLOTS - 1)
	}
	return &label_spec_memo[h]
}

label_spec_init :: proc() {
	label_spec_memo = {}
	for &slot in cmd_table {
		if slot.cmd != nil {
			spec, container := cmd_spec_plain(slot.cmd)
			label_spec_slot(slot.cmd)^ = Label_Spec_Memo{slot.cmd, spec, container}
		}
	}
}

label_spec :: proc(cmd: ^Command, argv: [][]u8) -> ^Cmd_Spec {
	memo := label_spec_slot(cmd)
	if memo.cmd != cmd || (memo.container && len(argv) >= 2) {
		return cmd_spec_lookup(cmd, argv)
	}
	return memo.spec
}

label_own_named :: proc(key: []u8) -> bool {
	for name in label_own_names {
		if bytes_eq(name, key) {
			return true
		}
	}
	return false
}

label_slot_live :: #force_inline proc "contextless" (p: ^Db, t: ^Table, i: int) -> bool {
	if p.expires > 0 {
		exp := slot_deadline(p, t, i)
		return exp == 0 || exp > expire_now()
	}
	return true
}

label_copy_better :: proc "contextless" (a, b: Label_Copy) -> bool {
	r := access_compare(a.label, b.label)
	if r != 0 {
		return r > 0
	}
	return a.seq < b.seq
}

label_entry_foreign :: #force_inline proc "contextless" (e: ^Entry) -> bool {
	return labels_on && e.db != db_cur
}

label_next_seq :: #force_inline proc "contextless" () -> u64 {
	label_copy_seq += 1
	return label_copy_seq
}

label_copies_free :: proc(cp: ^Label_Copies) {
	delete(cp.copies)
	delete(cp.name)
	free(cp)
}

label_vset_charges :: proc(s: vt.Vset, out: ^[dynamic]Vset_Charge, o: ow.Owner, shared: bool) {
	clear(out)
	if s == nil {
		return
	}
	if shared {
		clear(&label_ids)
		vt.labels_present(s, &label_ids)
		for id in label_ids {
			append(out, Vset_Charge{id, ow.SHARED, vt.label_charge(s, id)})
		}
	}
	if ow.is_user(o) {
		clear(&label_ids)
		vt.owner_labels(s, vt.Owner(o), &label_ids)
		for id in label_ids {
			append(out, Vset_Charge{id, o, vt.scope_charge(s, id, vt.Owner(o))})
		}
	}
}

label_vset_snapshot :: proc(s: vt.Vset, o: ow.Owner) -> Vset_Snap {
	shared := !ow.is_user(o) || !vt.labelled(s)
	label_vset_charges(s, &label_charges_before, o, shared)
	out := make([]Vset_Charge, len(label_charges_before), context.temp_allocator)
	copy(out, label_charges_before[:])
	return Vset_Snap{charges = out, mem = vt.memory_usage(s), owner = o, shared = shared}
}

label_vset_alone :: proc(db: ^Db, s: vt.Vset) -> bool {
	o := db.owner if db.role & DB_ROLE_OWNER != 0 else ow.SHARED
	if ow.is_user(o) {
		return vt.card(s) == vt.scope_card(s, db.label, vt.Owner(o))
	}
	clear(&label_ids)
	vt.labels_present(s, &label_ids)
	for id in label_ids {
		if id != db.label {
			return false
		}
	}
	return !owners_on || vt.owner_count(s) == 0
}

label_block_scan_db :: proc(dbi: int) {
	for p in label_dbs[dbi].by_id {
		if p != nil {
			block_scan_ready(p)
		}
	}
}
