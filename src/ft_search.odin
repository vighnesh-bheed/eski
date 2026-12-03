package main

import "core:fmt"
import "core:strings"
import dt "doctable"
import fi "ftindex"
import fq "ftquery"
import lb "label"
import ht "hashtype"
import lp "listpack"
import "retrieve"
import ow "owner"

SEARCH_TIMEOUT_MS :: 500

SEARCH_DEADLINE_STRIDE :: 256

Search_Query_State :: struct {
	reader:   ow.Scope,
	vis:      ^lb.Visibility,
	now:      u64,
	deadline: u64,
	checks:   u64,
	expired:  bool,
	keys:     map[string]bool,
	payload_field: string,
	on_json: bool,
	scopes:   map[^fi.Index]ow.Scope,
	judged:   bool,
	limited:  bool,
	seen:     ^fi.Index,
	seen_scope: ow.Scope,
	check_from: int,
	page_from: int,
	refused:  bool,
	placed:   bool,
}

Search_Query_View :: struct {
	state: Search_Query_State,
	view: fi.Execution_View,
	snapshots: []Search_Partition,
	empty: fi.Index,
	results: [dynamic]fi.Result,
}

Search_Distance :: struct {
	name:  string,
	value: f64,
}

Search_Row :: struct {
	key:       string,
	scope:     ow.Scope,
	id:        u32,
	score:     f64,
	nearest:   f64,
	values:    [dynamic]Search_Distance,
	sort:      Search_Sort_Value,
	matches:   []string,
	explanation: retrieve.Explanation,
	document:  rawptr,
	resolved:  bool,
}

Search_Sort_Kind :: enum {
	Score,
	Id,
	Numeric,
	Text,
	Distance,
}

Search_Sort :: struct {
	kind:      Search_Sort_Kind,
	field:     string,
	desc:      bool,
	scoped:    bool,
	fold_text: bool,
	on_json: bool,
}

Search_Sort_Value :: struct {
	present: bool,
	number:  f64,
	text:    string,
}

search_note_dialect :: proc "contextless" (index: ^Search_Index, dialect: int) {
	if dialect >= 1 && dialect <= 4 {
		index.dialects += {dialect}
	}
}

search_query_index :: proc(c: ^Conn, name: string, reader: ow.Scope) -> ^Search_Index {
	index := search_find(name, reader)
	if index == nil {
		search_reply_missing(c, name)
		return nil
	}
	if !search_acl_allows(c, index) {
		reply_error(c, ERR_SEARCH_PERMISSIONS)
		return nil
	}
	return index
}

search_query_view_open :: proc(q: ^Search_Query_View, index: ^Search_Index, reader: ow.Scope, timeout_ms: Maybe(i64), in_keys: [][]u8 = nil) -> bool {
	a := context.temp_allocator
	q.state = {reader = reader, vis = access.vis, now = hash_now(), payload_field = index.spec.definition.payload_field, on_json = index.spec.on_json}
	timeout := u64(timeout_ms.? or_else ft_config_numbers[.Timeout])
	if timeout > 0 {
		start := mono_posix_ns()
		q.state.deadline = start + min(timeout, (max(u64) - start) / 1_000_000) * 1_000_000
	}
	if in_keys != nil {
		q.state.keys = make(map[string]bool, max(1, len(in_keys)), a)
		for key in in_keys {
			q.state.keys[string(key)] = true
		}
	}
	parts := search_partitions(index, reader)
	q.snapshots = make([]Search_Partition, len(parts), a)
	indexes := make([]^fi.Index, max(1, len(parts)), a)
	q.state.scopes = make(map[^fi.Index]ow.Scope, max(1, len(parts)), a)
	for part, i in parts {
		data := &part.data
		used := part
		if search_part_snapshot(index, part, &q.snapshots[i]) {
			data = &q.snapshots[i].data
			used = &q.snapshots[i]
		}
		q.state.limited = q.state.limited || len(used.field_limits) != 0
		indexes[i] = data
		q.state.scopes[data] = part.scope
	}
	q.state.judged = search_liveness_view(parts[:])
	if len(parts) == 0 {
		if fi.init(&q.empty, index.spec.definition) != .None {
			return false
		}
		indexes[0] = &q.empty
	}
	q.view = {indexes = indexes, ctx = &q.state, accept = search_accept_document, payload = search_view_payload, screened = labels_on}
	if q.state.deadline != 0 {
		q.view.timed_out = search_deadline_sampled
		q.view.timed_out_now = search_deadline_reached
	}
	return true
}

