package main

import "core:c/libc"
import fi "ftindex"
import ht "hashtype"
import lp "listpack"
import "retrieve"
import "text"
import zt "zsettype"

@(private = "file")
search_reply_clean_error :: proc(s: string) -> string {
	buf := make([]u8, len(s), context.temp_allocator)
	for c, i in transmute([]u8)s {
		buf[i] = ' ' if c == '\r' || c == '\n' else c
	}
	return string(buf)
}

search_row_sort_value :: proc(row: ^Search_Row, spec: Search_Sort, now: u64, source: ^Search_Json_Source) -> Search_Sort_Value {
	switch spec.kind {
	case .Score:
		return {true, row.score, ""}
	case .Id:
		return {}
	case .Distance:
		if value, found := search_row_distance(row, spec.field); found {
			return {true, value, ""}
		}
	case .Numeric, .Text:
		if spec.on_json {
			if value, ok := search_json_source_sort_value(search_row_json(row), source, spec.kind == .Numeric); ok {
				if spec.kind == .Numeric {
					return {true, value.(f64), ""}
				}
				return {true, 0, value.(string)}
			}
			return {}
		}
		if spec.kind == .Numeric && source != nil && source.numbers != nil {
			if value, held := search_number_column_value(source.numbers, row.id); held {
				return {true, value, ""}
			}
		}
		h := search_row_hash(row)
		if h == nil {
			return {}
		}
		field, state := ht.get(h, transmute([]u8)spec.field, now, false)
		if .Live not_in state {
			return {}
		}
		if spec.kind == .Numeric {
			v, ok := search_hash_number(field)
			return {ok, v, ""}
		}
		numeric: [lp.DECIMAL_BUFFER_BYTES]u8
		bytes := ht.value_bytes(field, &numeric)
		if spec.fold_text {
			folded := make([dynamic]u8, 0, len(bytes), context.temp_allocator)
			text.fold(bytes, nil, &folded)
			return {true, 0, string(folded[:])}
		}
		if field.is_int {
			owned := make([]u8, len(bytes), context.temp_allocator)
			copy(owned, bytes)
			return {true, 0, string(owned)}
		}
		return {true, 0, string(bytes)}
	}
	return {}
}

search_row_before :: proc(a, b: Search_Row, ctx: rawptr) -> bool {
	sort := (^Search_Sort)(ctx)
	left, right := a.sort, b.sort
	if left.present != right.present {
		return left.present
	}
	if left.present {
		if sort.kind == .Text {
			if left.text != right.text {
				return left.text > right.text if sort.desc else left.text < right.text
			}
		} else {
			x, y := left.number, right.number
			if (x != x) != (y != y) {
				return x == x
			}
			if x == x && x != y {
				return x > y if sort.desc || sort.kind == .Score else x < y
			}
		}
	}
	if sort.scoped {
		return a.key < b.key
	}
	return a.id > b.id if sort.desc else a.id < b.id
}

search_row_distance :: proc(row: ^Search_Row, name: string) -> (f64, bool) {
	for distance in row.values {
		if distance.name == name {
			return distance.value, true
		}
	}
	return 0, false
}

@(private = "file")
search_reply_sort_key :: proc(c: ^Conn, row: ^Search_Row, sort: Search_Sort_Kind) {
	if !row.sort.present || sort == .Id || sort == .Score {
		reply_null(c)
		return
	}
	if sort == .Text {
		val := make([]u8, len(row.sort.text) + 1, context.temp_allocator)
		val[0] = '$'
		copy(val[1:], transmute([]u8)row.sort.text)
		reply_bulk(c, val)
		return
	}
	buf: [48]u8
	buf[0] = '#'
	n := zt.format_g17(buf[1:], row.sort.number)
	reply_bulk(c, buf[:1 + n])
}

@(private = "file")
Search_Reply_Field :: struct {
	name, source: string,
	value:    ht.Value,
	distance: Maybe(f64),
	numeric:  bool,
}

@(private = "file")
search_reply_hash_number :: proc(c: ^Conn, value: ht.Value) {
	buf: [lp.DECIMAL_BUFFER_BYTES]u8
	raw := string(ht.value_bytes(value, &buf))
	if number, ok := fi.number_parse(raw); ok {
		reply_bulk_str(c, ft_number_text(number))
	} else {
		reply_hash_value(c, value)
	}
}

@(private = "file")
search_reply_distance :: proc(c: ^Conn, distance: f64) {
	buf: [48]u8
	n := int(libc.snprintf(raw_data(buf[:]), len(buf), "%.12g", distance))
	reply_bulk(c, buf[:clamp(n, 0, len(buf) - 1)])
}

search_reply_explanation :: proc(c: ^Conn, detail: ^retrieve.Explanation) {
	if len(detail.children) == 0 {
		search_reply_string(c, detail.text)
		return
	}
	reply_array(c, 2)
	search_reply_string(c, detail.text)
	reply_array(c, len(detail.children))
	for &child in detail.children {
		search_reply_explanation(c, &child)
	}
}

search_reply_score :: proc(c: ^Conn, score: f64, detail: ^retrieve.Explanation, explain: bool) {
	if explain {
		reply_array(c, 2)
	}
	reply_double(c, score)
	if explain {
		search_reply_explanation(c, detail)
	}
}

search_expand_error :: proc(c: ^Conn, dialect: int, on_json: bool) -> string {
	if dialect < 3 {
		return "SEARCH_LIMIT_OVER EXPAND format requires dialect 3 or greater"
	}
	if c.resp < RESP3 {
		return "SEARCH_VALUE_BAD EXPAND format is only supported with RESP3"
	}
	if !on_json {
		return "SEARCH_VALUE_BAD EXPAND format is only supported with JSON"
	}
	return ""
}
