package main

import "base:runtime"
import dt "doctable"
import ht "hashtype"
import ow "owner"

SEARCH_LIVENESS_AUDIT :: #config(SEARCH_LIVENESS_AUDIT, false)

SEARCH_DUE_SLACK :: 64

Search_Due :: struct {
	at: i64,
	id: u32,
}

Search_Live_Work :: enum {
	Lookups,
	Pushed,
	Popped,
	Rebuilt,
	Registry,
	Judged,
	Scanned,
	Settled,
	Sought,
	Allocated,
}

@(thread_local)
search_live_work: [Search_Live_Work]int

search_live_whole: bool

search_live_note :: #force_inline proc "contextless" (kind: Search_Live_Work, n := 1) {
	when ODIN_TEST {
		search_live_work[kind] += n
	}
}

search_live_keyspace :: #force_inline proc "contextless" () -> bool {
	when ODIN_TEST {
		return search_live_whole
	} else {
		return false
	}
}

search_key_due :: proc "contextless" (db: ^Db, name: string) -> i64 {
	search_live_note(.Lookups)
	return db_deadline_in(db, transmute([]u8)name)
}

@(private = "file")
due_up :: proc "contextless" (h: []Search_Due, from: int) #no_bounds_check {
	k := from
	x := h[k]
	for k > 0 {
		parent := (k - 1) / 2
		if h[parent].at <= x.at {
			break
		}
		h[k] = h[parent]
		k = parent
	}
	h[k] = x
}

@(private = "file")
due_down :: proc "contextless" (h: []Search_Due, from: int) #no_bounds_check {
	n := len(h)
	k := from
	x := h[k]
	for {
		child := 2 * k + 1
		if child >= n {
			break
		}
		if child + 1 < n && h[child + 1].at < h[child].at {
			child += 1
		}
		if x.at <= h[child].at {
			break
		}
		h[k] = h[child]
		k = child
	}
	h[k] = x
}

@(private = "file")
search_due_rebuild :: proc(part: ^Search_Partition, db: ^Db) {
	clear(&part.due)
	if db.expires > 0 {
		for name, id in part.data.docs.keys {
			if at := search_key_due(db, name); at != 0 {
				if _, err := append(&part.due, Search_Due{at, id}); err != nil {
					store_fatal("out of memory")
				}
			}
		}
	}
	for start := len(part.due) / 2 - 1; start >= 0; start -= 1 {
		due_down(part.due[:], start)
	}
	if keep := 2 * (len(part.due) + SEARCH_DUE_SLACK); cap(part.due) > 2 * keep {
		shrink(&part.due, keep)
	}
	search_live_note(.Rebuilt)
}

@(private = "file")
search_due_push :: proc(part: ^Search_Partition, db: ^Db, id: u32, at: i64) {
	if part.due.allocator.procedure == nil {
		part.due.allocator = runtime.heap_allocator()
	}
	if len(part.due) >= 2 * dt.count(&part.data.docs) + SEARCH_DUE_SLACK {
		search_due_rebuild(part, db)
	}
	if _, err := append(&part.due, Search_Due{at, id}); err != nil {
		store_fatal("out of memory")
	}
	due_up(part.due[:], len(part.due) - 1)
	search_live_note(.Pushed)
}

search_due_destroy :: proc(part: ^Search_Partition) {
	delete(part.due)
	part.due = nil
}

search_due_added :: proc(part: ^Search_Partition, id: u32, name: string) {
	if labels_on || part.real.root == nil {
		return
	}
	db := search_scope_db(part.scope)
	if db == nil || db.expires == 0 {
		return
	}
	if at := search_key_due(db, name); at != 0 {
		search_due_push(part, db, id, at)
	}
}

when ODIN_TEST {
	@(private = "file")
	search_hook_counted :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			search_live_work[.Allocated] += 1
		}
		heap := runtime.heap_allocator()
		return heap.procedure(heap.data, mode, size, alignment, old_memory, old_size, loc)
	}
}

@(private = "file")
search_hook_context :: proc "contextless" () -> runtime.Context {
	c := runtime.default_context()
	when ODIN_TEST {
		c.allocator = runtime.Allocator{search_hook_counted, nil}
	}
	return c
}

