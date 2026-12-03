package main

import ow "owner"

search_scope_precedes :: proc(reader, left, right: ow.Scope, left_age, right_age: u64) -> bool {
	if (left.label == reader.label) != (right.label == reader.label) {
		return left.label == reader.label
	}
	if rank := scope_compare(reader.owner, left, right); rank != 0 {
		return rank > 0
	}
	return left_age < right_age
}

search_alias_bytes :: proc(name: string) -> int {
	return 1024 + 2 * len(name)
}

search_metadata_changed :: proc() {
	pst.dirty += 1
	if lua_active != nil {
		lua_active.wrote = true
	}
}
