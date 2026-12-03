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
