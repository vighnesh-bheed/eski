package main

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strings"
import fi "ftindex"
import ht "hashtype"
import lp "listpack"
import "text"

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

FT_Load_Source :: struct {
	json:   Search_Json_Source,
	wanted: bool,
}

FT_Pipeline_Result :: struct {
	rows: []FT_Row,
	total: int,
	skipped: int,
	buffered, loaded, streamed: bool,
	warn, expand: bool,
}

ft_set_cell :: proc(row: ^FT_Row, name: string, val: FT_Value) {
	for &cell in row.cells {
		if cell.name == name {
			cell.value = val
			return
		}
	}
	if len(row.cells) == cap(row.cells) {
		grown := make([dynamic]FT_Cell, len(row.cells), max(8, 2 * cap(row.cells)), context.temp_allocator)
		copy(grown[:], row.cells[:])
		row.cells = grown
		search_work_note(.Cell_Blocks)
	}
	append(&row.cells, FT_Cell{name, val})
}

ft_pipeline_rows :: proc(documents: []Search_Row, scores: bool, width := 0) -> []FT_Row {
	rows: []FT_Row
	slab: [^]FT_Cell
	if len(documents) > 0 && !search_order_whole() {
		if block, failed := mem.alloc_bytes_non_zeroed(len(documents) * size_of(FT_Row), align_of(FT_Row), context.temp_allocator); failed == nil && len(block) != 0 {
			rows = mem.slice_ptr(cast(^FT_Row)raw_data(block), len(documents))
		}
		if width > 0 {
			block, _ := mem.alloc_bytes_non_zeroed(len(documents) * width * size_of(FT_Cell), align_of(FT_Cell), context.temp_allocator)
			slab = cast([^]FT_Cell)raw_data(block)
			search_work_note(.Cell_Blocks)
		}
	}
	if rows == nil {
		rows = make([]FT_Row, len(documents), context.temp_allocator)
	}
	for &doc, i in documents {
		row := &rows[i]
		row.doc = doc
		row.order = i
		row.cells = nil
		if slab != nil {
			row.cells = transmute([dynamic]FT_Cell)runtime.Raw_Dynamic_Array{data = slab[i * width:], len = 0, cap = width, allocator = context.temp_allocator}
		}
		for value in doc.values {
			ft_set_cell(row, value.name, value.value)
		}
		if scores {
			ft_set_cell(row, "__score", doc.score)
		}
	}
	return rows
}

ft_pipeline_reach :: proc(steps: []FT_Pipeline_Step) -> int {
	applies := false
	for &step, at in steps {
		#partial switch step.kind {
		case .Load:
		case .Apply:
			applies = true
		case .Limit:
			window := search_window(step.offset, step.count)
			if window < 1 {
				return max(int)
			}
			if applies {
				for &later in steps[at + 1:] {
					if later.kind == .Sort || later.kind == .Group {
						return max(int)
					}
				}
			}
			return window
		case:
			return max(int)
		}
	}
	return max(int)
}

