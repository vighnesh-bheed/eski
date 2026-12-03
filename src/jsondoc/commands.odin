package jsondoc

import "core:mem"

Operation :: enum {
	Unknown,
	Get, Type, Resp, Debug_Memory, Debug_Help,
	Str_Len, Str_Append,
	Arr_Len, Arr_Append, Arr_Insert, Arr_Index, Arr_Pop, Arr_Trim,
	Obj_Len, Obj_Keys,
	Num_Incr, Num_Mult, Num_Pow,
	Toggle, Clear, Del, Forget,
	Set, Merge, Mset, Mget,
}

name_operation :: proc(name: string) -> Operation {
	if ascii_equal(name, "JSON.GET") { return .Get }
	if ascii_equal(name, "JSON.TYPE") { return .Type }
	if ascii_equal(name, "JSON.RESP") { return .Resp }
	if ascii_equal(name, "JSON.DEBUG") { return .Debug_Memory }
	if ascii_equal(name, "JSON.STRLEN") { return .Str_Len }
	if ascii_equal(name, "JSON.STRAPPEND") { return .Str_Append }
	if ascii_equal(name, "JSON.ARRLEN") { return .Arr_Len }
	if ascii_equal(name, "JSON.ARRAPPEND") { return .Arr_Append }
	if ascii_equal(name, "JSON.ARRINSERT") { return .Arr_Insert }
	if ascii_equal(name, "JSON.ARRINDEX") { return .Arr_Index }
	if ascii_equal(name, "JSON.ARRPOP") { return .Arr_Pop }
	if ascii_equal(name, "JSON.ARRTRIM") { return .Arr_Trim }
	if ascii_equal(name, "JSON.OBJLEN") { return .Obj_Len }
	if ascii_equal(name, "JSON.OBJKEYS") { return .Obj_Keys }
	if ascii_equal(name, "JSON.NUMINCRBY") { return .Num_Incr }
	if ascii_equal(name, "JSON.NUMMULTBY") { return .Num_Mult }
	if ascii_equal(name, "JSON.NUMPOWBY") { return .Num_Pow }
	if ascii_equal(name, "JSON.TOGGLE") { return .Toggle }
	if ascii_equal(name, "JSON.CLEAR") { return .Clear }
	if ascii_equal(name, "JSON.DEL") { return .Del }
	if ascii_equal(name, "JSON.FORGET") { return .Forget }
	if ascii_equal(name, "JSON.SET") { return .Set }
	if ascii_equal(name, "JSON.MERGE") { return .Merge }
	if ascii_equal(name, "JSON.MSET") { return .Mset }
	if ascii_equal(name, "JSON.MGET") { return .Mget }
	return .Unknown
}

ascii_equal :: proc(a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] == b[i] {
			continue
		}
		if a[i] < 'a' || a[i] > 'z' || a[i] - ('a'-'A') != b[i] {
			return false
		}
	}
	return true
}

operation_name :: proc(op: Operation) -> string {
	switch op {
	case .Unknown: return "json.unknown"
	case .Get: return "json.get"
	case .Type: return "json.type"
	case .Resp: return "json.resp"
	case .Debug_Memory, .Debug_Help: return "json.debug"
	case .Str_Len: return "json.strlen"
	case .Str_Append: return "json.strappend"
	case .Arr_Len: return "json.arrlen"
	case .Arr_Append: return "json.arrappend"
	case .Arr_Insert: return "json.arrinsert"
	case .Arr_Index: return "json.arrindex"
	case .Arr_Pop: return "json.arrpop"
	case .Arr_Trim: return "json.arrtrim"
	case .Obj_Len: return "json.objlen"
	case .Obj_Keys: return "json.objkeys"
	case .Num_Incr: return "json.numincrby"
	case .Num_Mult: return "json.nummultby"
	case .Num_Pow: return "json.numpowby"
	case .Toggle: return "json.toggle"
	case .Clear: return "json.clear"
	case .Del: return "json.del"
	case .Forget: return "json.forget"
	case .Set: return "json.set"
	case .Merge: return "json.merge"
	case .Mset: return "json.mset"
	case .Mget: return "json.mget"
	}
	return ""
}