search_query_view_close :: proc(q: ^Search_Query_View) {
	for &result in q.results {
		fi.result_destroy(&result)
	}
	for &part in q.snapshots {
		if part.data.allocator.procedure != nil {
			search_part_destroy(&part)
		}
	}
	if q.empty.allocator.procedure != nil {
		fi.destroy(&q.empty)
	}
}

search_ranked_window :: proc(sort: ^Search_Sort, knn: bool, scorer: fi.Scorer_Kind) -> bool {
	return sort.kind == .Score && !knn && !sort.scoped && !sort.desc && !search_order_whole() && !fi.scorer_needs(scorer, .Normalised)
}

search_collect :: proc(c: ^Conn, view: ^Search_Query_View, parsed: ^fq.Parsed, options: fi.Execute_Options, knn: ^fq.Vector_Query, by_id := false, pick: ^Search_Pick = nil) -> (rows: []Search_Row, total: int, truncated, good: bool) {
	opts := options
	opts.view = &view.view
	opts.builtin_patterns = true
	found := make([dynamic]Search_Row, context.temp_allocator)
	normalised := fi.scorer_needs(opts.scorer_kind, .Normalised)
	maximum := 0.0
	for data in view.view.indexes {
		result, problem, query_error := search_execute_partition(data, parsed, opts, knn)
		if problem == .None && search_deadline_reached(&view.state) {
			problem = .Timeout
		}
		if problem != .None {
			search_execution_error(c, problem, query_error)
			fi.result_destroy(&result)
			return nil, 0, false, false
		}
		total += result.total
		truncated = truncated || result.truncated
		scope := view.state.scopes[data]
		matched := len(result.matches) != 0
		explained := len(result.explanations) != 0
		hits := result.hits[:]
		if result.ordered && pick != nil {
			stored := pick.source
			stored.numbers = nil
			for hit, at in hits {
				doc := dt.get(&data.docs, hit.doc)
				row := Search_Row{key = doc.key, scope = scope, id = hit.doc}
				row.sort = search_row_sort_value(&row, pick.sort^, pick.now, &stored)
				if !row.sort.present || row.sort.number != hit.score {
					fi.result_destroy(&result)
					search_plain_note(.Refused)
					view.state.refused = true
					return nil, 0, false, true
				}
				search_plain_note(.Checked)
				if view.state.check_from + at >= view.state.page_from {
					search_work_note(.Rows)
					append(&found, row)
				}
			}
			view.state.placed = true
			fi.result_destroy(&result)
			continue
		}
		if normalised {
			for hit in hits {
				maximum = max(maximum, hit.score)
			}
		}
		if by_id && !labels_on && !search_order_whole() {
			search_hits_by_id(hits)
			if pick != nil && pick.sort.kind == .Id && !pick.sort.desc {
				hits = hits[:min(len(hits), pick.keep)]
			}
		}
		if pick != nil && pick.keep <= 0 {
			hits = nil
		}
		reserve(&found, min(len(found) + len(hits), pick.keep) if pick != nil else len(found) + len(hits))
		for hit in hits {
			doc := dt.get(&data.docs, hit.doc)
			row := Search_Row{key = doc.key, scope = scope, id = hit.doc, score = hit.score, nearest = hit.distance}
			if result.knn {
				search_add_distance(&row, result.knn_alias, hit.distance)
			}
			for yield in result.yields {
				if value, known := search_yield_value(yield.hits, hit.doc); known {
					search_add_distance(&row, yield.alias, value)
				}
			}
			if pick != nil {
				row.sort = search_row_sort_value(&row, pick.sort^, pick.now, &pick.source)
				if !search_rows_wanted(found[:], &row, pick) {
					continue
				}
			}
			if matched {
				row.matches = result.matches[hit.doc]
			}
			if explained {
				row.explanation = result.explanations[hit.doc]
			}
			if pick != nil {
				search_rows_place(&found, row, pick)
			} else {
				search_work_note(.Rows)
				append(&found, row)
			}
		}
		if matched || explained {
			delete(result.hits)
			result.hits = nil
			if view.results == nil {
				view.results = make([dynamic]fi.Result, context.temp_allocator)
			}
			append(&view.results, result)
		} else {
			fi.result_destroy(&result)
		}
	}
	if normalised {
		for &row in found {
			raw := row.score
			row.score = raw / maximum if maximum != 0 else 0
			if opts.explain_scores {
				row.explanation.text = fi.scorer_normalised_text(opts.scorer_kind, row.score, raw, maximum)
			}
		}
	}
	if pick != nil && !view.state.placed {
		search_rows_settle(found[:], pick)
	}
	return found[:], total, truncated, true
}

