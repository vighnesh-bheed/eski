package main

import "core:mem"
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

search_plain_options :: proc(options: ^fi.Execute_Options, view: ^Search_Query_View, index: ^Search_Index, parsed: ^fq.Parsed, request: ^Search_Request, sort: ^Search_Sort, knn: bool, window: int) {
	if knn || request.with_scores || options.explain_scores || options.track_matches || search_order_whole() {
		return
	}
	limit, limited := options.limit.?
	if limited && limit == 0 {
		options.unscored = true
		search_plain_note(.Unscored)
		return
	}
	if labels_on || sort.kind == .Score {
		return
	}
	options.unscored = true
	search_plain_note(.Unscored)
	if sort.kind != .Numeric || window <= 0 || window == max(int) || view.state.limited || len(view.snapshots) != 1 {
		return
	}
	db := search_scope_db(ow.SHARED_BOTTOM)
	if db == nil {
		return
	}
	for node in parsed.query.nodes {
		if node.kind == .Vector {
			return
		}
	}
	for field, i in index.spec.definition.fields {
		if field.name == request.sort_by {
			options.ordered = true
			search_plain_note(.Ordered)
			options.order_field = i
			options.order_desc = sort.desc
			options.limit = window
			view.state.page_from = min(request.offset, window)
			view.state.check_from = 0 if ht.registry_len(db.hreg) != 0 else view.state.page_from
			options.order_skip = view.state.check_from
			return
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
