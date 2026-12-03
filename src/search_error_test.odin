package main

import "core:strings"

@(private = "file")
error_run :: proc(c: ^Conn, args: []string) -> string {
	cmd := lookup_command(transmute([]u8)args[0])
	if cmd == nil {
		return "-no such command\r\n"
	}
	db_cur = c.db
	return strings.clone(set_test_call(c, cmd.handler, args), context.temp_allocator)
}