ft_schema_columns :: proc(index: ^Search_Index, sortable_only: bool) -> map[string]FT_Column {
	cols := make(map[string]FT_Column, context.temp_allocator)
	for field, i in index.spec.definition.fields {
		if !sortable_only || field.sortable {
			cols[field.name] = {source = field.source, numeric = field.kind == .Numeric, fold = field.sortable && !index.spec.attributes[i].unf, ordinal = i + 1}
		}
	}
	return cols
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

ft_load_value :: proc(row: ^FT_Row, col: FT_Column, now: u64, memo: ^FT_Fold_Memo = nil) -> FT_Value {
	if col.source == "__key" {
		return row.doc.key
	}
	h := search_row_hash(&row.doc)
	if h == nil {
		return nil
	}
	search_work_note(.Fields)
	value, status := ht.get(h, transmute([]u8)col.source, now, false)
	if .Live not_in status {
		return nil
	}
	if col.numeric {
		if n, ok := search_hash_number(value); ok {
			return n
		}
		return nil
	}
	buf: [lp.DECIMAL_BUFFER_BYTES]u8
	bytes := ht.value_bytes(value, &buf)
	if col.fold {
		slot := -1
		if memo != nil && !value.is_int && len(bytes) > 0 && len(bytes) <= FT_FOLD_MEMO_BYTES {
			mixed := u32(2166136261)
			for b in bytes {
				mixed = (mixed ~ u32(b)) * 16777619
			}
			slot = int(mixed & (FT_MEMO_SLOTS - 1))
			if memo.raw[slot] == string(bytes) {
				return memo.folded[slot]
			}
			if memo.raw[slot] != "" {
				slot = int((mixed >> FT_MEMO_SHIFT) & (FT_MEMO_SLOTS - 1))
				if memo.raw[slot] == string(bytes) {
					return memo.folded[slot]
				}
			}
		}
		folded := make([dynamic]u8, 0, len(bytes), context.temp_allocator)
		text.fold(bytes, nil, &folded)
		if slot >= 0 {
			memo.raw[slot], memo.folded[slot] = string(bytes), string(folded[:])
		}
		return string(folded[:])
	}
	if value.is_int {
		return strings.clone(string(bytes), context.temp_allocator)
	}
	return string(bytes)
}

FT_Hash_Load :: struct {
	col:    FT_Column,
	column: ^FT_Number_Column,
	stored: ^fi.Sorted_Column,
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

FT_Columns :: struct {
	known: map[string]bool,
	schema, sortable: map[string]FT_Column,
	grouped, on_json: bool,
	now: u64,
	data: ^fi.Index,
	numbers: []FT_Number_Column,
}

FT_Property_Use :: enum {
	Expression,
	Group,
	Reducer,
	Sort,
}

ft_pipeline_project :: proc(rows: []FT_Row, step: ^FT_Pipeline_Step, can_stream: bool) -> ([]FT_Row, string) {
	out := 0
	for &row, i in rows {
		value, err := ft_expr_eval(step.expr, row.cells[:], row.doc.matches)
		if err != "" {
			if can_stream && out != 0 {
				break
			}
			return nil, err
		}
		if step.kind == .Apply {
			ft_set_cell(&row, step.name, value)
		} else if !ft_truth(value) {
			continue
		}
		if out != i {
			rows[out] = rows[i]
		}
		out += 1
	}
	return rows[:out], ""
}

ft_row_before :: proc(a, b: FT_Row, ctx: rawptr) -> bool {
	orders := (^[]FT_Order)(ctx)^
	for order in orders {
		left, has_left := ft_cell_get(a.cells[:], order.name)
		right, has_right := ft_cell_get(b.cells[:], order.name)
		if has_left != has_right {
			return has_left
		}
		if cmp := ft_compare(left, right); cmp != 0 {
			return cmp > 0 if order.desc else cmp < 0
		}
	}
	if labels_on {
		return a.order < b.order
	}
	if len(orders) != 0 && a.doc.id != b.doc.id {
		return a.doc.id > b.doc.id if orders[0].desc else a.doc.id < b.doc.id
	}
	return a.order < b.order
}

ft_rows_sort :: proc(rows: []FT_Row, order: []FT_Order) {
	local := order
	search_work_note(.Offered, len(rows))
	search_work_note(.Ordered, len(rows))
	slice.sort_by_with_data(rows, ft_row_less, &local)
}

FT_Group :: struct {
	cells: [dynamic]FT_Cell,
	reductions: []FT_Reduction,
}

ft_group_rows :: proc(rows: []FT_Row, step: ^FT_Pipeline_Step, state: ^Search_Query_State) -> ([]FT_Row, string) {
	a := context.temp_allocator
	buckets := make(map[string]int, a)
	groups := make([dynamic]FT_Group, a)
	options := make([][]FT_Value, len(step.fields), a)
	singles := make([]FT_Value, len(step.fields), a)
	positions := make([]int, len(step.fields), a)
	key := make([dynamic]u8, a)
	seen: [FT_MEMO_SLOTS]FT_Group_Memo
	single := len(step.fields) == 1 && !search_order_whole()
	for &row in rows {
		for field, i in step.fields {
			value, _ := ft_cell_get(row.cells[:], field.name)
			if array, ok := value.([]FT_Value); ok && len(array) > 0 {
				options[i] = array
			} else {
				singles[i] = value
				if ok { singles[i] = nil }
				options[i] = singles[i:i+1]
			}
			positions[i] = 0
		}
		for {
			if search_deadline_sampled(state) {
				return nil, "Timeout limit was reached"
			}
			id, exists := 0, false
			held: ^FT_Group_Memo
			if single {
				if word, worded := options[0][positions[0]].(string); worded && len(word) != 0 {
					place := uintptr(raw_data(word))
					held = &seen[((place >> 4) ~ (place >> 12) ~ uintptr(len(word))) & (FT_MEMO_SLOTS - 1)]
					if held.group != 0 && raw_data(held.text) == raw_data(word) && len(held.text) == len(word) {
						id, exists = held.group - 1, true
					} else {
						held.text = word
						held.group = 0
					}
				}
			}
			if !exists {
				clear(&key)
				for variants, i in options {
					ft_group_value_key(&key, variants[positions[i]])
				}
				id, exists = buckets[string(key[:])]
				if !exists {
					id = len(groups)
					buckets[strings.clone(string(key[:]), a)] = id
					group := FT_Group{
						cells = make([dynamic]FT_Cell, 0, len(step.fields) + len(step.reducers), a),
						reductions = make([]FT_Reduction, len(step.reducers), a),
					}
					for field, i in step.fields {
						append(&group.cells, FT_Cell{field.name, options[i][positions[i]]})
					}
					append(&groups, group)
				}
				if held != nil {
					held.group = id + 1
				}
			}
			for &reducer, i in step.reducers {
				ft_reduce_add(&reducer, &groups[id].reductions[i], &row)
			}
			at := len(positions) - 1
			for at >= 0 {
				positions[at] += 1
				if positions[at] < len(options[at]) {
					break
				}
				positions[at] = 0
				at -= 1
			}
			if at < 0 {
				break
			}
		}
	}
	return ft_groups_finish(groups[:], step), ""
}

ft_groups_finish :: proc(groups: []FT_Group, step: ^FT_Pipeline_Step) -> []FT_Row {
	result := make([]FT_Row, len(groups), context.temp_allocator)
	for &group, at in groups {
		row := &result[at]
		row.cells, row.order = group.cells, at
		for &reducer, i in step.reducers {
			ft_set_cell(row, reducer.name, ft_reduce_finish(&reducer, &group.reductions[i]))
		}
	}
	return result
}

ft_collect_finish :: proc(r: ^FT_Reducer, rows: []FT_Row) -> FT_Value {
	ft_rows_sort(rows, r.order)
	out := make([dynamic]FT_Value, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	matches := 0
	for row in rows {
		if len(out) == r.count {
			break
		}
		fields := row.cells[:]
		if !r.all {
			selected := make([dynamic]FT_Cell, context.temp_allocator)
			for name in r.fields {
				if value, _ := ft_cell_get(fields, name); value != nil {
					append(&selected, FT_Cell{name, value})
				}
			}
			fields = selected[:]
		}
		obj := FT_Object(fields)
		if r.unique {
			key := make([dynamic]u8, context.temp_allocator)
			ft_group_value_key(&key, obj)
			if seen[string(key[:])] {
				delete(key)
				continue
			}
			seen[string(key[:])] = true
		}
		if matches >= r.offset {
			append(&out, FT_Value(obj))
		}
		matches += 1
	}
	return out[:]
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

ft_pipeline_load_json :: proc(row: ^FT_Row, step: ^FT_Pipeline_Step, sources: []FT_Load_Source, dialect: int, expand: bool) {
	if step.all {
		if value, found := search_json_source_projection(search_row_json(&row.doc), &sources[len(step.fields)].json, dialect, expand); found {
			ft_set_cell(row, "$", value)
		}
	}
	for field, i in step.fields {
		if value, found := ft_cell_get(row.cells[:], field.identifier); found {
			ft_set_cell(row, field.name, value)
			continue
		}
		if score, available := search_row_distance(&row.doc, field.identifier); available {
			ft_set_cell(row, field.name, score)
			continue
		}
		if field.identifier == "__key" {
			ft_set_cell(row, field.name, row.doc.key)
			continue
		}
		if sources[i].wanted {
			if value, found := search_json_source_projection(search_row_json(&row.doc), &sources[i].json, dialect, expand); found {
				ft_set_cell(row, field.name, value)
			}
		}
	}
}
