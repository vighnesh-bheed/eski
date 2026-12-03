package main

import "base:runtime"
import "core:strings"
import fi "ftindex"
import ht "hashtype"
import lp "listpack"
import ow "owner"

Search_Activity :: struct {
	indexing_ns: i64,
	gc_ns:       i64,
	gc_last_ns:  i64,
	gc_last_at:  i64,
	gc_cycles:   i64,
	gc_bytes:    i64,
	gc_pass_ns:  i64,
	gc_pass_bytes: i64,
}

Search_Error_Order :: struct {
	order: u64,
	failures: int,
}

search_error_order: u64

search_charge_warned: bool

search_db_scope :: #force_inline proc "contextless" (db: ^Db) -> ow.Scope {
	return ow.Scope{db.label, db.owner} if labels_on else ow.SHARED_BOTTOM
}

search_scope_db :: proc (scope: ow.Scope) -> ^Db {
	if !labels_on {
		return &dbs[0] if scope == ow.SHARED_BOTTOM else nil
	}
	if scope.owner == ow.SHARED {
		return label_part(0, scope.label)
	}
	if e := owner_entry(scope.owner); e != nil {
		if part := owner_space_part(owner_space_of(e, 0), scope.label); part != nil {
			return owner_db(part)
		}
	}
	return nil
}

search_hash_exact :: proc(scope: ow.Scope, name: string) -> ht.Hash {
	return ht.Hash(search_document_exact(scope, name, false))
}

search_document_exact :: proc(scope: ow.Scope, name: string, on_json: bool) -> rawptr {
	value, _ := search_document_with_deadline(scope, name, on_json)
	return value
}

search_document_with_deadline :: proc(scope: ow.Scope, name: string, on_json: bool) -> (rawptr, u64) {
	db := search_scope_db(scope)
	if db == nil {
		return nil, 0
	}
	return search_document_in(db, name, on_json)
}

@(private = "file")
search_document_in :: proc(db: ^Db, name: string, on_json: bool) -> (rawptr, u64) {
	saved := store_no_touch
	store_no_touch = true
	defer store_no_touch = saved
	search_live_note(.Lookups)
	if entry := db_find_raw_in(db, transmute([]u8)name); entry != nil && !entry_expired(entry) {
		return entry_object(entry, .Json if on_json else .Hash), u64(entry.expire_at)
	}
	return nil, 0
}

search_document_live :: proc(value: rawptr, on_json: bool, now: u64) -> bool {
	if on_json {
		return value != nil
	}
	return search_hash_live(ht.Hash(value), now)
}

search_definition_buildable :: proc(definition: fi.Definition, on_json: bool) -> bool {
	trial: fi.Index
	factory: fi.Vector_Factory = fi.multi_vector_factory if on_json else nil
	if fi.init(&trial, definition, factory, nil, scoped = true) != .None {
		return false
	}
	fi.destroy(&trial)
	return true
}

SEARCH_SWEEP_WITHOUT_ROWS :: (int(offset_of(fi.Sweep, rows)) + align_of(fi.Sweep) - 1) &~ (align_of(fi.Sweep) - 1)

#assert(size_of(fi.Sweep) == (int(offset_of(fi.Sweep, rows)) + size_of(rawptr) + align_of(fi.Sweep) - 1) &~ (align_of(fi.Sweep) - 1))

@(private = "file")
search_part_added := -1

@(private = "file")
search_restore_errors :: proc(dst: ^fi.Field_Errors, src: fi.Field_Errors, allocator: runtime.Allocator) {
	delete(dst.last_key, allocator)
	delete(dst.last_error, allocator)
	dst^ = src
	dst.last_key = strings.clone(src.last_key, allocator)
	dst.last_error = strings.clone(src.last_error, allocator)
}

@(private = "file")
search_hash_value :: proc(h: ht.Hash, field: string, now: u64, values: ^[dynamic]fi.Value, integers: [][lp.DECIMAL_BUFFER_BYTES]u8) {
	value, state := ht.get(h, transmute([]u8)field, now, false)
	if .Live in state {
		bytes := ht.value_bytes(value, &integers[len(values^)])
		append(values, fi.Value{field, string(bytes)})
	}
}

search_hash_live :: proc(h: ht.Hash, now: u64) -> bool {
	if h == nil || ht.length(h) == 0 {
		return false
	}
	if ht.registered_expire(h) >= now {
		return true
	}
	it := ht.iterator_live(h, now)
	return ht.next(&it)
}