search_view_payload :: proc(ctx: rawptr, data: ^fi.Index, id: u32, key: string) -> string {
	state := (^Search_Query_State)(ctx)
	found, _ := search_document_payload(state.scopes[data], key, state.payload_field, state.now, state.on_json)
	return found
}

search_document_payload :: proc(scope: ow.Scope, key, name: string, now: u64, on_json: bool = false) -> (string, bool) {
	if name != "" {
		if on_json {
			object := cast(^Json_Object)search_document_exact(scope, key, true)
			if object != nil {
				view: Json_Record_View = ---
				if value := search_json_first(json_read_root(object, &view), name); value != nil {
					return search_json_scalar(value)
				}
			}
			return "", false
		}
		if h := search_hash_exact(scope, key); h != nil {
			return search_hash_payload(h, name, now)
		}
	}
	return "", false
}

search_hash_payload :: proc(h: ht.Hash, name: string, now: u64) -> (string, bool) {
	value, live := ht.get(h, transmute([]u8)name, now, false)
	if .Live in live {
		buf: [lp.DECIMAL_BUFFER_BYTES]u8
		raw := ht.value_bytes(value, &buf)
		return strings.clone(string(raw), context.temp_allocator) if value.is_int else string(raw), true
	}
	return "", false
}

search_deadline_reached :: proc(ctx: rawptr) -> bool {
	state := (^Search_Query_State)(ctx)
	if state.deadline == 0 {
		return false
	}
	search_work_note(.Clock_Reads)
	if mono_posix_ns() >= state.deadline {
		state.expired = true
	}
	return state.expired
}

search_accept_document :: proc(ctx: rawptr, data: ^fi.Index, id: u32, key: string) -> bool {
	state := (^Search_Query_State)(ctx)
	if state.keys != nil && !state.keys[key] {
		return false
	}
	if state.seen != data {
		scope, exists := state.scopes[data]
		if !exists {
			return false
		}
		state.seen, state.seen_scope = data, scope
	}
	scope := state.seen_scope
	if !search_candidate_live(state, scope, key) {
		return false
	}
	if !labels_on {
		return true
	}
	saved := store_no_touch
	store_no_touch = true
	defer store_no_touch = saved
	db, _, slot := label_resolve(0, transmute([]u8)key, state.reader.label, state.vis, state.reader.owner, false)
	return slot >= 0 && search_db_scope(db) == scope
}

search_limit_text_fields :: proc(parsed: ^fq.Parsed, data: ^fi.Index, names: [][]u8) {
	mask: fq.Field_Mask
	for name in names {
		if field, found := fi.field_index(data, string(name)); found {
			if ordinal := data.slots[field].ordinal; ordinal >= 0 {
				mask |= fq.Field_Mask(1) << uint(ordinal)
			}
		}
	}
	search_apply_text_mask(&parsed.query, parsed.query.root, mask)
}

