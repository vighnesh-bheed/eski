package main

import "core:mem"
import "ftquery"

Search_Return_Field :: struct {
	identifier: string,
	name:       string,
}

@(private = "file")
Search_Option :: enum {
	Unknown,
	No_Content, With_Scores, With_Sort_Keys, With_Count, Scorer, Return, Sort_By,
	Limit, Params, Dialect, Verbatim, No_Stop_Words, Language, In_Order, Slop,
	Timeout, In_Keys, In_Fields, With_Payloads, Filter, Geo_Filter, Summarize,
	Highlight, Expander, Explain_Score, Payload, Format,
}

@(private = "file")
SEARCH_OPTION_NAMES := [Search_Option]string {
	.Unknown        = "",
	.No_Content     = "nocontent",
	.With_Scores    = "withscores",
	.With_Sort_Keys = "withsortkeys",
	.With_Count     = "withcount",
	.Scorer         = "scorer",
	.Return         = "return",
	.Sort_By        = "sortby",
	.Limit          = "limit",
	.Params         = "params",
	.Dialect        = "dialect",
	.Verbatim       = "verbatim",
	.No_Stop_Words  = "nostopwords",
	.Language       = "language",
	.In_Order       = "inorder",
	.Slop           = "slop",
	.Timeout        = "timeout",
	.In_Keys        = "inkeys",
	.In_Fields      = "infields",
	.With_Payloads  = "withpayloads",
	.Filter         = "filter",
	.Geo_Filter     = "geofilter",
	.Summarize      = "summarize",
	.Highlight      = "highlight",
	.Expander       = "expander",
	.Explain_Score  = "explainscore",
	.Payload        = "payload",
	.Format         = "format",
}

SEARCH_DEFAULT_DIALECT :: 1

@(private = "file")
SEARCH_DEFAULT_COUNT :: 10

SEARCH_MAX_PAGE :: 1_000_000

SEARCH_OUT_OF_MEMORY :: "ERR out of memory"

SEARCH_MISSING_ARGUMENT :: "Expected an argument, but none provided"

SEARCH_INVALID_ARGUMENT :: "Could not convert argument to expected type"

SEARCH_ARGUMENT_BOUNDS :: "Value is outside acceptable bounds"

@(private = "file")
search_option :: proc "contextless" (token: []u8) -> Search_Option {
	for option in Search_Option {
		if eq_nocase(token, SEARCH_OPTION_NAMES[option]) {
			return option
		}
	}
	return .Unknown
}

search_option_text :: proc "contextless" (token: []u8) -> []u8 {
	for c, i in token {
		if c == 0 {
			return token[:i]
		}
	}
	return token
}

search_error_text :: proc(allocator: mem.Allocator, parts: ..string) -> string {
	n := 0
	for part in parts {
		if len(part) > max(int) - n {
			return SEARCH_OUT_OF_MEMORY
		}
		n += len(part)
	}
	buf, err := make([]u8, n, allocator)
	if err != nil || len(buf) != n {
		return SEARCH_OUT_OF_MEMORY
	}
	start := 0
	for part in parts {
		start += copy(buf[start:], part)
	}
	for &c in buf {
		if c == '\r' || c == '\n' {
			c = ' '
		}
	}
	return string(buf)
}

search_argument_error :: proc(name, message: string, allocator: mem.Allocator) -> string {
	return search_error_text(allocator, "SEARCH_PARSE_ARGS Bad arguments for ", name, ": ", message)
}

search_number :: proc "contextless" (arg: []u8) -> (i64, bool) {
	input := search_option_text(arg)
	if len(input) == 0 {
		return 0, true
	}
	at := 0
	for at < len(input) {
		c := input[at]
		if c != ' ' && (c < '\t' || c > '\r') {
			break
		}
		at += 1
	}
	if at == len(input) {
		return 0, false
	}
	negative := input[at] == '-'
	if negative || input[at] == '+' {
		at += 1
	}
	if at == len(input) {
		return 0, false
	}
	for at < len(input) - 1 && input[at] == '0' {
		at += 1
	}
	if input[at] < '0' || input[at] > '9' {
		return 0, false
	}
	n, ok := parse_i64(input[at:])
	if !ok || n == max(i64) {
		return 0, false
	}
	return -n if negative else n, true
}

search_counted_args :: proc(args: [][]u8, position: ^int, option: string, allocator: mem.Allocator) -> ([][]u8, string) {
	at := position^
	if at == len(args) {
		return nil, search_argument_error(option, SEARCH_MISSING_ARGUMENT, allocator)
	}
	count, ok := search_number(args[at])
	if !ok {
		return nil, search_argument_error(option, SEARCH_INVALID_ARGUMENT, allocator)
	}
	if count < 0 || count > i64(max(u32)) {
		return nil, search_argument_error(option, SEARCH_ARGUMENT_BOUNDS, allocator)
	}
	at += 1
	if count > i64(len(args) - at) {
		return nil, search_argument_error(option, SEARCH_MISSING_ARGUMENT, allocator)
	}
	position^ = at + int(count)
	return args[at:position^], ""
}

@(private = "file")
search_return_fields :: proc(tokens: [][]u8, allocator: mem.Allocator) -> ([]Search_Return_Field, string) {
	if len(tokens) == 0 {
		return nil, ""
	}
	fields, err := make([]Search_Return_Field, len(tokens), allocator)
	if err != nil || len(fields) != len(tokens) {
		return nil, SEARCH_OUT_OF_MEMORY
	}
	seen, map_err := make(map[string]bool, 0, allocator)
	if map_err != nil {
		return nil, SEARCH_OUT_OF_MEMORY
	}
	defer delete(seen)
	count := 0
	for i := 0; i < len(tokens); {
		identifier := string(search_option_text(tokens[i]))
		i += 1
		name := identifier
		if i < len(tokens) && eq_nocase(search_option_text(tokens[i]), "as") {
			if len(tokens) - i < 2 {
				return nil, "SEARCH_PARSE_ARGS RETURN path AS name - must be accompanied with NAME"
			}
			name = string(search_option_text(tokens[i+1]))
			i += 2
		}
		if seen[name] {
			continue
		}
		if map_insert(&seen, name, true) == nil {
			return nil, SEARCH_OUT_OF_MEMORY
		}
		fields[count] = {identifier = identifier, name = name}
		count += 1
	}
	return fields[:count], ""
}

search_params :: proc(pairs: [][]u8, allocator: mem.Allocator) -> ([]ftquery.Param, string) {
	if len(pairs) == 0 || len(pairs) % 2 != 0 {
		return nil, "SEARCH_ADD_ARGS Parameters must be specified in PARAM VALUE pairs"
	}
	params, err := make([]ftquery.Param, len(pairs) / 2, allocator)
	if err != nil || len(params) != len(pairs) / 2 {
		return nil, SEARCH_OUT_OF_MEMORY
	}
	seen, map_err := make(map[string]bool, 0, allocator)
	if map_err != nil {
		return nil, SEARCH_OUT_OF_MEMORY
	}
	defer delete(seen)
	for i := 0; i < len(pairs); i += 2 {
		name := string(search_option_text(pairs[i]))
		if seen[name] {
			return nil, search_error_text(allocator, "SEARCH_ADD_ARGS Duplicate parameter `", name, "`")
		}
		if map_insert(&seen, name, true) == nil {
			return nil, SEARCH_OUT_OF_MEMORY
		}
		params[i/2] = {name = name, value = string(pairs[i+1])}
	}
	return params, ""
}
