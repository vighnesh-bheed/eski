package main

import ow "owner"

OWNERS_LIST_COUNT :: 10

Owner_Entry :: struct {
	number:   ow.Owner,
	text:     string,
	keyspace: Keyspace_Owner,
}

owner_table: ow.Table(Owner_Entry)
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

owner_intern :: proc(text: []u8, c: ^Conn = nil) -> (^Owner_Entry, ow.Error) {
	if c != nil && c.label != nil {
		if recent := c.label.memos.owner; recent != nil && recent.text == string(text) {
			return recent, .None
		}
	}
	if !owner_table_ready {
		ow.table_init(&owner_table)
		owner_table_ready = true
	}
	e, err := ow.table_intern(&owner_table, text)
	if err == .None && c != nil && c.label != nil && c.fd >= 0 && int(c.fd) < len(srv.conns) && srv.conns[c.fd] == c {
		c.label.memos.owner = e
	}
	return e, err
}

owner_lookup :: proc(text: []u8) -> ^Owner_Entry {
	if !owner_table_ready {
		return nil
	}
	return ow.table_lookup(&owner_table, text)
}

owner_entry :: proc(o: ow.Owner) -> ^Owner_Entry {
	if !owner_table_ready {
		return nil
	}
	return ow.table_find(&owner_table, o)
}

owner_text :: proc(o: ow.Owner) -> (string, bool) {
	if e := owner_entry(o); e != nil {
		return e.text, true
	}
	return "", false
}

owner_drop :: proc(o: ow.Owner) -> bool {
	e := owner_entry(o)
	if e == nil {
		return false
	}
	for c in srv.conns {
		if c != nil && c.label != nil && c.label.memos.owner == e {
			c.label.memos.owner = nil
		}
	}
	return ow.table_drop(&owner_table, o)
}

owner_count :: proc() -> int {
	if !owner_table_ready {
		return 0
	}
	return ow.table_count(&owner_table)
}

owner_reply_text :: proc(c: ^Conn, o: ow.Owner) {
	if text, known := owner_text(o); known {
		reply_bulk_str(c, text)
	} else {
		reply_null(c)
	}
}

owner_reply_pin :: proc(c: ^Conn, o: ow.Owner) {
	switch {
	case o == ow.SHARED:
		reply_bulk_str(c, "SHARED")
	case o == ow.EVERY:
		reply_bulk_str(c, "EVERY")
	case:
		b := make([dynamic]u8, context.temp_allocator)
		sb_str(&b, "OWNER ")
		text, _ := owner_text(o)
		sb_str(&b, text)
		reply_bulk(c, b[:])
	}
}

owners_enabled :: proc() {
	for c in srv.conns {
		if c == nil || !access_holds_push(c) {
			continue
		}
		a := access_conn(c)
		if !a.owner_pinned {
			a.owner_pinned = true
			a.pin_owner = ow.SHARED
		}
	}
}

@(private = "file")
owner_holds :: proc(c: ^Conn, o: ow.Owner) -> bool {
	a := c.label
	if a == nil {
		return false
	}
	if a.owner_pinned && a.pin_owner == o {
		return true
	}
	if (.Multi in c.txf || c.blocked != .None) && a.owner == o {
		return true
	}
	if compute_owner_pending(c, o) {
		return true
	}
	if a.watching && a.watched_owner == o {
		return true
	}
	if c.tx != nil {
		for w in c.tx.watched {
			if w.owner == o {
				return true
			}
		}
	}
	return false
}

@(private = "file")
owners_close :: proc(self: ^Conn, o: ow.Owner) -> int {
	n := 0
	for c in srv.conns {
		if c == nil || !owner_holds(c, o) {
			continue
		}
		n += 1
		c.close_after = true
		compute_conn_closed(c)
		block_conn_closed(c)
		if c != self && !acl_is_doomed(c) {
			append(&acl_doomed, c)
		}
	}
	return n
}

@(private = "file")
owners_valid_id :: proc(c: ^Conn, id: []u8) -> bool {
	if !ow.text_valid(id) {
		reply_error(c, ERR_OWNER_INVALID)
		return false
	}
	return true
}
