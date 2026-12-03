package main

import "core:fmt"
import "core:strings"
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

search_ranked_window :: proc(sort: ^Search_Sort, knn: bool, scorer: fi.Scorer_Kind) -> bool {
	return sort.kind == .Score && !knn && !sort.scoped && !sort.desc && !search_order_whole() && !fi.scorer_needs(scorer, .Normalised)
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