@(private = "file")
search_apply_text_mask :: proc(query: ^fq.Query, id: fq.Node_Id, mask: fq.Field_Mask) {
	if id == fq.NO_NODE {
		return
	}
	node := fq.node_get(query, id)
	#partial switch node.kind {
	case .Tag:
		return
	case .Token, .Phrase, .Prefix, .Suffix, .Infix, .Fuzzy, .Wildcard_Pattern:
		node.mask &= mask
	case:
	}
	for child in node.children {
		search_apply_text_mask(query, child, mask)
	}
}

search_reads_no_documents :: proc(index: ^Search_Index, request: ^Search_Request) -> bool {
	if request.no_content {
		return true
	}
	if !request.has_return || index.spec.on_json || request.snippet.highlight.on || request.snippet.summary.on {
		return false
	}
	found: for field in request.return_fields {
		for f in index.spec.definition.fields {
			if f.name == field.identifier {
				if f.kind == .Numeric && f.sortable {
					continue found
				}
				return false
			}
		}
		return false
	}
	return true
}

search_query_has_text :: proc(q: ^fq.Query, id: fq.Node_Id) -> bool {
	if id == fq.NO_NODE {
		return false
	}
	node := fq.node_get(q, id)
	#partial switch node.kind {
	case .Token, .Phrase, .Prefix, .Suffix, .Infix, .Wildcard_Pattern, .Fuzzy:
		return true
	case .Tag, .Numeric, .Geo, .Geoshape, .Missing, .Wildcard, .Null:
		return false
	}
	for child in node.children {
		if search_query_has_text(q, child) {
			return true
		}
	}
	return false
}

search_knn :: proc(parsed: ^fq.Parsed) -> ^fq.Vector_Query {
	if parsed.query.root != fq.NO_NODE {
		root := fq.node_get(&parsed.query, parsed.query.root)
		if root.kind == .Vector && root.vector.kind == .Knn {
			return root.vector
		}
	}
	return nil
}

search_validate_empty_vectors :: proc(parsed: ^fq.Parsed, data: ^fi.Index) -> fq.Error {
	parser := fq.Parser{q = &parsed.query, schema = &data.query_schema, allocator = context.temp_allocator, dialect = parsed.query.dialect}
	for node, i in parsed.query.nodes {
		if node.kind == .Vector {
			fq.validate_vector(&parser, fq.Node_Id(i))
			if parser.failed {
				return parser.err
			}
		}
	}
	return {}
}

@(private = "file")
search_execute_partition :: proc(data: ^fi.Index, parsed: ^fq.Parsed, options: fi.Execute_Options, knn: ^fq.Vector_Query) -> (fi.Result, fi.Error, fq.Error) {
	if !labels_on || knn == nil || !fi.vector_has(data.definition.fields[knn.field].vector, .Exhaustive) || knn.k == 0 {
		return fi.execute(data, parsed, options)
	}
	prior := knn.k
	knn.k = max(knn.k, u64(fi.vector_count(data, knn.field)))
	defer knn.k = prior
	return fi.execute(data, parsed, options)
}

@(private = "file")
search_yield_value :: proc(hits: []fi.Vector_Hit, id: u32) -> (f64, bool) {
	lo, hi := 0, len(hits)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if hits[mid].doc < id {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(hits) && hits[lo].doc == id {
		return hits[lo].distance, true
	}
	return 0, false
}

search_add_distance :: proc(row: ^Search_Row, name: string, value: f64) {
	if name == "" {
		return
	}
	if row.values == nil {
		row.values = make([dynamic]Search_Distance, 1, context.temp_allocator)
		row.values[0] = {name, value}
		return
	}
	append(&row.values, Search_Distance{name, value})
}

search_execution_error :: proc(c: ^Conn, problem: fi.Error, query_error: fq.Error) {
	#partial switch problem {
	case .Query_Error:
		reply_error(c, fq.error_reply(query_error, context.temp_allocator))
	case .Timeout:
		reply_error(c, "Timeout limit was reached")
	case .Unsupported:
		reply_error(c, "SEARCH_OPTION_INVALID Query is not supported")
	case:
		reply_error(c, fmt.tprintf("ERR search execution failed (%v)", problem))
	}
}
