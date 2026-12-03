package main

import "core:slice"
import ow "owner"
import vt "vsettype"

Search_Alias :: struct {
	name: string,
	scope: ow.Scope,
	target: ^Search_Index,
	age: u64,
	held: int,
}

Search_Alias_Bucket :: struct {
	names: map[string]^Search_Alias,
}

search_aliases: map[ow.Scope]^Search_Alias_Bucket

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

search_alias_drop :: proc(alias: ^Search_Alias) {
	a := vt.ledger_allocator(&search_memory)
	bucket := search_aliases[alias.scope]
	delete_key(&bucket.names, alias.name)
	search_scope_charge(alias.scope, -alias.held)
	delete(alias.name, a)
	if len(bucket.names) == 0 {
		delete(bucket.names)
		free(bucket, a)
		delete_key(&search_aliases, alias.scope)
		if len(search_aliases) == 0 {
			delete(search_aliases)
			search_aliases = nil
		} else if len(search_aliases) * 4 < cap(search_aliases) {
			shrink(&search_aliases)
		}
	} else if len(bucket.names) * 4 < cap(bucket.names) {
		shrink(&bucket.names)
	}
	free(alias, a)
}

search_aliases_ordered :: proc() -> []^Search_Alias {
	out := make([dynamic]^Search_Alias, context.temp_allocator)
	for _, bucket in search_aliases {
		for _, alias in bucket.names {
			append(&out, alias)
		}
	}
	slice.sort_by(out[:], proc(left, right: ^Search_Alias) -> bool { return left.age < right.age })
	return out[:]
}

search_alias_drop_target :: proc(index: ^Search_Index) {
	for alias in search_aliases_ordered() {
		if alias.target == index {
			search_alias_drop(alias)
		}
	}
}

search_alias_forget :: proc(owner: ow.Owner) {
	for alias in search_aliases_ordered() {
		if alias.scope.owner == owner {
			search_alias_drop(alias)
		}
	}
}

search_alias_owner_present :: proc(owner: ow.Owner) -> bool {
	for scope in search_aliases {
		if scope.owner == owner {
			return true
		}
	}
	return false
}

search_metadata_changed :: proc() {
	pst.dirty += 1
	if lua_active != nil {
		lua_active.wrote = true
	}
}
