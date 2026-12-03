package main

import "core:strings"
import ht "hashtype"
import lp "listpack"

FT_Row :: struct {
	doc: Search_Row,
	cells: [dynamic]FT_Cell,
	order: int,
}

FT_Column :: struct {
	source: string,
	numeric, fold: bool,
	ordinal: int,
}

FT_SORT_DEFAULT_MAX :: 10

FT_Pipeline_Result :: struct {
	rows: []FT_Row,
	total: int,
	skipped: int,
	buffered, loaded, streamed: bool,
	warn, expand: bool,
}

ft_hash_value :: proc(value: ht.Value) -> string {
	buf: [lp.DECIMAL_BUFFER_BYTES]u8
	bytes := ht.value_bytes(value, &buf)
	if value.is_int {
		return strings.clone(string(bytes), context.temp_allocator)
	}
	return string(bytes)
}

FT_MEMO_SLOTS :: 64

FT_MEMO_SHIFT :: 6

FT_FOLD_MEMO_BYTES :: 48

FT_Fold_Memo :: struct {
	raw, folded: [FT_MEMO_SLOTS]string,
}

FT_Group_Memo :: struct {
	text:  string,
	group: int,
}

ft_load_reads_documents :: proc(step: ^FT_Pipeline_Step, known: map[string]bool) -> bool {
	if step.all {
		return true
	}
	for field in step.fields {
		if field.name != field.identifier || !known[field.identifier] {
			return true
		}
	}
	return false
}

FT_Property_Use :: enum {
	Expression,
	Group,
	Reducer,
	Sort,
}

FT_Group :: struct {
	cells: [dynamic]FT_Cell,
	reductions: []FT_Reduction,
}

ft_reply_value :: proc(c: ^Conn, value: FT_Value) {
	switch v in value {
	case i64:
		reply_int(c, v)
		return
	case FT_Json_Double:
		reply_double(c, f64(v))
		return
	case string:
		reply_bulk_str(c, v)
		return
	case f64:
		reply_bulk_str(c, ft_value_string(v))
		return
	case []FT_Value:
		reply_array(c, len(v))
		for item in v { ft_reply_value(c, item) }
		return
	case FT_Object:
		ft_reply_cells(c, cast([]FT_Cell)v)
		return
	}
	reply_null(c)
}

ft_reply_cells :: proc(c: ^Conn, cells: []FT_Cell) {
	reply_map(c, len(cells))
	for cell in cells {
		reply_bulk_str(c, cell.name)
		ft_reply_value(c, cell.value)
	}
}

ft_reply_aggregate :: proc(c: ^Conn, rows: []FT_Row, total: int, warn: bool, expand := false) {
	if c.resp >= RESP3 {
		reply_map(c, 5)
		reply_simple(c, "attributes")
		reply_array(c, 0)
		reply_simple(c, "format")
		reply_simple(c, "EXPAND" if expand else "STRING")
		reply_simple(c, "results")
		reply_array(c, len(rows))
	} else {
		reply_array(c, len(rows) + 1)
		reply_int(c, i64(total))
	}
	for &row in rows {
		if c.resp >= RESP3 {
			reply_map(c, 2)
			reply_simple(c, "extra_attributes")
		}
		ft_reply_cells(c, row.cells[:])
		if c.resp >= RESP3 {
			reply_simple(c, "values")
			reply_array(c, 0)
		}
	}
	if c.resp >= RESP3 {
		reply_simple(c, "total_results")
		reply_int(c, i64(total))
		reply_simple(c, "warning")
		ft_reply_warnings(c, warn)
	}
}

ft_reply_warnings :: proc(c: ^Conn, warn: bool) {
	reply_array(c, int(warn))
	if warn {
		reply_simple(c, "Max prefix expansions limit was reached")
	}
}
