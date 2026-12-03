package main

ERR_OWNER_QUOTA_OOM :: "OOM command not allowed when used memory > 'owner-quota'."

owner_quota_of :: #force_inline proc "contextless" (e: ^Owner_Entry) -> i64 {
	if e.keyspace.quota_set {
		return e.keyspace.quota
	}
	return owner_quota_default
}

owner_parts_of :: proc(e: ^Owner_Entry, out: ^[dynamic]^Owner_Part) {
	clear(out)
	ks := &e.keyspace
	if ks.space != nil {
		for k in 0 ..< int(ks.space.nparts) {
			append(out, owner_space_at(ks.space, k))
		}
	}
	if ks.spaces != nil {
		for sp in ks.spaces {
			for k in 0 ..< int(sp.nparts) {
				append(out, owner_space_at(sp, k))
			}
		}
	}
}
