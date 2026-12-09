package main

import dt "doctable"
import fi "ftindex"
import ht "hashtype"
import "jsondoc"
import lp "listpack"
import "numindex"

SEARCH_EXACT_INTEGER :: i64(1) << 53

SEARCH_PLAIN_DIGITS :: 15

search_hash_number :: proc(value: ht.Value) -> (f64, bool) {
	if search_order_whole() {
		buf: [lp.DECIMAL_BUFFER_BYTES]u8
		return fi.number_parse(string(ht.value_bytes(value, &buf)))
	}
	if value.is_int {
		if value.ival > -SEARCH_EXACT_INTEGER && value.ival < SEARCH_EXACT_INTEGER {
			return f64(value.ival), true
		}
		buf: [lp.DECIMAL_BUFFER_BYTES]u8
		return fi.number_parse(string(ht.value_bytes(value, &buf)))
	}
	return search_text_number(value.str)
}

search_text_number :: proc(bytes: []u8) -> (f64, bool) {
	negative := len(bytes) > 0 && bytes[0] == '-'
	digits := bytes[1:] if negative else bytes
	if len(digits) >= 1 && len(digits) <= SEARCH_PLAIN_DIGITS && !search_order_whole() {
		whole: u64
		plain := true
		for b in digits {
			d := b - '0'
			if d > 9 {
				plain = false
				break
			}
			whole = whole * 10 + u64(d)
		}
		if plain && !(negative && whole == 0) {
			return -f64(whole) if negative else f64(whole), true
		}
	}
	return fi.number_parse(string(bytes))
}

search_row_document :: proc(row: ^Search_Row, on_json: bool, view: ^Object_View) -> rawptr {
	if !row.resolved || search_order_whole() {
		row.document = search_document_exact(row.scope, row.key, on_json, view)
		row.packed = row.document != nil && row.document == rawptr(&view.hash)
		if row.packed {
			row.document = rawptr(view.hash.lp)
		}
		row.resolved = true
		search_work_note(.Documents)
	}
	if row.packed {
		view.hash = {lp = ([^]u8)(row.document)}
		return &view.hash
	}
	return row.document
}

search_row_resolve :: proc(row: ^Search_Row, on_json: bool) -> rawptr {
	view: Object_View
	search_row_document(row, on_json, &view)
	return row.document
}

search_row_prefetch :: #force_inline proc(row: ^Search_Row) {
	view := ht.Hash_Object{lp = ([^]u8)(row.document)}
	ht.prefetch_fields(&view if row.packed else ht.Hash(row.document))
}

search_row_hash :: proc(row: ^Search_Row, view: ^Object_View) -> ht.Hash {
	return ht.Hash(search_row_document(row, false, view))
}

search_row_json :: proc(row: ^Search_Row) -> ^Json_Object {
	view: Object_View
	return cast(^Json_Object)search_row_document(row, true, &view)
}

Search_Json_Source :: struct {
	text:     string,
	path:     jsondoc.Path,
	prepared: bool,
	usable:   bool,
	direct:   bool,
	numbers:  ^Search_Number_Column,
}

SEARCH_SORT_READS :: 64

SEARCH_SORT_SHARE :: 16

SEARCH_SORT_IDS :: 1 << 22

Search_Number_Column :: struct {
	index:  ^numindex.Index,
	limit:  int,
	reads:  int,
	tried:  bool,
	values: []f64,
	states: []u8,
}

Search_Sort_Offer :: struct {
	field:   string,
	numbers: ^numindex.Index,
	limit:   int,
}

@(thread_local)
search_sort_offer: Search_Sort_Offer

search_sort_offer_make :: proc(index: ^Search_Index, slot: int, field: string) {
	if labels_on || search_order_whole() {
		return
	}
	scope := search_scope()
	db := search_scope_db(scope)
	if db == nil || db.expires != 0 || ht.registry_len(db.hreg) != 0 {
		return
	}
	part := index.partitions[scope]
	if part == nil || part.on_json || slot >= len(part.data.slots) || slot >= len(part.data.definition.fields) {
		return
	}
	held := &part.data.definition.fields[slot]
	numbers := part.data.slots[slot].numbers
	if numbers == nil || held.kind != .Numeric || held.source != field {
		return
	}
	search_sort_offer = {field, numbers, int(dt.max_id(&part.data.docs)) + 1}
}

search_number_column_value :: proc(column: ^Search_Number_Column, id: u32) -> (f64, bool) {
	if column.values == nil {
		if column.tried {
			return 0, false
		}
		count := numindex.count(column.index)
		column.reads += 1
		if column.reads <= max(SEARCH_SORT_READS, count / SEARCH_SORT_SHARE) {
			return 0, false
		}
		column.tried = true
		if column.limit > SEARCH_SORT_IDS || column.limit > 8 * count + 4096 {
			return 0, false
		}
		a := context.temp_allocator
		values := make([]f64, column.limit, a)
		states := make([]u8, column.limit, a)
		if values == nil || states == nil {
			return 0, false
		}
		search_work_note(.Entries, numindex.column_fill_dense(column.index, values, states))
		column.values, column.states = values, states
	}
	if int(id) >= len(column.states) || column.states[id] != numindex.COLUMN_SINGLE {
		return 0, false
	}
	value := column.values[id]
	return value, value != 0
}

