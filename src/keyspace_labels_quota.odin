package main

import lb "label"
import vt "vsettype"

ERR_LABEL_QUOTA_OOM :: "OOM command not allowed when used memory > 'label-quota'."

label_quotas: map[lb.Id]int

label_quota_active :: #force_inline proc "contextless" () -> bool {
	return len(label_quotas) > 0
}

object_charged :: #force_inline proc "contextless" (db: ^Db, real, charge: int) {
	db.heap_bytes += charge
	db_used_memory += real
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
