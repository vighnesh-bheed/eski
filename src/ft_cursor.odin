package main

import "core:strings"
import ow "owner"
import vt "vsettype"

FT_CURSOR_CAPACITY :: 128
ft_cursor_full :: proc() -> string {
	return ft_error("SEARCH_LIMIT_OVER INDEX_CURSOR_LIMIT of ", ft_int_text(ft_config_numbers[.Cursor_Limit]), " has been reached for an index")
}

FT_Cursor_Owner :: struct {
	scope: ow.Scope,
	user: ^Acl_User,
}

FT_Cursor_Source :: struct {
	scope: ow.Scope,
	key: string,
	fields: int,
	due, key_due: u64,
}

FT_Cursor_Bucket :: struct {
	items: map[i64]^FT_Cursor,
}

FT_Cursor :: struct {
	index: ^Search_Index,
	owner: FT_Cursor_Owner,
	id: i64,
	prev, next: ^FT_Cursor,
	rows: []FT_Row,
	at: int,
	total: int,
	count: int,
	idle_ms: i64,
	deadline: u64,
	warn, buffered, first, expand: bool,
	sources: []FT_Cursor_Source,
	depends: [dynamic]ow.Scope,
}

ft_cursors: ^FT_Cursor
ft_cursor_reap_next: ^FT_Cursor
ft_cursor_count: int

ft_cursor_owner :: proc(c: ^Conn, reader: ow.Scope) -> FT_Cursor_Owner {
	return {reader, c.user}
}

ft_cursor_clone_value :: proc(src: FT_Value) -> FT_Value {
	a := vt.ledger_allocator(&search_memory)
	switch value in src {
	case f64:
		return value
	case i64:
		return value
	case FT_Json_Double:
		return value
	case string:
		return strings.clone(value, a)
	case []FT_Value:
		copy := make([]FT_Value, len(value), a)
		for item, i in value {
			copy[i] = ft_cursor_clone_value(item)
		}
		return copy
	case FT_Object:
		copy := make([]FT_Cell, len(value), a)
		for item, i in value {
			copy[i] = {strings.clone(item.name, a), ft_cursor_clone_value(item.value)}
		}
		return FT_Object(copy)
	}
	return nil
}

ft_cursor_free_value :: proc(value: FT_Value) {
	a := vt.ledger_allocator(&search_memory)
	switch item in value {
	case f64, i64, FT_Json_Double:
	case string:
		delete(item, a)
	case []FT_Value:
		for val in item {
			ft_cursor_free_value(val)
		}
		delete(item, a)
	case FT_Object:
		ft_cursor_free_cells(cast([]FT_Cell)item)
		delete(cast([]FT_Cell)item, a)
	}
}

ft_cursor_free_cells :: proc(cells: []FT_Cell) {
	a := vt.ledger_allocator(&search_memory)
	for cell in cells {
		delete(cell.name, a)
		ft_cursor_free_value(cell.value)
	}
}

ft_cursor_refresh :: proc(cursor: ^FT_Cursor) {
	cursor.deadline = mono_posix_ns() + u64(cursor.idle_ms) * 1_000_000
}

ft_cursor_expired :: proc(cursor: ^FT_Cursor, now: u64) -> bool {
	return now >= cursor.deadline
}

ft_cursor_delete :: proc(cursor: ^FT_Cursor) {
	a := vt.ledger_allocator(&search_memory)
	if ft_cursor_reap_next == cursor {
		ft_cursor_reap_next = cursor.next
	}
	if cursor.prev != nil {
		cursor.prev.next = cursor.next
	} else {
		ft_cursors = cursor.next
	}
	if cursor.next != nil {
		cursor.next.prev = cursor.prev
	}
	index := cursor.index
	bucket := index.cursors[cursor.owner]
	delete_key(&bucket.items, cursor.id)
	if len(bucket.items) == 0 {
		delete(bucket.items)
		free(bucket, a)
		delete_key(&index.cursors, cursor.owner)
		if len(index.cursors) == 0 {
			delete(index.cursors)
			index.cursors = nil
		}
	}
	for &row in cursor.rows[cursor.at:] {
		ft_cursor_free_cells(row.cells[:])
		delete(row.cells)
	}
	delete(cursor.rows, a)
	for source in cursor.sources {
		delete(source.key, a)
	}
	delete(cursor.sources, a)
	delete(cursor.depends)
	free(cursor, a)
	ft_cursor_count -= 1
}

ft_cursor_remove_index :: proc(index: ^Search_Index) {
	if len(index.cursors) == 0 {
		return
	}
	for cursor := ft_cursors; cursor != nil; {
		next := cursor.next
		if cursor.index == index {
			ft_cursor_delete(cursor)
		}
		cursor = next
	}
}

ft_cursor_remove_scope :: proc(index: ^Search_Index, scope: ow.Scope) {
	if len(index.cursors) == 0 {
		return
	}
	for cursor := ft_cursors; cursor != nil; {
		next := cursor.next
		if cursor.index == index {
			touched := cursor.owner.scope == scope
			for dependency in cursor.depends {
				touched = touched || dependency == scope
			}
			if touched {
				ft_cursor_delete(cursor)
			}
		}
		cursor = next
	}
}

ft_cursor_forget_owner :: proc(owner: ow.Owner) {
	for cursor := ft_cursors; cursor != nil; {
		next := cursor.next
		touched := cursor.owner.scope.owner == owner
		for dependency in cursor.depends {
			touched = touched || dependency.owner == owner
		}
		if touched {
			ft_cursor_delete(cursor)
		}
		cursor = next
	}
}

ft_cursor_remove_user :: proc(user: ^Acl_User) {
	for cursor := ft_cursors; cursor != nil; {
		next := cursor.next
		if cursor.owner.user == user {
			ft_cursor_delete(cursor)
		}
		cursor = next
	}
}

ft_cursor_count_for_index :: proc(index: ^Search_Index) -> int {
	total := 0
	for _, bucket in index.cursors {
		total += len(bucket.items)
	}
	return total
}

ft_cursor_collect :: proc(index: ^Search_Index, owner: FT_Cursor_Owner) -> int {
	bucket := index.cursors[owner]
	if bucket == nil {
		return 0
	}
	expired := make([dynamic]^FT_Cursor, context.temp_allocator)
	now := mono_posix_ns()
	for _, cursor in bucket.items {
		if ft_cursor_expired(cursor, now) {
			append(&expired, cursor)
		}
	}
	for cursor in expired {
		ft_cursor_delete(cursor)
	}
	return len(expired)
}
