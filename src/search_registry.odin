package main

import fi "ftindex"
import lb "label"
import ow "owner"
import vt "vsettype"

Search_Index :: struct {
	name:  string,
	scope: ow.Scope,
	age:   u64,
	uses:  i64,
	dialects: bit_set[1 ..= 4],
	spec:  Search_Create,
	held:  int,
	real:  vt.Charge,
	partitions: map[ow.Scope]^Search_Partition,
	cursors: map[FT_Cursor_Owner]^FT_Cursor_Bucket,
}

Search_Scope :: struct {
	indexes: map[string]^Search_Index,
}

search_registry: map[ow.Owner]map[lb.Id]^Search_Scope
search_age: u64

search_scope :: #force_inline proc "contextless" () -> ow.Scope {
	return access_scope() if labels_on else ow.SHARED_BOTTOM
}

search_visible :: proc(reader: ow.Scope, allocator := context.temp_allocator) -> [dynamic]^Search_Index {
	result := make([dynamic]^Search_Index, allocator)
	if reader.owner == ow.EVERY {
		for _, scopes in search_registry {
			search_scope_collect(scopes, reader.label, &result)
		}
	} else {
		if scopes, found := search_registry[reader.owner]; found {
			search_scope_collect(scopes, reader.label, &result)
		}
		if reader.owner != ow.SHARED {
			if scopes, found := search_registry[ow.SHARED]; found {
				search_scope_collect(scopes, reader.label, &result)
			}
		}
	}
	return result
}

@(private = "file")
search_scope_collect :: proc(scopes: map[lb.Id]^Search_Scope, reader: lb.Id, result: ^[dynamic]^Search_Index) {
	for marking, entry in scopes {
		if labels_on && !access_dominates(reader, marking) {
			continue
		}
		for _, index in entry.indexes {
			append(result, index)
		}
	}
}

@(private = "file")
search_index_release :: proc(index: ^Search_Index) {
	search_alias_drop_target(index)
	search_parts_clear(index)
	search_scope_charge(index.scope, -index.held)
	allocator := vt.charge_allocator(&index.real)
	fi.free_definition(&index.spec.definition, allocator)
	for prefix in index.spec.prefixes {
		delete(prefix, allocator)
	}
	delete(index.spec.prefixes, allocator)
	delete(index.spec.attributes, allocator)
	delete(index.name, allocator)
	free(index, vt.ledger_allocator(&search_memory))
}

search_owner_has_definitions :: proc(owner: ow.Owner) -> bool {
	_, found := search_registry[owner]
	return found || search_alias_owner_present(owner)
}

search_forget_owner :: proc(owner: ow.Owner) {
	ft_cursor_forget_owner(owner)
	search_alias_forget(owner)
	scopes, found := search_registry[owner]
	if !found {
		return
	}
	for _, bucket in scopes {
		for _, index in bucket.indexes {
			search_index_release(index)
		}
		delete(bucket.indexes)
		free(bucket, vt.ledger_allocator(&search_memory))
	}
	delete(scopes)
	delete_key(&search_registry, owner)
	search_release_empty_registry()
}

@(private = "file")
search_release_empty_registry :: proc() {
	if len(search_registry) == 0 {
		delete(search_registry)
		search_registry = nil
	} else if cap(search_registry) / 4 > len(search_registry) {
		shrink(&search_registry)
	}
}
