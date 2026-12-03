package main

import "base:runtime"
import lb "label"
import ow "owner"
import sm "streamtype"

ERR_LABEL_INVALID :: "ERR invalid label"
ERR_LABELS_OFF :: "ERR labels are not configured on this server"
ERR_LABEL_CONTEXT :: "ERR invalid context"
ERR_LABEL_TOKEN :: "ERR invalid label token"
ERR_LABEL_PER_COMMAND :: "ERR this login must send every command through LABEL AS"
ERR_LABEL_TOKEN_ONLY :: "ERR this login must send every command through LABEL AS TOKEN"
ERR_LABEL_SESSION_NEEDED :: "ERR this command needs a session label set with LABEL SESSION"
ERR_LABEL_SESSION_DENIED :: "ERR LABEL SESSION is not available to this login"
ERR_LABEL_TRANSACTION :: "ERR the command's label differs from the transaction's label"
ERR_LABEL_WATCH_EXEC :: "EXECABORT Transaction discarded because of: the command's label differs from the transaction's label"
ERR_LABEL_NESTED :: "ERR LABEL AS cannot wrap LABEL AS or LABEL SESSION"
ERR_LABEL_CONTEXT_MISMATCH :: "ERR the label differs from the context's label"
ERR_LABEL_TOP :: "ERR this command needs a label that dominates the whole label scheme"
ERR_LABEL_MIGRATE :: "ERR MIGRATE is off while a label scheme is configured; move keys with DUMP and RESTORE"
ERR_LABEL_SCRIPT :: "ERR this command needs a label that dominates the running script's label"
ERR_OWNER_INVALID :: "ERR invalid owner"
ERR_OWNERS_OFF :: "ERR owners are not enabled on this server"
ERR_OWNER_REQUIRED :: "ERR this login must name an owner with every command"
ERR_OWNER_CONTEXT :: "ERR the owner differs from the context's owner"
ERR_OWNER_BOUND :: "ERR this connection is bound to another owner"
ERR_OWNER_TRANSACTION :: "ERR the command's owner differs from the transaction's owner"
ERR_OWNER_WATCH_EXEC :: "EXECABORT Transaction discarded because of: the command's owner differs from the transaction's owner"
ERR_OWNER_OPERATOR :: "ERR this command needs a login with the owner-operator right"
ERR_OWNER_MIGRATE :: "ERR MIGRATE is off while owner mode is on; move keys with DUMP and RESTORE"

Access_Conn :: struct {
	session:        lb.Label,
	explicit:       bool,
	owner_pinned:   bool,
	pin_owner:      ow.Owner,
	bound:          lb.Label,
	bound_prefixed: bool,
	owner_named:    bool,
	owner:          ow.Owner,
	implicit:       lb.Label,
	monitor:        lb.Label,
	watched:        lb.Label,
	watching:       bool,
	watch_mixed:    bool,
	ran:            bool,
	watch_owner_mixed: bool,
	watched_owner:  ow.Owner,
	accounted:      int,
}

#assert(size_of(Access_Conn) == 232)

Access_Conn_State :: struct {
	using base: Access_Conn,
}

Owner_Kind :: enum u8 {
	None,
	Any,
	Fixed,
}

Acl_Label_Rules :: struct {
	clearance:      lb.Label,
	clearance_set:  bool,
	clearance_top:  bool,
	trust:          u8,
	trust_set:      bool,
	trust_top:      bool,
	per_command:    bool,
	require_token:  bool,
	keys:           [dynamic][32]u8,
	owners:         Owner_Kind,
	owner_shared:   bool,
	owner_operator: bool,
	owner_len:      u8,
	owner_id:       [ow.TEXT_MAX]u8,
}

Owner_Pick :: enum u8 {
	None,
	Text,
	Shared,
}

Access_Arrival_Head :: struct {
	pick:       Owner_Pick,
	text:       []u8,
	owner_only: bool,
	token:      bool,
	pin:        bool,
	owner_pin:  bool,
	token_pick: Owner_Pick,
	token_len:  u8,
}

Access_Arrival :: struct {
	using head: Access_Arrival_Head,
	token_buf:  [ow.TEXT_MAX]u8,
}

labels_on: bool
owners_on: bool
label_scheme: lb.Config
label_table: lb.Table
access_arrival: Access_Arrival

