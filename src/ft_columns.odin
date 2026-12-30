package main

import "base:intrinsics"
import fi "ftindex"
import "numindex"

FT_NUMBER_COLUMN_SHARE :: 32

FT_NUMBER_COLUMN_SPAN :: 256

FT_NUMBER_COLUMN_SLACK :: 4096

FT_CELL_SLAB_WIDTH :: 8

FT_READ_AHEAD :: 4

FT_Number_Column :: struct {
	tried, usable: bool,
	base:    u32,
	members: []u64,
	ranks:   []u32,
	values:  []f64,
	states:  []u8,
}

ft_number_column :: proc(cols: ^FT_Columns, rows: []FT_Row, col: FT_Column) -> ^FT_Number_Column {
	if labels_on || cols == nil || len(cols.parts) != 1 || cols.grouped || cols.on_json || !col.numeric || col.ordinal <= 0 || col.source == "__key" || search_order_whole() {
		return nil
	}
	data := cols.parts[0]
	fields := data.definition.fields
	if col.ordinal > len(fields) || col.ordinal > len(data.slots) {
		return nil
	}
	field := &fields[col.ordinal - 1]
	if field.kind != .Numeric || field.source != col.source {
		return nil
	}
	if cols.numbers == nil {
		cols.numbers = make([]FT_Number_Column, len(data.slots), context.temp_allocator)
	}
	column := &cols.numbers[col.ordinal - 1]
	if !column.tried {
		column.tried = true
		ft_number_column_build(column, data.slots[col.ordinal - 1].numbers, rows)
	}
	return column if column.usable else nil
}

@(private = "file")
ft_number_column_build :: proc(column: ^FT_Number_Column, numbers: ^numindex.Index, rows: []FT_Row) {
	if numbers == nil || len(rows) == 0 {
		return
	}
	count := numindex.count(numbers)
	if count == 0 || count / FT_NUMBER_COLUMN_SHARE > len(rows) {
		return
	}
	lo, hi := max(u32), u32(0)
	for &row in rows {
		lo = min(lo, row.doc.id)
		hi = max(hi, row.doc.id)
	}
	span := int(hi - lo) + 1
	if span > FT_NUMBER_COLUMN_SPAN * len(rows) + FT_NUMBER_COLUMN_SLACK {
		return
	}
	a := context.temp_allocator
	words := (span + 63) / 64
	column.members = make([]u64, words, a)
	for &row in rows {
		off := row.doc.id - lo
		column.members[off >> 6] |= u64(1) << (off & 63)
	}
	column.ranks = make([]u32, words, a)
	total := 0
	for word, at in column.members {
		column.ranks[at] = u32(total)
		total += int(intrinsics.count_ones(word))
	}
	column.values = make([]f64, total, a)
	column.states = make([]u8, total, a)
	column.base = lo
	visited := numindex.column_fill(numbers, lo, column.members, column.ranks, column.values, column.states)
	search_work_note(.Entries, visited)
	column.usable = true
}

ft_number_column_value :: #force_inline proc "contextless" (column: ^FT_Number_Column, id: u32) -> (value: f64, found: bool) #no_bounds_check {
	off := u64(id) - u64(column.base)
	at := off >> 6
	if at >= u64(len(column.members)) {
		return 0, false
	}
	word := column.members[at]
	bit := u64(1) << (off & 63)
	if word & bit == 0 {
		return 0, false
	}
	rank := int(column.ranks[at]) + int(intrinsics.count_ones(word & (bit - 1)))
	if column.states[rank] != numindex.COLUMN_SINGLE {
		return 0, false
	}
	value = column.values[rank]
	return value, value != 0
}

FT_Stored_State :: enum u8 {
	Unknown,
	Absent,
	Held,
}

ft_stored_column :: proc(data: ^fi.Index, col: FT_Column) -> ^fi.Sorted_Column {
	if data == nil || data.sorted == nil || col.ordinal <= 0 || col.ordinal > len(data.definition.fields) || col.source == "__key" {
		return nil
	}
	field := &data.definition.fields[col.ordinal - 1]
	if field.source != col.source || (field.kind == .Numeric) != col.numeric {
		return nil
	}
	return fi.sorted_column(data, col.ordinal - 1)
}

ft_stored_columns :: proc(cols: ^FT_Columns, col: FT_Column) -> []^fi.Sorted_Column {
	if cols == nil || cols.grouped || cols.on_json || search_order_whole() {
		return nil
	}
	columns: []^fi.Sorted_Column
	for data, i in cols.parts {
		stored := ft_stored_column(data, col)
		if stored == nil {
			continue
		}
		if columns == nil {
			columns = make([]^fi.Sorted_Column, len(cols.parts), context.temp_allocator)
		}
		columns[i] = stored
	}
	return columns
}

