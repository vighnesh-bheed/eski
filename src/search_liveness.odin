package main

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
