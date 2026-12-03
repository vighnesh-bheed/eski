package main

import fi "ftindex"

FT_Direct_Status :: enum u8 {
	Declined,
	Replied,
	Ready,
}

FT_Direct_Reducer :: struct {
	column: ^fi.Sorted_Column,
	fold:   bool,
	col:    FT_Column,
}

FT_Direct_Binding :: struct {
	name:   string,
	column: ^fi.Sorted_Column,
	fold:   bool,
	col:    FT_Column,
}

FT_Direct_Quick :: struct {
	column:  ^fi.Sorted_Column,
	kind:    FT_Expr_Kind,
	limit:   f64,
	swapped: bool,
	col:     FT_Column,
}

FT_Direct :: struct {
	step:     ^FT_Pipeline_Step,
	prefix:   int,
	column:   ^fi.Sorted_Column,
	fold:     bool,
	col:      FT_Column,
	reducers: []FT_Direct_Reducer,
	counting: bool,
	bound:    []FT_Direct_Binding,
	filter:   ^FT_Expr,
	visible:  int,
	quick:    FT_Direct_Quick,
}

FT_Direct_Tally :: struct {
	printed: string,
	count:   int,
	group:   int,
}

FT_Direct_Work :: enum {
	Planned,
	Counted,
	Grouped,
	Slots,
	Hits,
	Passed,
	Quick,
}

ft_direct_work: [FT_Direct_Work]int

ft_direct_note :: #force_inline proc "contextless" (kind: FT_Direct_Work, n := 1) {
	when ODIN_TEST {
		ft_direct_work[kind] += n
	}
}

ft_direct_bound :: proc "contextless" (bound: []FT_Direct_Binding, name: string) -> ^FT_Direct_Binding {
	for &held in bound {
		if held.name == name {
			return &held
		}
	}
	return nil
}

@(private = "file")
ft_direct_complete :: proc(cols: ^FT_Columns, col: FT_Column) -> ^fi.Sorted_Column {
	stored := ft_stored_column(cols, col)
	if stored == nil || stored.absent != 0 || !fi.sorted_complete(cols.data, stored) {
		return nil
	}
	return stored
}

@(private = "file")
ft_direct_bind :: proc(expr: ^FT_Expr, bound: ^[dynamic]FT_Direct_Binding, cols: ^FT_Columns) -> bool {
	if expr.kind == .Property {
		if ft_direct_bound(bound[:], expr.name) != nil {
			return true
		}
		col, exists := cols.sortable[expr.name]
		if !exists {
			return false
		}
		stored := ft_direct_complete(cols, col)
		if stored == nil {
			return false
		}
		append(bound, FT_Direct_Binding{expr.name, stored, col.fold, col})
		return true
	}
	for child in expr.args {
		if !ft_direct_bind(child, bound, cols) {
			return false
		}
	}
	return true
}

@(private = "file")
ft_direct_quick :: proc(expr: ^FT_Expr, bound: []FT_Direct_Binding) -> (quick: FT_Direct_Quick) {
	#partial switch expr.kind {
	case .Less, .Greater, .At_Most, .At_Least, .Equal, .Unequal:
	case:
		return
	}
	if len(expr.args) != 2 {
		return
	}
	left, right := expr.args[0], expr.args[1]
	swapped := false
	if left.kind == .Literal && right.kind == .Property {
		left, right = right, left
		swapped = true
	}
	if left.kind != .Property || right.kind != .Literal {
		return
	}
	limit, numeric := right.value.(f64)
	if !numeric || limit != limit {
		return
	}
	held := ft_direct_bound(bound, left.name)
	if held == nil || held.column.kind != .Number {
		return
	}
	return {held.column, expr.kind, limit, swapped, held.col}
}

