package main

import "core:mem"
import dt "doctable"
import fi "ftindex"
import fq "ftquery"
import ht "hashtype"
import "jsondoc"
import ow "owner"

Search_Plain_Work :: enum {
	Unscored,
	Ordered,
	Checked,
	Refused,
	Redone,
}

@(thread_local)
search_plain_work: [Search_Plain_Work]int

search_plain_note :: #force_inline proc "contextless" (kind: Search_Plain_Work, n := 1) {
	when ODIN_TEST {
		search_plain_work[kind] += n
	}
}

search_plain_options :: proc(options: ^fi.Execute_Options, view: ^Search_Query_View, parsed: ^fq.Parsed, request: ^Search_Request, sort: ^Search_Sort, knn: bool, window: int) {
	if knn || request.with_scores || options.explain_scores || options.track_matches || search_order_whole() {
		return
	}
	limit, limited := options.limit.?
	if limited && limit == 0 {
		options.unscored = true
		search_plain_note(.Unscored)
		return
	}
	if sort.kind == .Score {
		return
	}
	options.unscored = true
	search_plain_note(.Unscored)
	if sort.kind != .Numeric || window <= 0 || window == max(int) || view.state.limited || len(view.snapshots) == 0 {
		return
	}
	for node in parsed.query.nodes {
		if node.kind == .Vector {
			return
		}
	}
	if !labels_on {
		db := search_scope_db(ow.SHARED_BOTTOM)
		if db == nil || len(view.snapshots) != 1 {
			return
		}
		view.state.page_from = min(request.offset, window)
		view.state.check_from = 0 if ht.registry_len(db.hreg) != 0 else view.state.page_from
	}
	options.ordered = true
	search_plain_note(.Ordered)
	options.order_field, options.order_desc = sort.slot, sort.desc
	options.order_skip, options.order_ties = view.state.check_from, labels_on
	options.limit = window
}

search_ordered_rows :: proc(view: ^Search_Query_View, found: ^[dynamic]Search_Row, hits: []fi.Hit, ordinal: int, pick: ^Search_Pick) {
	data := view.view.indexes[ordinal]
	scope := view.state.scopes[data]
	stored := &pick.source if pick.sort.on_json else nil
	for hit, at in hits {
		doc := dt.get(&data.docs, hit.doc)
		row := Search_Row{key = doc.key, scope = scope, id = hit.doc, part = u32(ordinal), sort = {true, hit.score, ""}}
		if labels_on && !search_rows_wanted(found[:], &row, pick) {
			if hit.score != found[0].sort.number {
				break
			}
			continue
		}
		row.sort = search_row_sort_value(&row, pick.sort^, pick.now, stored)
		if !row.sort.present || row.sort.number != hit.score {
			search_plain_note(.Refused)
			view.state.refused = true
			return
		}
		search_plain_note(.Checked)
		if labels_on {
			search_rows_place(found, row, pick)
		} else if view.state.check_from + at >= view.state.page_from {
			search_work_note(.Rows)
			append(found, row)
		}
	}
	view.state.placed = !labels_on
}

search_ordered_audit :: proc(c: ^Conn, p: ^FT_Search_Prepared, rows: []Search_Row, total: int) {
	when SEARCH_LIVENESS_AUDIT {
		if !p.picking || (!p.options.ordered && len(p.pick.source.numbers) == 0) {
			return
		}
		view := &p.view
		state := view.state
		view.state.deadline, view.state.placed = 0, false
		pick := p.pick
		pick.heaped, pick.source.numbers = false, nil
		again, count, _, good := search_collect(c, view, p.parsed, p.scored, nil, nil, false, &pick)
		view.state = state
		if state.placed {
			again = again[min(state.page_from, len(again)):]
		}
		same := good && count == total && len(again) == len(rows)
		for at := 0; same && at < len(rows); at += 1 {
			a, b := &again[at], &rows[at]
			same = a.key == b.key && a.scope == b.scope && a.sort.present == b.sort.present && transmute(u64)a.sort.number == transmute(u64)b.sort.number
		}
		if !same {
			store_fatal("search liveness audit: a page ordered by a numeric index differs from the sorted documents")
		}
	}
}

search_sort_loose :: proc(root: ^jsondoc.Value, source_text: string, path: jsondoc.Path, parse_error: jsondoc.Path_Error, values: []fi.Value, allocator: mem.Allocator) -> bool {
	context.temp_allocator = allocator
	source := search_json_source(source_text)
	search_json_source_prepare(&source, path, parse_error)
	read, present := search_json_root_sort_value(root, &source, true)
	if !present {
		return len(values) != 0
	}
	if len(values) != 1 {
		return true
	}
	number, numeric := read.(f64)
	indexed, parsed := fi.number_parse(values[0].value)
	return !numeric || !parsed || indexed != number
}