@(private = "file")
ACCESS_VIS_SLOTS :: 64

@(private = "file")
Access_Vis_Slot :: struct {
	vis:    lb.Visibility,
	reader: lb.Id,
	stamp:  u64,
	live:   bool,
}

@(private = "file")
access_vis_slots: [ACCESS_VIS_SLOTS]Access_Vis_Slot

@(private = "file")
access_vis_where: [dynamic]u8

@(private = "file")
access_vis_clock: u64

@(private = "file")
access_ready: bool

access_init :: proc() {
	if access_ready {
		return
	}
	access_ready = true
	lb.config_default(&label_scheme)
	lb.table_init(&label_table)
	access_scheme_changed()
}

access_on :: #force_inline proc "contextless" () -> bool {
	return labels_on
}

@(private = "file")
access_top_label: lb.Label

access_scheme_changed :: proc "contextless" () {
	access_top_label, _ = lb.config_top(&label_scheme)
	sm.set_charge_room(labels_on)
}

access_scheme_top :: #force_inline proc "contextless" () -> lb.Label {
	return access_top_label
}

access_label_of :: proc "contextless" (id: lb.Id) -> (lb.Label, bool) {
	return lb.table_label(&label_table, id)
}

access_dominates :: proc "contextless" (reader, data: lb.Id) -> bool {
	r, rok := lb.table_label(&label_table, reader)
	d, dok := lb.table_label(&label_table, data)
	return rok && dok && lb.dominates(r, d)
}

access_compare :: proc "contextless" (a, b: lb.Id) -> int {
	first, _ := lb.table_label(&label_table, a)
	second, _ := lb.table_label(&label_table, b)
	return lb.resolution_compare(first, second)
}

scope_sees :: proc "contextless" (reader, data: ow.Scope) -> bool {
	return access_dominates(reader.label, data.label) && ow.sees(reader.owner, data.owner)
}

scope_compare :: proc "contextless" (reader_owner: ow.Owner, a, b: ow.Scope) -> int {
	if r := access_compare(a.label, b.label); r != 0 {
		return r
	}
	return ow.rank(reader_owner, a.owner, b.owner)
}

access_format_label :: proc(b: ^[dynamic]u8, l: lb.Label) -> bool {
	text, ok := lb.format(&label_scheme, l, context.temp_allocator)
	if !ok {
		return false
	}
	sb_str(b, text)
	return true
}

access_format :: proc(b: ^[dynamic]u8, id: lb.Id) -> bool {
	l, ok := lb.table_label(&label_table, id)
	if !ok {
		return false
	}
	return access_format_label(b, l)
}

access_format_marking :: proc(b: ^[dynamic]u8, l: lb.Label) -> bool {
	secrecy := l
	secrecy.trust = 0
	return access_format_label(b, secrecy)
}

access_trust_name :: proc(l: lb.Label) -> string {
	return lb.config_trust_name(&label_scheme, int(l.trust))
}

access_conn_closed :: proc(c: ^Conn) {
	if c.label != nil {
		client_metadata_total -= c.label.accounted
		free(c.label)
		c.label = nil
	}
}

access_holds_push :: proc(c: ^Conn) -> bool {
	return .Tracking in c.ps || ps_total(c) + ps_count(c, .Shard) > 0
}

access_rules :: #force_inline proc(c: ^Conn) -> ^Acl_Label_Rules {
	return &c.user.labels if c.user != nil else nil
}

access_fixed_id :: #force_inline proc(r: ^Acl_Label_Rules) -> []u8 {
	return r.owner_id[:r.owner_len]
}

access_is_operator :: proc(r: ^Acl_Label_Rules) -> bool {
	return r == nil || r.owner_operator
}

access_may_act_text :: proc(r: ^Acl_Label_Rules, text: []u8) -> bool {
	if r == nil {
		return false
	}
	switch r.owners {
	case .Any:
		return true
	case .Fixed:
		return bytes_eq(access_fixed_id(r), text)
	case .None:
	}
	return false
}

access_watch_differs :: proc(c: ^Conn) -> bool {
	a := c.label
	return a != nil && a.watching && (a.watch_mixed || a.watch_owner_mixed || a.watched != a.bound || a.watched_owner != a.owner)
}

