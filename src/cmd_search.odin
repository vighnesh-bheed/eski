package main

import "core:fmt"

SEARCH_MODULE_NAME :: "search"
SEARCH_MODULE_VERSION :: 81001
ERR_SEARCH_EXISTS :: "SEARCH_INDEX_EXISTS Index already exists"
ERR_SEARCH_DB :: "Cannot create index on db != 0"
ERR_SEARCH_UNKNOWN :: "SEARCH_ARG_UNRECOGNIZED Unknown argument"
ERR_SEARCH_UNBUILDABLE :: "SEARCH_QUERY_BAD Invalid index schema"
ERR_SEARCH_PERMISSIONS :: "NOPERM User does not have the required permissions to query the index"

search_reply_missing :: proc(c: ^Conn, name: string) {
	reply_error(c, fmt.tprintf("SEARCH_INDEX_NOT_FOUND Index not found: %s", name))
}

search_reply_string :: proc(c: ^Conn, value: string) {
	for ch in transmute([]u8)value {
		if ch == '\r' || ch == '\n' || ch == 0 {
			reply_bulk_str(c, value)
			return
		}
	}
	reply_simple(c, value)
}
