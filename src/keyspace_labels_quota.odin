package main

import ht "hashtype"
import lb "label"
import ow "owner"
import lt "listtype"
import st "settype"
import sm "streamtype"
import vt "vsettype"
import zt "zsettype"

ERR_LABEL_QUOTA_OOM :: "OOM command not allowed when used memory > 'label-quota'."

label_quotas: map[lb.Id]int

label_quota_active :: #force_inline proc "contextless" () -> bool {
	return len(label_quotas) > 0
}

label_partition_bytes :: proc "contextless" (p: ^Db) -> int {
	return key_table_charge(p) + p.slab.live + p.heap_bytes
}

key_table_charge :: proc "contextless" (p: ^Db) -> int {
	live := db_size_of(p)
	if live == 0 {
		return 0
	}
	heap := p.role & DB_ROLE_HEAP != 0
	if heap && owner_compact && live <= TABLE_SHORT_FULL / 2 {
		lanes := TABLE_SHORT_FIRST
		for lanes < live {
			lanes *= 2
		}
		return GROUP_SLOTS + lanes * SLOT_BYTES
	}
	cap := TABLE_MIN_CAP
	for live > cap - cap / 8 {
		cap *= 2
	}
	if heap && cap <= TABLE_HEAP_MAX_CAP {
		return table_heap_size(cap)
	}
	return table_alloc_size(cap)
}

object_charged :: #force_inline proc "contextless" (db: ^Db, real, charge: int) {
	db.heap_bytes += charge
	db_used_memory += real
}

object_chg_of :: proc "contextless" (type: Obj_Type, obj: rawptr) -> int {
	if obj == nil {
		return 0
	}
	#partial switch type {
	case .Hash:
		return ht.Hash(obj).chg
	case .Set:
		return st.Set(obj).chg
	case .List:
		return lt.List(obj).chg
	case .Zset:
		return zt.Zset(obj).chg
	case .Stream:
		return stream_chg(sm.Stream(obj))
	case .Json:
		return json_object_content_memory(cast(^Json_Object)obj)
	}
	return object_acct_of(type, obj)
}

object_held_of :: #force_inline proc "contextless" (type: Obj_Type, obj: rawptr) -> int {
	if labels_on {
		return object_chg_of(type, obj)
	}
	return object_acct_of(type, obj)
}

stream_chg :: proc "contextless" (s: sm.Stream) -> int {
	if p := sm.charge_slot(s); p != nil {
		return p^
	}
	return s.acct
}

stream_chg_store :: proc "contextless" (s: sm.Stream, real: int) -> int {
	p := sm.charge_slot(s)
	if p == nil {
		return real
	}
	p^ = sm.charge(s)
	return p^
}

label_flush_charged :: proc "contextless" (db: ^Db, vp: ^Val_Handle) {
	type := vp.slab.info.type
	obj := rawptr(vp.ref.addr)
	db.heap_bytes += object_acct_of(type, obj) - object_chg_of(type, obj)
}

label_used :: proc(id: lb.Id) -> int {
	total := search_scope_charged(ow.Scope{label = id, owner = ow.SHARED})
	for i in 0 ..< len(label_dbs) {
		if p := label_part(i, id); p != nil {
			total += label_partition_bytes(p)
		}
	}
	return total
}

label_quota_check :: proc(cmd: ^Command, spec: ^Cmd_Spec, argv: [][]u8) -> string {
	if spec == nil || .Denyoom not_in spec.flags {
		return ""
	}
	quota, ok := label_quotas[access.id]
	if !ok {
		return ""
	}
	if label_used(access.id) <= quota {
		return ""
	}
	keys := db_size_of(db_cur)
	label_quota_expire(access.id)
	if db_size_of(db_cur) != keys {
		if msg := label_write_check(cmd, spec, argv); msg != "" {
			return msg
		}
	}
	if label_used(access.id) <= quota {
		return ""
	}
	evict_in_label(access.id, quota)
	if label_used(access.id) > quota {
		return ERR_LABEL_QUOTA_OOM
	}
	return ""
}

label_quota_expire :: proc(id: lb.Id) {
	if aof.loading || pst.loading || expiry_deletion_paused() {
		return
	}
	now := expire_now()
	for i in 0 ..< len(label_dbs) {
		if p := label_part(i, id); p != nil {
			db_quota_expire(p, now)
		}
	}
}

debug_charge_skew :: proc(c: ^Conn, arg: []u8) {
	delta, ok := parse_i64(arg)
	if !ok {
		reply_error(c, ERR_NOT_INT)
		return
	}
	cur_db().heap_bytes += int(delta)
	reply_ok(c)
}

@(private = "file")
charge_check_vset :: proc "contextless" (d: ^Db, s: vt.Vset) -> int {
	if d.role & DB_ROLE_OWNER != 0 {
		return vt.scope_charge(s, d.label, vt.Owner(d.owner))
	}
	return vt.label_charge(s, d.label)
}