search_json_source :: proc(text: string) -> Search_Json_Source {
	return {text = text}
}

search_json_source_prepare :: proc(source: ^Search_Json_Source, path: jsondoc.Path, err: jsondoc.Path_Error) {
	source.path = path
	source.usable = err == {} && path.expr != nil && path.expr.kind == .Selector
	source.direct = source.usable && path.expr.rooted && !search_order_whole()
	if source.direct {
		for step in path.expr.steps {
			source.direct = source.direct && step.kind == .Name && !step.descend
		}
	}
	source.prepared = true
}

search_json_source_matches :: proc(root: ^jsondoc.Value, source: ^Search_Json_Source, single: ^[1]jsondoc.Match) -> []jsondoc.Match {
	if !source.prepared || search_order_whole() {
		path, err := jsondoc.compile_path(source.text, context.temp_allocator)
		search_json_source_prepare(source, path, err)
		search_work_note(.Paths)
	}
	if !source.usable {
		return nil
	}
	if source.direct {
		if root == nil {
			return nil
		}
		found := jsondoc.Match{value = root, parent = root.parent, index = -1}
		for step in source.path.expr.steps {
			object := jsondoc.as_object(found.value)
			if object == nil {
				return nil
			}
			at := jsondoc.object_index(object, step.name)
			if at < 0 {
				return nil
			}
			member := object.members[at]
			found = {member.value, found.value, at, jsondoc.member_name(member)}
		}
		single[0] = found
		return single[:]
	}
	out, why := jsondoc.select_path(root, source.path, context.temp_allocator)
	return out.matches[:] if why == "" else nil
}

search_json_source_sort_value :: proc(object: ^Json_Object, source: ^Search_Json_Source, numeric: bool) -> (FT_Value, bool) {
	if object == nil {
		return nil, false
	}
	view: Json_Record_View = ---
	return search_json_root_sort_value(json_read_root(object, &view), source, numeric)
}

search_json_root_sort_value :: proc(root: ^jsondoc.Value, source: ^Search_Json_Source, numeric: bool) -> (FT_Value, bool) {
	value: ^jsondoc.Value
	single: [1]jsondoc.Match = ---
	if matches := search_json_source_matches(root, source, &single); len(matches) != 0 {
		value = matches[0].value
	}
	value = jsondoc.first_item(value, context.temp_allocator)
	if value != nil {
		if numeric {
			if number, ok := jsondoc.number(value); ok {
				return number, true
			}
		} else if text, ok := jsondoc.value_data(value).(string); ok {
			return text, true
		}
	}
	return nil, false
}

search_json_source_projection :: proc(object: ^Json_Object, source: ^Search_Json_Source, dialect: int, expand: bool) -> (FT_Value, bool) {
	if object == nil {
		return nil, false
	}
	allocator := context.temp_allocator
	view: Json_Record_View = ---
	single: [1]jsondoc.Match = ---
	matches := search_json_source_matches(json_read_root(object, &view), source, &single)
	if len(matches) == 0 {
		return nil, false
	}
	if expand {
		values := make([]FT_Value, len(matches), allocator)
		for match, i in matches {
			values[i] = search_json_expand(match.value, allocator)
		}
		return values, true
	}
	if dialect >= 3 {
		text, ok := jsondoc.serialize_path_matches(matches, allocator)
		return text, ok
	}
	value := matches[0].value
	if _, explicit_null := jsondoc.value_data(value).(jsondoc.Null); explicit_null {
		return nil, true
	}
	if number, numeric := jsondoc.number(value); numeric {
		return number, true
	}
	text, ok := search_json_scalar(value, allocator)
	return text, ok
}

search_sort_source :: proc(sort: ^Search_Sort) -> Search_Json_Source {
	offer := search_sort_offer
	search_sort_offer = {}
	if sort.on_json && (sort.kind == .Numeric || sort.kind == .Text) {
		return search_json_source(sort.field)
	}
	out: Search_Json_Source
	if offer.numbers != nil && sort.kind == .Numeric && !sort.scoped && raw_data(offer.field) == raw_data(sort.field) && len(offer.field) == len(sort.field) {
		column := new(Search_Number_Column, context.temp_allocator)
		if column != nil {
			column.index, column.limit = offer.numbers, offer.limit
			out.numbers = column
		}
	}
	return out
}

search_row_payload :: proc(row: ^Search_Row, name: string, now: u64, on_json: bool) -> (string, bool) {
	if name == "" {
		return "", false
	}
	if on_json {
		if object := search_row_json(row); object != nil {
			view: Json_Record_View = ---
			if value := search_json_first(json_read_root(object, &view), name); value != nil {
				return search_json_scalar(value)
			}
		}
		return "", false
	}
	view: Object_View
	if h := search_row_hash(row, &view); h != nil {
		return search_hash_payload(h, name, now)
	}
	return "", false
}