search_deadline_written :: proc "contextless" (db: ^Db, key: []u8, on_json: bool, at: i64) {
	if labels_on {
		return
	}
	scopes, known := search_registry[ow.SHARED]
	if !known {
		return
	}
	name := string(key)
	for _, entry in scopes {
		for _, index in entry.indexes {
			if index.spec.on_json != on_json || !search_prefix_matches(index, name) {
				continue
			}
			context = search_hook_context()
			part := index.partitions[ow.SHARED_BOTTOM]
			if part == nil {
				continue
			}
			search_live_note(.Sought)
			if id, found := dt.lookup(&part.data.docs, name); found {
				search_due_push(part, db, id, at)
			}
		}
	}
}

@(private = "file")
search_keys_lapsed :: proc(part: ^Search_Partition, db: ^Db, now: u64) -> bool {
	if db.expires == 0 {
		return false
	}
	for len(part.due) > 0 {
		top := part.due[0]
		if top.at > i64(now) {
			return false
		}
		if doc := dt.get(&part.data.docs, top.id); doc != nil && search_key_due(db, doc.key) == top.at {
			return true
		}
		last := pop(&part.due)
		if len(part.due) > 0 {
			part.due[0] = last
			due_down(part.due[:], 0)
		}
		search_live_note(.Popped)
	}
	return false
}

@(private = "file")
search_fields_lapsed :: proc(part: ^Search_Partition, db: ^Db, now: u64) -> (known, lapsed: bool) #no_bounds_check {
	reg := db.hreg
	if ht.registry_len(reg) == 0 {
		return true, false
	}
	budget := dt.count(&part.data.docs) + SEARCH_DUE_SLACK
	stack: [64]int
	depth := 1
	for depth > 0 {
		depth -= 1
		i := stack[depth]
		item := reg.items[i]
		if item.expire >= now {
			continue
		}
		if budget == 0 {
			return false, false
		}
		budget -= 1
		search_live_note(.Registry)
		ref := ht.key_ref(item.h)
		if ref == nil {
			return false, false
		}
		if _, found := dt.lookup(&part.data.docs, string(hash_key_ref_bytes(ref))); found {
			return true, true
		}
		if left := 2 * i + 1; left < reg.len {
			stack[depth] = left
			depth += 1
			if left + 1 < reg.len {
				stack[depth] = left + 1
				depth += 1
			}
		}
	}
	return true, false
}

search_liveness_scan :: proc(part: ^Search_Partition, now: u64) -> bool {
	search_live_note(.Scanned)
	for name in part.data.docs.keys {
		view: Object_View
		value, _ := search_document_with_deadline(part.scope, name, part.on_json, &view)
		if value == nil || (!part.on_json && ht.registered_expire(ht.Hash(value)) < now) {
			return true
		}
	}
	return false
}

search_liveness_judge :: proc(part: ^Search_Partition, db: ^Db, now: u64) -> (judged, lapsed: bool) {
	if labels_on || search_live_keyspace() {
		return false, false
	}
	search_live_note(.Judged)
	judged, lapsed = true, search_keys_lapsed(part, db, now)
	if !lapsed && !part.on_json {
		judged, lapsed = search_fields_lapsed(part, db, now)
	}
	when SEARCH_LIVENESS_AUDIT {
		if judged && lapsed != search_liveness_scan(part, now) {
			store_fatal("search liveness audit: the index and the keyspace disagree about a partition")
		}
	}
	return
}

search_liveness_view :: proc(parts: []^Search_Partition) -> bool {
	if labels_on || search_live_keyspace() {
		return false
	}
	for part in parts {
		if search_scope_db(part.scope) == nil {
			return false
		}
	}
	return true
}

search_candidate_live :: proc(state: ^Search_Query_State, scope: ow.Scope, key: string) -> bool {
	view: Object_View
	if !state.judged {
		return search_document_live(search_document_exact(scope, key, state.on_json, &view), state.on_json, state.now)
	}
	search_live_note(.Settled)
	when SEARCH_LIVENESS_AUDIT {
		if !search_document_live(search_document_exact(scope, key, state.on_json, &view), state.on_json, state.now) {
			store_fatal("search liveness audit: a judged partition offered a document that is not live")
		}
	}
	return true
}
