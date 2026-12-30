package main

import dt "doctable"
import fi "ftindex"
import fq "ftquery"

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

@(thread_local)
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
	data := cols.parts[0]
	stored := ft_stored_column(data, col)
	if stored == nil || stored.absent != 0 || !fi.sorted_complete(data, stored) {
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
	parts := [1]^fi.Index{data}
	cols := FT_Columns{parts = parts[:], on_json = index.spec.on_json, schema = ft_schema_columns(index, false), sortable = ft_schema_columns(index, true)}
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
ft_direct_audit :: proc(data: ^fi.Index, id: u32, col: FT_Column, now: u64, value: FT_Value, state: FT_Stored_State) {
	when SEARCH_LIVENESS_AUDIT {
		doc := dt.get(&data.docs, id)
		if doc == nil {
			store_fatal("search store audit: a hit is not a live document")
		}
		row := FT_Row{doc = Search_Row{key = doc.key, scope = search_db_scope(&dbs[0]), id = id}}
		ft_stored_audit(&row, col, now, value, state)
	}
}

@(private = "file")
ft_direct_groups :: proc(plan: ^FT_Direct, data: ^fi.Index, hits: []fi.Hit, state: ^Search_Query_State) -> (rows: []FT_Row, err: string, fine: bool) {
	a := context.temp_allocator
	step := plan.step
	column := plan.column
	groups := make([dynamic]FT_Group, a)
	buckets := make(map[string]int, a)
	of := make([]i32, len(column.entries), a)
	cells := make([]FT_Cell, plan.visible, a)
	ft_direct_note(.Grouped)
	ft_direct_note(.Hits, len(hits))
	for hit in hits {
		if search_deadline_sampled(state) {
			return nil, "Timeout limit was reached", true
		}
		if plan.filter != nil {
			decided, passes := false, false
			if plan.quick.column != nil {
				bits := fi.sorted_number(plan.quick.column, hit.doc)
				if bits == fi.SORTED_NUMBER_UNKNOWN || bits == fi.SORTED_NUMBER_ABSENT {
					return nil, "", false
				}
				left, right := transmute(f64)bits, plan.quick.limit
				ft_direct_audit(data, hit.doc, plan.quick.col, state.now, left, .Held)
				if plan.quick.swapped {
					left, right = right, left
				}
				#partial switch plan.quick.kind {
				case .Less:
					passes = left < right
				case .Greater:
					passes = left > right
				case .At_Most:
					passes = left <= right
				case .At_Least:
					passes = left >= right
				case .Equal:
					passes = left == right
				case .Unequal:
					passes = left != right
				}
				decided = true
				ft_direct_note(.Quick)
			}
			if !decided {
				filled := 0
				for &binding in plan.bound[:plan.visible] {
					value, kept := ft_stored_value(binding.column, hit.doc, binding.fold)
					if kept != .Held {
						return nil, "", false
					}
					ft_direct_audit(data, hit.doc, binding.col, state.now, value, kept)
					cells[filled] = {binding.name, value}
					filled += 1
				}
				verdict, failure := ft_expr_eval(plan.filter, cells[:filled], nil)
				if failure != "" {
					return nil, failure, true
				}
				passes = ft_truth(verdict)
			}
			if !passes {
				continue
			}
			ft_direct_note(.Passed)
		}
		held := fi.sorted_text(column, hit.doc)
		if held == fi.SORTED_UNKNOWN || held == fi.SORTED_ABSENT {
			return nil, "", false
		}
		when SEARCH_LIVENESS_AUDIT {
			shown, how := ft_stored_value(column, hit.doc, plan.fold)
			ft_direct_audit(data, hit.doc, plan.col, state.now, shown, how)
		}
		e := int(held - fi.SORTED_FIRST)
		if e >= len(of) {
			return nil, "", false
		}
		if of[e] == 0 {
			entry := &column.entries[e]
			printed := entry.folded if plan.fold else entry.raw
			at, seen := buckets[printed]
			if !seen {
				at = ft_direct_group(&groups, step, printed)
				buckets[printed] = at
			}
			of[e] = i32(at + 1)
		}
		id := int(of[e]) - 1
		reductions := groups[id].reductions
		for &reducer, i in step.reducers {
			wanted := plan.reducers[i]
			if wanted.column == nil {
				reducer.descriptor.row(&reducer, &reductions[i], nil, nil)
				continue
			}
			value, kept := ft_stored_value(wanted.column, hit.doc, wanted.fold)
			if kept != .Held {
				return nil, "", false
			}
			ft_direct_audit(data, hit.doc, wanted.col, state.now, value, kept)
			reducer.descriptor.value(&reducer, &reductions[i], value)
		}
	}
	return ft_groups_finish(groups[:], step), "", true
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

ft_direct_probes :: #force_inline proc(plan: ^FT_Direct, parsed: ^fq.Parsed) -> bool {
	return plan.counting && plan.prefix == 0 && parsed.query.root != fq.NO_NODE && fq.node_get(&parsed.query, parsed.query.root).kind == .Wildcard
}

