package main

import "base:runtime"
import dt "doctable"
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

search_candidate_live :: proc(state: ^Search_Query_State, scope: ow.Scope, key: string) -> bool {
	if !state.judged {
		return search_document_live(search_document_exact(scope, key, state.on_json), state.on_json, state.now)
	}
	search_live_note(.Settled)
	when SEARCH_LIVENESS_AUDIT {
		if !search_document_live(search_document_exact(scope, key, state.on_json), state.on_json, state.now) {
			store_fatal("search liveness audit: a judged partition offered a document that is not live")
		}
	}
	return true
}
