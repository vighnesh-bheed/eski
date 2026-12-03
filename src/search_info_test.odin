package main

import "core:strings"

@(private = "file")
ft_info_twin_total :: proc(reply: string) -> string {
	key :: "+total_index_memory_sz_mb\r\n"
	at := strings.index(reply, key)
	if at < 0 {
		return ""
	}
	rest := reply[at + len(key):]
	head := strings.index(rest, "\r\n")
	if head < 0 {
		return ""
	}
	rest = rest[head + 2:]
	tail := strings.index(rest, "\r\n")
	if tail < 0 {
		return ""
	}
	return rest[:tail]
}