ft_stored_at :: #force_inline proc "contextless" (columns: []^fi.Sorted_Column, part: u32) -> ^fi.Sorted_Column #no_bounds_check {
	return columns[part] if int(part) < len(columns) else nil
}

ft_stored_value :: #force_inline proc "contextless" (column: ^fi.Sorted_Column, id: u32, fold: bool) -> (value: FT_Value, state: FT_Stored_State) {
	if column.kind == .Number {
		bits := fi.sorted_number(column, id)
		if bits == fi.SORTED_NUMBER_UNKNOWN {
			return nil, .Unknown
		}
		if bits == fi.SORTED_NUMBER_ABSENT {
			return nil, .Absent
		}
		return transmute(f64)bits, .Held
	}
	held := fi.sorted_text(column, id)
	if held == fi.SORTED_UNKNOWN {
		return nil, .Unknown
	}
	if held == fi.SORTED_ABSENT {
		return nil, .Absent
	}
	entry := fi.sorted_entry(column, held)
	return entry.folded if fold else entry.raw, .Held
}

ft_value_same :: proc(left, right: FT_Value) -> bool {
	if left == nil || right == nil {
		return left == nil && right == nil
	}
	#partial switch held in left {
	case f64:
		other, numeric := right.(f64)
		return numeric && transmute(u64)other == transmute(u64)held
	case string:
		other, worded := right.(string)
		return worded && other == held
	}
	return false
}

ft_stored_audit :: proc(row: ^FT_Row, col: FT_Column, now: u64, value: FT_Value, state: FT_Stored_State) {
	when SEARCH_LIVENESS_AUDIT {
		if state != .Held {
			return
		}
		if !ft_value_same(value, ft_load_value(row, col, now)) {
			store_fatal("search store audit: a value held by the index differs from the stored document")
		}
	}
}

ft_pipeline_cells :: proc(pipeline: ^FT_Pipeline, extra: int) -> int {
	n := extra + int(pipeline.add_scores)
	count: for &step in pipeline.steps {
		switch step.kind {
		case .Load:
			n += len(step.fields)
			if step.all {
				n += FT_CELL_SLAB_WIDTH
			}
		case .Apply:
			n += 2
		case .Filter:
			n += 1
		case .Sort:
			n += len(step.order)
		case .Group:
			n += len(step.fields)
			for &reducer in step.reducers {
				n += 1 + len(reducer.order) + len(reducer.fields)
			}
			break count
		case .Limit:
		}
	}
	return min(n, FT_CELL_SLAB_WIDTH)
}

ft_documents_ahead :: proc "contextless" () -> bool {
	return !labels_on && !search_order_whole() && len(dbs) != 0
}

ft_document_ahead :: #force_inline proc(rows: []FT_Row, at: int) {
	db := &dbs[0]
	if far := at + 3 * FT_READ_AHEAD; far < len(rows) && !rows[far].doc.resolved {
		hash := hash_bytes(transmute([]u8)rows[far].doc.key)
		table_prefetch_home(&db.t[0], hash, false)
		if db.rehash_idx >= 0 {
			table_prefetch_home(&db.t[1], hash, false)
		}
	}
	if mid := at + 2 * FT_READ_AHEAD; mid < len(rows) {
		intrinsics.prefetch_read_data(search_row_resolve(&rows[mid].doc, false), 3)
	}
	if near := at + FT_READ_AHEAD; near < len(rows) {
		search_row_prefetch(&rows[near].doc)
	}
}

search_document_ahead :: #force_inline proc(rows: []Search_Row, at: int) {
	db := &dbs[0]
	if far := at + 3 * FT_READ_AHEAD; far < len(rows) && !rows[far].resolved {
		hash := hash_bytes(transmute([]u8)rows[far].key)
		table_prefetch_home(&db.t[0], hash, false)
		if db.rehash_idx >= 0 {
			table_prefetch_home(&db.t[1], hash, false)
		}
	}
	if mid := at + 2 * FT_READ_AHEAD; mid < len(rows) {
		intrinsics.prefetch_read_data(search_row_resolve(&rows[mid], false), 3)
	}
	if near := at + FT_READ_AHEAD; near < len(rows) {
		search_row_prefetch(&rows[near])
	}
}
