package main

import "core:mem"
import fi "ftindex"
import "jsondoc"

Search_Plain_Work :: enum {
	Unscored,
	Ordered,
	Checked,
	Refused,
	Redone,
}

search_plain_work: [Search_Plain_Work]int

search_plain_note :: #force_inline proc "contextless" (kind: Search_Plain_Work, n := 1) {
	when ODIN_TEST {
		search_plain_work[kind] += n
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
