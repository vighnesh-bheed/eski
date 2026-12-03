package main

import ow "owner"

OWNERS_LIST_COUNT :: 10

owner_quota_default: i64
owner_partitions_max: i64

@(private = "file")
owner_table_ready: bool

@(private = "file")
owners_help_lines := [?]string {
	"OWNERS <subcommand> [<arg> [value] [opt] ...]. Subcommands are:",
	"FORGET <id>",
	"    Remove every key, element, context, cached token and slow log entry of an owner, close its",
	"    connections and drop its id.",
	"INFO <id>",
	"    Show the keys, elements, bytes, partitions, labels and quota of an owner.",
	"LIST <cursor> [COUNT <count>]",
	"    Iterate over the ids of the owners holding data.",
	"QUOTA <id> [LIMIT <bytes>]",
	"    Show or set the memory quota of an owner.",
	"HELP",
	"    Print this help.",
}

@(private = "file")
owners_valid_id :: proc(c: ^Conn, id: []u8) -> bool {
	if !ow.text_valid(id) {
		reply_error(c, ERR_OWNER_INVALID)
		return false
	}
	return true
}