access_watch_refusal :: proc(c: ^Conn) -> string {
	a := c.label
	if a.watch_mixed || a.watched != a.bound {
		return ERR_LABEL_WATCH_EXEC
	}
	return ERR_OWNER_WATCH_EXEC
}

access_watch_clear :: proc(c: ^Conn) {
	if a := c.label; a != nil {
		a.watching = false
		a.watch_mixed = false
		a.watch_owner_mixed = false
	}
}

access_ceiling :: proc(u: ^Acl_User) -> lb.Label {
	if u == nil {
		top := access_scheme_top()
		top.trust = u8(lb.config_trust_count(&label_scheme) - 1)
		return top
	}
	r := &u.labels
	l: lb.Label
	if r.clearance_top {
		l = access_scheme_top()
	} else if r.clearance_set {
		l = r.clearance
	}
	l.trust = 0
	if r.trust_top {
		l.trust = u8(lb.config_trust_count(&label_scheme) - 1)
	} else if r.trust_set {
		l.trust = r.trust
	}
	return l
}

access_session_of :: #force_inline proc "contextless" (u: ^Acl_User) -> (l: lb.Label) {
	if u == nil || u.labels.clearance_top {
		l.compartments = access_top_label.compartments
		l.level = access_top_label.level
	} else if u.labels.clearance_set {
		l.compartments = u.labels.clearance.compartments
		l.level = u.labels.clearance.level
	}
	return
}

access_conn_session :: proc(c: ^Conn) -> lb.Label {
	if c.label != nil && c.label.explicit {
		return c.label.session
	}
	return lb.ceiling_session(access_ceiling(c.user))
}

@(private = "file")
access_word :: proc(argv: [][]u8, i: int, word: string) -> bool {
	return i < len(argv) && eq_nocase(argv[i], word)
}

access_needs_session :: #force_inline proc(cmd: ^Command, argv: [][]u8) -> bool {
	h := cmd.handler
	if h == cmd_subscribe || h == cmd_psubscribe || h == cmd_ssubscribe {
		return true
	}
	return h == cmd_client && access_word(argv, 1, "tracking") && access_word(argv, 2, "on")
}

access_persistence_refuses :: proc(cmd: ^Command, argv: [][]u8) -> bool {
	if !labels_on {
		return false
	}
	return cmd.handler == cmd_migrate
}

access_persistence_text :: proc "contextless" () -> string {
	if owners_on && !label_scheme_labelled {
		return ERR_OWNER_MIGRATE
	}
	return ERR_LABEL_MIGRATE
}

@(private = "file")
access_refuse :: proc(c: ^Conn, slot: ^Cmd_Slot, argv: [][]u8, msg: string) {
	keyspace_settle(c)
	stat_cur = nil
	if slot != nil {
		c.last_cmd = slot.cmd.name
	}
	if slot != nil && slot.cmd.handler == cmd_exec && .Multi in c.txf {
		tx_exec_abort(c, msg)
	} else {
		reply_error(c, msg)
		tx_flag(c)
	}
	if slot != nil && slot.stats != nil {
		stat_reject(slot.stats, argv)
	}
}

@(private = "file")
Access_Set_Memo :: struct {
	label:        lb.Label,
	levels:       u16,
	trusts:       u16,
	compartments: u16,
	id:           lb.Id,
	top:          bool,
}

@(private = "file")
access_label_same :: #force_inline proc "contextless" (a, b: lb.Label) -> bool {
	for w in 0 ..< lb.COMPARTMENT_WORDS {
		if a.compartments[w] != b.compartments[w] {
			return false
		}
	}
	return a.level == b.level && a.trust == b.trust
}

@(private = "file")
access_set_resolve :: proc(l: lb.Label, levels, trusts, compartments: u16, memo: ^Access_Set_Memo) -> (id: lb.Id, top: bool, ok: bool) {
	if !lb.config_valid(&label_scheme, l) {
		return
	}
	e: lb.Error
	id, e = lb.table_intern(&label_table, l)
	if e != .None {
		return
	}
	top = lb.dominates(l, access_scheme_top())
	if memo != nil {
		memo^ = Access_Set_Memo{l, levels, trusts, compartments, id, top}
	}
	ok = true
	return
}

@(private = "file")
access_text_same :: #force_inline proc "contextless" (a: string, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	return #force_inline runtime.memory_equal(raw_data(a), raw_data(b), len(a))
}