ft_direct_run :: proc(c: ^Conn, index: ^Search_Index, view: ^Search_Query_View, pipeline: ^FT_Pipeline, parsed: ^fq.Parsed, options: fi.Execute_Options, data: ^fi.Index, plan: ^FT_Direct, walker: ^Search_Walker) -> (result: FT_Pipeline_Result, truncated: bool, status: FT_Direct_Status) {
	opts := search_collect_options(view, options)
	state := &view.state
	rows: []FT_Row
	err: string
	done := false
	if ft_direct_probes(plan, parsed) {
		probe := opts
		probe.limit = 0
		counted, problem, query_error := search_walk_query(walker, .Probe, view, 0, parsed, probe)
		if problem == .None && search_deadline_reached(state) {
			problem = .Timeout
		}
		if problem != .None {
			search_execution_error(c, problem, query_error)
			fi.result_destroy(&counted)
			return {}, false, .Replied
		}
		whole := len(counted.hits) == 0 && counted.total == dt.count(&data.docs) && fi.sorted_complete(data, plan.column)
		truncated = counted.truncated
		fi.result_destroy(&counted)
		if whole {
			rows, err, done = ft_direct_counts(plan, state)
			when SEARCH_LIVENESS_AUDIT {
				if done && err == "" {
					every, trouble, _ := fi.execute(data, parsed, opts)
					if trouble != .None {
						store_fatal("search store audit: the query could not be run again")
					}
					search_hits_by_id(every.hits[:])
					again, refusal, settled := ft_direct_groups(plan, data, every.hits[:], state)
					matches := settled && refusal == "" && len(again) == len(rows)
					for at := 0; matches && at < len(rows); at += 1 {
						matches = len(again[at].cells) == len(rows[at].cells)
						for cell, k in rows[at].cells {
							matches = matches && again[at].cells[k].name == cell.name && ft_value_same(again[at].cells[k].value, cell.value)
						}
					}
					fi.result_destroy(&every)
					if !matches && !search_deadline_reached(state) {
						store_fatal("search store audit: counts from the dictionary differ from the counts over the documents")
					}
				}
			}
		}
	}
	if !done {
		found, problem, query_error := search_walk_query(walker, .Direct, view, 0, parsed, opts)
		if problem == .None && search_deadline_reached(state) {
			problem = .Timeout
		}
		if problem != .None {
			search_execution_error(c, problem, query_error)
			fi.result_destroy(&found)
			return {}, false, .Replied
		}
		truncated = found.truncated
		search_hits_by_id(found.hits[:])
		fine: bool
		rows, err, fine = ft_direct_groups(plan, data, found.hits[:], state)
		fi.result_destroy(&found)
		if !fine {
			return {}, false, .Declined
		}
	}
	if err != "" {
		reply_error(c, err)
		return {}, false, .Replied
	}
	out, failure := ft_pipeline_run(index, pipeline, rows, nil, state, false, nil, nil, -1, plan.prefix + 1)
	if failure != "" {
		reply_error(c, failure)
		return {}, false, .Replied
	}
	return out, truncated, .Ready
}