arity_error :: proc(op: Operation, allocator: mem.Allocator) -> Outcome {
	b: Buffer
	buffer_init(&b, allocator)
	defer delete(b.bytes)
	buffer_add(&b, "ERR wrong number of arguments for '")
	buffer_add(&b, operation_name(op))
	buffer_add(&b, "' command")
	if b.error != "" {
		return type_error(b.error)
	}
	text, ok := copy_text(string(b.bytes[:]), allocator)
	return type_error(text if ok else OUT_OF_MEMORY)
}

integer_argument :: proc(s: string) -> (i64, bool) {
	if len(s) == 0 {
		return 0, false
	}
	negative := s[0] == '-'
	start := int(s[0] == '+' || negative)
	if start == len(s) {
		return 0, false
	}
	magnitude, fits := unsigned_decimal(s[start:])
	if !fits || magnitude > u64(max(i64))+u64(negative) {
		return 0, false
	}
	if negative && magnitude != 0 {
		return -i64(magnitude-1)-1, true
	}
	return i64(magnitude), true
}

wrong_key_type :: "Existing key has wrong Redis type"
syntax_error :: "ERR syntax error"
parse_integer_error :: "Couldn't parse as integer"

Request :: struct {
	op: Operation,
	path: Path,
	values: []^Value,
	argument: ^Value,
	index, stop: i64,
	protocol: int,
}

Set_Request :: struct {
	path: Path,
	value: ^Value,
	condition: Condition,
}

set_options :: proc(op: Operation, args: []string, allocator: mem.Allocator) -> (condition: Condition, narrow: Float_Format, error: Outcome) {
	for i := 0; i < len(args); i += 1 {
		token := args[i]
		switch {
		case op == .Set && (ascii_equal(token, "NX") || ascii_equal(token, "XX")):
			if condition != .None {
				return {}, {}, type_error(syntax_error)
			}
			condition = .NX if ascii_equal(token, "NX") else .XX
		case ascii_equal(token, "FORMAT"):
			i += 1
			if i == len(args) {
				return {}, {}, arity_error(op, allocator)
			}
			switch args[i] {
			case "JSON", "STRING":
			case "BSON":
				return {}, {}, type_error("malformed value: \"document length incorrect\"")
			case:
				return {}, {}, type_error("ERR wrong format")
			}
		case op == .Set && ascii_equal(token, "FPHA"):
			i += 1
			if i == len(args) {
				return {}, {}, arity_error(op, allocator)
			}
			switch {
			case ascii_equal(args[i], "FP16"): narrow = .FP16
			case ascii_equal(args[i], "BF16"): narrow = .BF16
			case ascii_equal(args[i], "FP32"): narrow = .FP32
			case ascii_equal(args[i], "FP64"): narrow = .FP64
			case: return {}, {}, type_error("ERR invalid FPHA type")
			}
		case:
			return {}, {}, type_error(syntax_error)
		}
	}
	return condition, narrow, {}
}

prepare_set :: proc(root: ^Value, op: Operation, args: []string, allocator: mem.Allocator) -> (Set_Request, Outcome) {
	if len(args) < 2 {
		return {}, arity_error(op, allocator)
	}
	condition, narrow, error := set_options(op, args[2:], allocator)
	if error.reply.kind == .Error {
		return {}, error
	}
	path_string := args[0]
	if root == nil && condition == .XX {
		return {}, {}
	}
	if root == nil && path_string != "." && path_string != "$" {
		return {}, type_error(ROOT_REQUIRED)
	}
	path, path_err := compile_path(path_string, allocator)
	if path_err != {} {
		return {}, type_error(path_error_text(path_err, allocator))
	}
	if error := validate_set(root, path); error != "" {
		return {}, type_error(error)
	}
	value, parse_error := parse_with_float_format(args[1], narrow, allocator)
	if parse_error != {} {
		return {}, type_error(format_parse_error(parse_error, false, allocator))
	}
	return {path, value, condition}, {}
}