ft_direct_plan :: proc(index: ^Search_Index, pipeline: ^FT_Pipeline, data: ^fi.Index, options: ^fi.Execute_Options, known: map[string]bool) -> (plan: FT_Direct, ok: bool) {
	if data == nil || data.sorted == nil || len(pipeline.steps) == 0 || len(known) != 0 || pipeline.cursor.enabled {
		return
	}
	if !options.unscored || options.track_matches || options.explain_scores || search_order_whole() {
		return
	}
	cols := FT_Columns{data = data, on_json = index.spec.on_json, schema = ft_schema_columns(index, false), sortable = ft_schema_columns(index, true)}
	bound := make([dynamic]FT_Direct_Binding, context.temp_allocator)
	at := 0
	for at < len(pipeline.steps) && pipeline.steps[at].kind != .Group {
		step := &pipeline.steps[at]
		#partial switch step.kind {
		case .Load:
			if step.all {
				return
			}
			for field in step.fields {
				col, exists := cols.schema[field.identifier]
				if !exists {
					return
				}
				col.fold = false
				stored := ft_direct_complete(&cols, col)
				if stored == nil {
					return
				}
				source := FT_Direct_Binding{field.name, stored, false, col}
				if held := ft_direct_bound(bound[:], field.identifier); held != nil {
					if held.column != stored {
						return
					}
					source.fold = held.fold
					source.col.fold = held.fold
				}
				if held := ft_direct_bound(bound[:], field.name); held != nil {
					if held.column != source.column || held.fold != source.fold {
						return
					}
					continue
				}
				append(&bound, source)
			}
		case .Filter:
			if plan.filter != nil || !ft_direct_bind(step.expr, &bound, &cols) {
				return {}, false
			}
			plan.filter = step.expr
			plan.visible = len(bound)
			plan.quick = ft_direct_quick(step.expr, bound[:])
		case:
			return {}, false
		}
		at += 1
	}
	if at == len(pipeline.steps) {
		return {}, false
	}
	step := &pipeline.steps[at]
	if len(step.fields) != 1 {
		return {}, false
	}
	plan.step = step
	plan.prefix = at
	if held := ft_direct_bound(bound[:], step.fields[0].name); held != nil {
		plan.column, plan.fold, plan.col = held.column, held.fold, held.col
	} else {
		col, exists := cols.schema[step.fields[0].name]
		if !exists {
			return {}, false
		}
		plan.column, plan.fold, plan.col = ft_direct_complete(&cols, col), col.fold, col
	}
	if plan.column == nil || plan.column.kind != .Text {
		return {}, false
	}
	plan.counting = true
	plan.reducers = make([]FT_Direct_Reducer, len(step.reducers), context.temp_allocator)
	for &reducer, i in step.reducers {
		d := reducer.descriptor
		if d == nil || len(reducer.order) != 0 || len(reducer.fields) != 0 {
			return {}, false
		}
		if d.id == .Count && !d.property && d.row != nil {
			continue
		}
		if !d.property || d.row != nil || d.value == nil {
			return {}, false
		}
		wanted: FT_Direct_Reducer
		if held := ft_direct_bound(bound[:], reducer.property); held != nil {
			wanted = {held.column, held.fold, held.col}
		} else {
			col, exists := cols.schema[reducer.property]
			if !exists {
				return {}, false
			}
			wanted = {ft_direct_complete(&cols, col), col.fold, col}
		}
		if wanted.column == nil {
			return {}, false
		}
		plan.reducers[i] = wanted
		plan.counting = false
	}
	plan.bound = bound[:]
	ft_direct_note(.Planned)
	return plan, true
}

@(private = "file")
ft_direct_group :: proc(groups: ^[dynamic]FT_Group, step: ^FT_Pipeline_Step, value: FT_Value) -> int {
	a := context.temp_allocator
	group := FT_Group {
		cells = make([dynamic]FT_Cell, 0, len(step.fields) + len(step.reducers), a),
		reductions = make([]FT_Reduction, len(step.reducers), a),
	}
	append(&group.cells, FT_Cell{step.fields[0].name, value})
	append(groups, group)
	return len(groups) - 1
}

@(private = "file")
ft_direct_counts :: proc(plan: ^FT_Direct, state: ^Search_Query_State) -> (rows: []FT_Row, err: string, fine: bool) {
	a := context.temp_allocator
	step := plan.step
	column := plan.column
	if column.absent != 0 {
		return nil, "", false
	}
	tallies := make([dynamic]FT_Direct_Tally, a)
	buckets := make(map[string]int, a)
	of := make([]i32, len(column.entries), a)
	for &entry, e in column.entries {
		if entry.refs == 0 {
			continue
		}
		printed := entry.folded if plan.fold else entry.raw
		at, seen := buckets[printed]
		if !seen {
			at = len(tallies)
			append(&tallies, FT_Direct_Tally{printed, 0, -1})
			buckets[printed] = at
		}
		tallies[at].count += int(entry.refs)
		of[e] = i32(at + 1)
	}
	pending := len(tallies)
	groups := make([dynamic]FT_Group, 0, pending, a)
	ft_direct_note(.Counted)
	scan: for &page in column.pages {
		if page.data == nil {
			continue
		}
		values := ([^]u32)(page.data)
		for off in 0 ..< page.held {
			if pending == 0 {
				break scan
			}
			if search_deadline_sampled(state) {
				return nil, "Timeout limit was reached", true
			}
			ft_direct_note(.Slots)
			held := values[off]
			if held == fi.SORTED_UNKNOWN {
				continue
			}
			if held == fi.SORTED_ABSENT {
				return nil, "", false
			}
			e := int(held - fi.SORTED_FIRST)
			if e >= len(of) || of[e] == 0 {
				return nil, "", false
			}
			tally := &tallies[of[e] - 1]
			if tally.group < 0 {
				tally.group = ft_direct_group(&groups, step, tally.printed)
				pending -= 1
			}
		}
	}
	if pending != 0 {
		return nil, "", false
	}
	for &tally in tallies {
		for &reduction in groups[tally.group].reductions {
			reduction.count = tally.count
		}
	}
	return ft_groups_finish(groups[:], step), "", true
}
