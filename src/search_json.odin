package main

import "base:runtime"
import "core:mem"
import "core:strings"
import fi "ftindex"
import "jsondoc"
import "vmath"

search_json_workspace: jsondoc.Workspace

SEARCH_JSON_PATHS_BLOCK :: 1024

SEARCH_JSON_PATH_READY :: 1

SEARCH_JSON_PATH_PLAIN :: 2

Search_Json_Paths :: struct {
	arena: runtime.Arena,
	paths: []jsondoc.Path,
	state: []u8,
}

search_json_paths_make :: proc(count: int) -> ^Search_Json_Paths {
	heap := runtime.heap_allocator()
	held, held_error := new(Search_Json_Paths, heap)
	if held_error != nil {
		return nil
	}
	paths, paths_error := make([]jsondoc.Path, count, heap)
	state, state_error := make([]u8, count, heap)
	if paths_error != nil || state_error != nil {
		delete(paths, heap)
		delete(state, heap)
		free(held, heap)
		return nil
	}
	held^ = {arena = {backing_allocator = heap, minimum_block_size = SEARCH_JSON_PATHS_BLOCK}, paths = paths, state = state}
	return held
}

search_json_paths_free :: proc(part: ^Search_Partition) {
	held := part.json_paths
	if held == nil {
		return
	}
	heap := runtime.heap_allocator()
	runtime.arena_destroy(&held.arena)
	delete(held.paths, heap)
	delete(held.state, heap)
	free(held, heap)
	part.json_paths = nil
}

search_json_field_path :: proc(part: ^Search_Partition, field: int, text: string, allocator: mem.Allocator) -> (jsondoc.Path, jsondoc.Path_Error) {
	held := part.json_paths
	if held == nil {
		held = search_json_paths_make(len(part.data.definition.fields))
		if held == nil {
			return jsondoc.compile_path(text, allocator)
		}
		part.json_paths = held
	}
	if field >= len(held.state) || held.state[field] == SEARCH_JSON_PATH_PLAIN {
		return jsondoc.compile_path(text, allocator)
	}
	if held.state[field] == SEARCH_JSON_PATH_READY {
		return held.paths[field], {}
	}
	path, parse_error := jsondoc.compile_path(text, runtime.arena_allocator(&held.arena))
	if parse_error != {} {
		held.state[field] = SEARCH_JSON_PATH_PLAIN
		return jsondoc.compile_path(text, allocator)
	}
	held.paths[field] = path
	held.state[field] = SEARCH_JSON_PATH_READY
	return path, {}
}

search_add_json :: proc(part: ^Search_Partition, key: string, object: ^Json_Object, field_limit: int) -> (fi.Added, fi.Error) {
	if search_json_workspace.allocator.procedure == nil && !jsondoc.workspace_init(&search_json_workspace) {
		return {}, .Out_Of_Memory
	}
	defer jsondoc.workspace_reset(&search_json_workspace)
	allocator := search_json_workspace.allocator
	view: Json_Record_View = ---
	root := json_read_root(object, &view)
	def := &part.data.definition
	fields := make([]fi.Field_Input, len(def.fields), allocator)
	for field, i in def.fields[:min(field_limit, len(def.fields))] {
		if !field.no_index {
			path, parse_error := search_json_field_path(part, i, field.source, allocator)
			fields[i] = search_json_index_field(root, field, path, parse_error, allocator)
			if field.kind == .Numeric {
				fields[i].loose = search_sort_loose(root, field.source, path, parse_error, fields[i].values, allocator)
			}
		}
	}
	auxiliary: [2]fi.Value
	count := 0
	names := [2]string{def.language_field, def.score_field}
	for name in names {
		if name == "" {
			continue
		}
		if value := search_json_first(root, name, allocator); value != nil {
			if text, ok := search_json_scalar(value, allocator); ok {
				auxiliary[count] = {name, text}
				count += 1
			}
		}
	}
	return fi.add(&part.data, key, auxiliary[:count], measure = true, field_limit = field_limit, inputs = fields)
}

