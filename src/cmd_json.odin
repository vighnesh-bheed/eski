package main

import "base:runtime"
import "jsondoc"

JSON_MODULE_NAME :: "ReJSON"
JSON_MODULE_VERSION :: 81000

@(private = "file")
json_workspace: jsondoc.Workspace

json_write :: proc "contextless" (op: jsondoc.Operation) -> bool {
	switch op {
	case .Set, .Merge, .Mset, .Arr_Append, .Arr_Insert, .Arr_Pop, .Arr_Trim, .Clear, .Del,
	     .Forget, .Num_Incr, .Num_Mult, .Num_Pow, .Str_Append, .Toggle:
		return true
	case .Unknown, .Arr_Index, .Arr_Len, .Debug_Help, .Debug_Memory, .Get, .Mget, .Obj_Keys,
	     .Obj_Len, .Resp, .Str_Len, .Type:
		return false
	}
	return false
}

@(private = "file")
json_args :: proc(args: [][]u8, allocator: runtime.Allocator) -> ([]string, bool) {
	out, err := make([]string, len(args), allocator)
	if err != nil {
		return nil, false
	}
	for arg, i in args {
		out[i] = string(arg)
	}
	return out, true
}

@(private = "file")
json_reply :: proc(c: ^Conn, reply: jsondoc.Reply) {
	switch reply.kind {
	case .Nil:
		reply_null(c)
	case .Status:
		reply_simple(c, reply.text)
	case .Error:
		reply_error(c, reply.text)
	case .String:
		reply_bulk_str(c, reply.text)
	case .Integer:
		reply_int(c, reply.integer)
	case .Double:
		buf: [64]u8
		number := jsondoc.resp_double(buf[:], reply.double)
		reply_double_text(c, transmute([]u8)number)
	case .Boolean:
		reply_bool(c, reply.boolean)
	case .Array, .Map:
		if reply.kind == .Map {
			reply_map(c, len(reply.items) / 2)
		} else {
			reply_array(c, len(reply.items))
		}
		for item in reply.items {
			json_reply(c, item)
		}
	}
}

@(private = "file")
json_mget :: proc(c: ^Conn, args: [][]u8, allocator: runtime.Allocator) {
	path := string(args[len(args) - 1])
	reply_array(c, len(args) - 1)
	view: Json_Record_View = ---
	for key in args[:len(args) - 1] {
		object := json_object_at(db_find_read(key))
		root := json_read_root(object, &view)
		json_reply(c, jsondoc.read_mget(root, path, allocator))
	}
}

@(private = "file")
Json_Mset_Key :: struct {
	key:    []u8,
	object: ^Json_Object,
	stored: bool,
	whole:  bool,
}

json_set_creates_only :: proc(argv: [][]u8) -> bool {
	if len(argv) < 5 || !eq_nocase(argv[0], "json.set") || (string(argv[2]) != "$" && string(argv[2]) != ".") {
		return false
	}
	args, ok := json_args(argv[4:], context.temp_allocator)
	if !ok {
		return false
	}
	condition, _, error := jsondoc.set_options(.Set, args, context.temp_allocator)
	return error.reply.kind != .Error && condition == .NX
}

aof_json_replayed_partial: bool

@(private = "file")
json_aof_effect :: proc(c: ^Conn, argv: [][]u8, out: jsondoc.Outcome) {
	if out.changed && out.reply.kind == .Error {
		if out.reply.text == jsondoc.OUT_OF_MEMORY {
			if aof.feed { store_fatal("out of memory applying an append-only JSON write") }
			return
		}
		if aof.loading {
			aof_json_replayed_partial = true
		}
	}
	aof_emit_explicit(c, argv, out.changed)
}
