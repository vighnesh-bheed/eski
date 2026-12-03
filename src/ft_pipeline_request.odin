package main

import "core:strings"

FT_AGGREGATE_LIMIT :: 2_147_483_648
FT_CURSOR_COUNT :: 1000
FT_CURSOR_IDLE :: 300_000

FT_Cursor_Options :: struct {
	enabled: bool,
	count:   int,
	idle_ms: i64,
}

FT_Pipeline_Kind :: enum {
	Load,
	Apply,
	Filter,
	Group,
	Sort,
	Limit,
}

FT_Pipeline_Step :: struct {
	kind: FT_Pipeline_Kind,
	fields: []Search_Return_Field,
	all: bool,
	expr: ^FT_Expr,
	name: string,
	reducers: []FT_Reducer,
	order: []FT_Order,
	maximum, offset, count: int,
}

FT_Order :: struct {
	name: string,
	desc: bool,
}

FT_Pipeline :: struct {
	search: Search_Request,
	steps: [dynamic]FT_Pipeline_Step,
	cursor: FT_Cursor_Options,
	scorer: string,
	add_scores: bool,
	expand: bool,
	sorted: bool,
	count_all: Maybe(bool),
	no_sort: bool,
}

ft_property :: proc "contextless" (name: string) -> string {
	return name[1:] if len(name) > 0 && name[0] == '@' else name
}

ft_token :: proc "contextless" (arg: []u8) -> string {
	return string(search_option_text(arg))
}

ft_error :: proc(parts: ..string) -> string {
	return search_error_text(context.temp_allocator, ..parts)
}

ft_int_text :: proc(i: i64) -> string {
	buf: [24]u8
	n := format_i64(raw_data(buf[:]), i)
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

ft_argument_error :: proc(name, message: string) -> string {
	return search_argument_error(name, message, context.temp_allocator)
}

ft_unknown_argument :: proc(args: [][]u8, at: int, name := "main") -> string {
	pos: [24]u8
	n := format_i64(raw_data(pos[:]), i64(at + 1))
	return ft_error("SEARCH_ARG_UNRECOGNIZED Unknown argument `", ft_token(args[at]), "` at position ", string(pos[:n]), " for <", name, ">")
}

ft_cursor_options :: proc(args: [][]u8, at: ^int, out: ^FT_Cursor_Options) -> string {
	out^ = {true, FT_CURSOR_COUNT, ft_config_numbers[.Cursor_Idle]}
	for at^ < len(args) {
		token := args[at^]
		is_count := eq_nocase(token, "count")
		if !is_count && !eq_nocase(token, "maxidle") {
			break
		}
		name := "COUNT" if is_count else "MAXIDLE"
		at^ += 1
		if at^ == len(args) {
			return ft_argument_error(name, SEARCH_MISSING_ARGUMENT)
		}
		value, ok := search_number(args[at^])
		if !ok {
			return ft_argument_error(name, SEARCH_INVALID_ARGUMENT)
		}
		if value <= 0 || value > i64(max(u32)) {
			return ft_argument_error(name, SEARCH_ARGUMENT_BOUNDS)
		}
		if is_count {
			out.count = int(value)
		} else {
			out.idle_ms = min(value, ft_config_numbers[.Cursor_Idle])
		}
		at^ += 1
	}
	return ""
}

ft_pipeline_has_limit :: proc(pipeline: ^FT_Pipeline) -> bool {
	for step in pipeline.steps {
		if step.kind == .Limit {
			return true
		}
	}
	return false
}

ft_pipeline_search_option :: proc(out: ^FT_Pipeline, token: string, args: [][]u8, at: ^int) -> string {
	switch token {
	case "ADDSCORES":
		out.add_scores = true
	case "VERBATIM":
		out.search.query_options.verbatim = true
	case "NOSTOPWORDS":
		out.search.query_options.no_stop_words = true
	case "SCORER", "LANGUAGE", "FORMAT":
		if at^ == len(args) {
			return ft_argument_error(token, SEARCH_MISSING_ARGUMENT)
		}
		value := args[at^]
		at^ += 1
		switch token {
		case "SCORER":
			out.scorer = ft_token(value)
		case "LANGUAGE":
			language_args := [2][]u8{args[at^-2], value}
			request, err := search_request_parse(language_args[:])
			if err != "" {
				return err
			}
			out.search.query_options.language = request.query_options.language
		case "FORMAT":
			if eq_nocase(value, "expand") {
				out.expand = true
			} else if !eq_nocase(value, "string") {
				return "SEARCH_VALUE_BAD Invalid FORMAT value"
			}
		}
	}
	return ""
}

ft_load_fields :: proc(args: [][]u8) -> ([]Search_Return_Field, string) {
	fields := make([dynamic]Search_Return_Field, 0, len(args), context.temp_allocator)
	for at := 0; at < len(args); {
		name := ft_property(ft_token(args[at]))
		identifier := name
		at += 1
		if at < len(args) && eq_nocase(args[at], "as") {
			if at + 1 == len(args) {
				return nil, "SEARCH_PARSE_ARGS LOAD path AS name - must be accompanied with NAME"
			}
			name = ft_token(args[at+1])
			at += 2
		}
		append(&fields, Search_Return_Field{identifier, name})
	}
	return fields[:], ""
}

ft_sort_fields :: proc(args: [][]u8) -> ([]FT_Order, string) {
	order := make([dynamic]FT_Order, context.temp_allocator)
	for at := 0; at < len(args); {
		token := args[at]
		at += 1
		if eq_nocase(token, "asc") || eq_nocase(token, "desc") {
			continue
		}
		name := ft_token(token)
		if len(name) == 0 || name[0] != '@' {
			return nil, ft_error("SEARCH_PARSE_ARGS MISSING ASC or DESC after sort field (", name, ")")
		}
		field := FT_Order{name = ft_property(name)}
		if at < len(args) && (eq_nocase(args[at], "asc") || eq_nocase(args[at], "desc")) {
			field.desc = eq_nocase(args[at], "desc")
			at += 1
		}
		append(&order, field)
	}
	return order[:], ""
}

ft_aggregate_limit :: proc(args: [][]u8, hybrid: bool) -> (int, int, string) {
	if hybrid {
		return search_limit(args)
	}
	if len(args) < 2 {
		return 0, 0, "SEARCH_PARSE_ARGS LIMIT requires two arguments"
	}
	offset, good_offset := search_number(args[0])
	count, good_count := search_number(args[1])
	if !good_offset || !good_count || offset < 0 || count < 0 {
		return 0, 0, "SEARCH_PARSE_ARGS LIMIT needs two numeric arguments"
	}
	if count == 0 && offset != 0 {
		return 0, 0, "SEARCH_LIMIT_OVER The `offset` of the LIMIT must be 0 when `num` is 0"
	}
	limit := ft_config_numbers[.Max_Aggregate]
	return search_limit_bounds(offset, count, limit if limit >= 0 else FT_AGGREGATE_LIMIT)
}