search_json_index_field :: proc(root: ^jsondoc.Value, field: fi.Field, path: jsondoc.Path, parse_error: jsondoc.Path_Error, allocator: mem.Allocator) -> fi.Field_Input {
	if parse_error != {} {
		return {invalid = "SEARCH_PATH_BAD Invalid JSONPath"}
	}
	kind := jsondoc.Field_Kind(field.kind)
	extract := jsondoc.extract_field(root, path, kind, allocator, field.vector.dim)
	if extract.error != "" {
		return {invalid = extract.error}
	}
	values := make([]fi.Value, len(extract.values), allocator)
	for value, i in extract.values {
		if field.kind == .Vector {
			blob, ok := search_json_vector(value, field.vector, allocator)
			if !ok {
				return {invalid = "SEARCH_VALUE_BAD Invalid JSON vector element"}
			}
			values[i].value = blob
		} else if boolean, ok := jsondoc.value_data(value).(bool); ok {
			values[i].value = "true" if boolean else "false"
		} else if text, written := search_json_scalar(value, allocator); written {
			values[i].value = text
		}
	}
	return {values = values}
}

search_json_vector :: proc(array: ^jsondoc.Value, options: fi.Vector_Options, allocator: mem.Allocator) -> (string, bool) {
	blob := make([]u8, options.dim * vmath.elem_size(options.elem), allocator)
	if blob == nil {
		return "", false
	}
	count, _ := jsondoc.array_count(array)
	for i in 0 ..< count {
		slot: jsondoc.Value
		n, _ := jsondoc.number(jsondoc.array_item(array, i, &slot))
		if !vmath.store_number(options.elem, blob, i, n) {
			return "", false
		}
	}
	return string(blob), true
}

search_json_matches :: proc(root: ^jsondoc.Value, source: string, allocator := context.temp_allocator) -> []jsondoc.Match {
	path, err := jsondoc.compile_path(source, allocator)
	if err != {} || path.expr == nil || path.expr.kind != .Selector {
		return nil
	}
	out, why := jsondoc.select_path(root, path, allocator)
	return out.matches[:] if why == "" else nil
}

search_json_first :: proc(root: ^jsondoc.Value, source: string, allocator := context.temp_allocator) -> ^jsondoc.Value {
	matches := search_json_matches(root, source, allocator)
	return matches[0].value if len(matches) != 0 else nil
}

search_json_scalar :: proc(value: ^jsondoc.Value, allocator := context.temp_allocator) -> (string, bool) {
	#partial switch data in jsondoc.value_data(value) {
	case string:
		return data, true
	case bool:
		return "1" if data else "0", true
	case jsondoc.Null:
		return "", false
	case:
		out, err := jsondoc.serialize(value, allocator = allocator)
		return out, err == ""
	}
}

search_json_text :: proc(value: ^jsondoc.Value) -> (string, bool) {
	return jsondoc.value_data(value).(string)
}

search_json_path_requested :: proc(identifier: string) -> bool {
	return strings.has_prefix(identifier, "$")
}

search_json_projection :: proc(object: ^Json_Object, source: string, dialect: int, expand: bool) -> (FT_Value, bool) {
	if object == nil {
		return nil, false
	}
	allocator := context.temp_allocator
	view: Json_Record_View = ---
	matches := search_json_matches(json_read_root(object, &view), source, allocator)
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

search_json_expand :: proc(value: ^jsondoc.Value, allocator: mem.Allocator) -> FT_Value {
	switch data in jsondoc.value_data(value) {
	case jsondoc.Null:
		return nil
	case bool:
		return i64(data)
	case i64:
		return data
	case u64:
		return FT_Json_Double(data)
	case f64:
		return FT_Json_Double(data)
	case string:
		return data
	case ^jsondoc.Packed:
		items := make([]FT_Value, int(data.count), allocator)
		slots := make([]jsondoc.Value, int(data.count), allocator)
		for &item, i in items {
			item = search_json_expand(jsondoc.packed_item(value, i, &slots[i]), allocator)
		}
		return items
	case ^jsondoc.Array:
		items := make([]FT_Value, len(data.items), allocator)
		for child, i in data.items {
			items[i] = search_json_expand(child, allocator)
		}
		return items
	case ^jsondoc.Object:
		fields := make([]FT_Cell, len(data.members), allocator)
		for member, i in data.members {
			fields[i] = {jsondoc.member_name(member), search_json_expand(member.value, allocator)}
		}
		return FT_Object(fields)
	}
	return nil
}

search_json_sort_value :: proc(object: ^Json_Object, path: string, numeric: bool) -> (FT_Value, bool) {
	if object == nil {
		return nil, false
	}
	view: Json_Record_View = ---
	value := jsondoc.first_item(search_json_first(json_read_root(object, &view), path), context.temp_allocator)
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
