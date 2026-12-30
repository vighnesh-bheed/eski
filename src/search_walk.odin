package main

import "base:intrinsics"
import fi "ftindex"
import fq "ftquery"

Search_Walk_Kind :: enum u8 {
	Query,
	Probe,
	Direct,
	Vector,
	Highlight,
}

Search_Walk_Part :: struct {
	data:    ^fi.Index,
	serial:  u64,
	version: u64,
}

Search_Walk_Request :: struct {
	kind:     Search_Walk_Kind,
	optional: bool,
	screened: bool,
	timed:    bool,
	keyed:    bool,
	ordinal:  int,
	k:        u64,
	accept:   fi.Document_Accept,
	parsed:   ^fq.Parsed,
	options:  fi.Execute_Options,
	vector:   fi.Hybrid_Vector,
}

Search_Walk_Plan :: struct {
	index:  ^Search_Index,
	age:    u64,
	config: u64,
	query:  fi.Query_Options,
	parts:  []Search_Walk_Part,
	walks:  [dynamic]Search_Walk_Request,
}

Search_Walker :: struct {
	walks: [dynamic]Search_Walk_Request,
	task:  ^Search_Task,
	same:  bool,
	next:  int,
}

#assert(intrinsics.type_struct_field_count(fi.Execute_Options) == 23)
#assert(intrinsics.type_struct_field_count(fi.Query_Options) == 6)
#assert(intrinsics.type_struct_field_count(fi.Hybrid_Vector) == 8)
#assert(intrinsics.type_struct_field_count(fi.Execution_View) == 7)
#assert(intrinsics.type_struct_field_count(Search_Walk_Request) == 11)
#assert(intrinsics.type_struct_field_count(fq.Parsed) == 3)
#assert(intrinsics.type_struct_field_count(fq.Query) == 4)
#assert(intrinsics.type_struct_field_count(fq.Node) == 29)
#assert(intrinsics.type_struct_field_count(fq.Vector_Query) == 8)

search_walk_query :: #force_inline proc(walker: ^Search_Walker, kind: Search_Walk_Kind, view: ^Search_Query_View, ordinal: int, parsed: ^fq.Parsed, options: fi.Execute_Options) -> (fi.Result, fi.Error, fq.Error) {
	data := view.view.indexes[ordinal]
	if walker != nil {
		if memo := search_walker_visit(walker, kind, view, ordinal, parsed, options, nil); memo != nil {
			return search_memo_take(memo, data, parsed, options)
		}
	}
	return fi.execute(data, parsed, options)
}

search_walk_vector :: #force_inline proc(walker: ^Search_Walker, view: ^Search_Query_View, ordinal: int, vector: ^fi.Hybrid_Vector, options: ^fi.Execute_Options, out: ^[dynamic]fi.Vector_Hit) -> (fi.Error, fq.Error) {
	data := view.view.indexes[ordinal]
	if walker != nil {
		if memo := search_walker_visit(walker, .Vector, view, ordinal, vector.filter, options^, vector); memo != nil {
			return search_memo_take_vector(memo, data, vector, options, out)
		}
	}
	return fi.vector_branch(data, vector, options, out)
}

@(private = "file")
search_walker_visit :: proc(walker: ^Search_Walker, kind: Search_Walk_Kind, view: ^Search_Query_View, ordinal: int, parsed: ^fq.Parsed, options: fi.Execute_Options, vector: ^fi.Hybrid_Vector) -> ^Search_Memo {
	k: u64
	if vector == nil && parsed != nil {
		if knn := search_knn(parsed); knn != nil {
			k = knn.k
		}
	}
	walk := search_walk_request(kind, ordinal, view, parsed, options, k, vector)
	if walker.task != nil {
		return search_memo_find(walker, &walk)
	}
	append(&walker.walks, walk)
	return nil
}

search_walk_request :: proc(kind: Search_Walk_Kind, ordinal: int, view: ^Search_Query_View, parsed: ^fq.Parsed, options: fi.Execute_Options, k: u64, vector: ^fi.Hybrid_Vector = nil) -> (out: Search_Walk_Request) {
	out = {kind = kind, ordinal = ordinal, k = k, parsed = parsed, options = options}
	out.options.view = nil
	out.accept = view.view.accept
	out.screened = view.view.screened
	out.timed = view.view.timed_out != nil
	out.keyed = view.state.keys != nil
	if vector != nil {
		out.vector = vector^
		out.vector.filter = nil
	}
	return
}

search_walk_aim :: proc(walk: ^Search_Walk_Request) {
	if walk.kind == .Vector || walk.parsed == nil {
		return
	}
	if knn := search_knn(walk.parsed); knn != nil {
		knn.k = walk.k
	}
}

search_walk_plan_begin :: proc(plan: ^Search_Walk_Plan, index: ^Search_Index, view: ^Search_Query_View, query: ^fi.Query_Options) {
	plan.index, plan.age, plan.config, plan.query = index, index.age, ft_config_generation, query^
	plan.parts = make([]Search_Walk_Part, len(view.view.indexes), context.temp_allocator)
	for data, i in view.view.indexes {
		plan.parts[i] = {data, data.serial, data.version}
	}
	if plan.walks == nil {
		plan.walks = make([dynamic]Search_Walk_Request, context.temp_allocator)
	}
}

search_walk_plan_add :: proc(plan: ^Search_Walk_Plan, kind: Search_Walk_Kind, ordinal: int, view: ^Search_Query_View, parsed: ^fq.Parsed, options: fi.Execute_Options, k: u64, vector: ^fi.Hybrid_Vector = nil, optional := false) {
	walk := search_walk_request(kind, ordinal, view, parsed, options, k, vector)
	walk.optional = optional
	append(&plan.walks, walk)
}

search_walk_same :: proc(a, b: ^Search_Walk_Request) -> bool {
	if a.kind != b.kind || a.ordinal != b.ordinal || a.k != b.k || a.screened != b.screened || a.timed != b.timed || a.keyed != b.keyed || a.accept != b.accept {
		return false
	}
	return search_walk_same_options(&a.options, &b.options) && search_walk_same_vector(&a.vector, &b.vector)
}

search_walk_inputs_same :: proc(a, b: ^Search_Walk_Plan) -> bool {
	if a.index != b.index || a.age != b.age || a.config != b.config || len(a.parts) != len(b.parts) {
		return false
	}
	for part, i in a.parts {
		if part != b.parts[i] {
			return false
		}
	}
	return search_walk_same_query(&a.query, &b.query)
}

search_walk_plans_same :: proc(a, b: ^Search_Walk_Plan) -> bool {
	if len(a.walks) != len(b.walks) || !search_walk_inputs_same(a, b) {
		return false
	}
	for &walk, i in a.walks {
		if walk.optional != b.walks[i].optional || !search_walk_same(&walk, &b.walks[i]) {
			return false
		}
	}
	return true
}

search_walk_same_parsed :: proc(a, b: ^fq.Parsed) -> bool {
	if a == nil || b == nil {
		return a == b
	}
	if a.query.root != b.query.root || a.query.dialect != b.query.dialect || len(a.query.nodes) != len(b.query.nodes) {
		return false
	}
	for &node, i in a.query.nodes {
		if !search_walk_same_node(&node, &b.query.nodes[i]) {
			return false
		}
	}
	return true
}

@(private = "file")
search_walk_same_node :: proc(a, b: ^fq.Node) -> bool {
	if a.kind != b.kind || a.mask != b.mask || a.text != b.text || a.expanded != b.expanded || a.verbatim != b.verbatim || a.distance != b.distance {
		return false
	}
	if a.predicate != b.predicate || a.field != b.field || a.min_open != b.min_open || a.max_open != b.max_open || a.unit != b.unit || a.slop != b.slop {
		return false
	}
	if a.in_order != b.in_order || a.phonetic != b.phonetic || a.has_attrs != b.has_attrs || a.pos != b.pos || a.param != b.param || a.param_pos != b.param_pos {
		return false
	}
	if a.checked != b.checked || a.number != b.number || len(a.children) != len(b.children) {
		return false
	}
	if !search_walk_same_number(a.min, b.min) || !search_walk_same_number(a.max, b.max) || !search_walk_same_number(a.weight, b.weight) {
		return false
	}
	if !search_walk_same_number(a.lon, b.lon) || !search_walk_same_number(a.lat, b.lat) || !search_walk_same_number(a.radius, b.radius) {
		return false
	}
	for param, i in a.params {
		if param != b.params[i] {
			return false
		}
	}
	for child, i in a.children {
		if child != b.children[i] {
			return false
		}
	}
	return search_walk_same_nearest(a.vector, b.vector)
}

@(private = "file")
search_walk_same_nearest :: proc(a, b: ^fq.Vector_Query) -> bool {
	if a == nil || b == nil {
		return a == b
	}
	if a.kind != b.kind || a.field != b.field || a.k != b.k || !search_walk_same_number(a.radius, b.radius) || a.blob_param != b.blob_param || a.blob != b.blob || a.score_alias != b.score_alias {
		return false
	}
	if len(a.attributes) != len(b.attributes) {
		return false
	}
	for attribute, i in a.attributes {
		if attribute != b.attributes[i] {
			return false
		}
	}
	return true
}

@(private = "file")
search_walk_same_count :: proc "contextless" (a, b: Maybe(int)) -> bool {
	x, has_x := a.?
	y, has_y := b.?
	return has_x == has_y && x == y
}

@(private = "file")
search_walk_same_number :: proc "contextless" (a, b: f64) -> bool {
	return transmute(u64)a == transmute(u64)b
}

@(private = "file")
search_walk_same_options :: proc(a, b: ^fi.Execute_Options) -> bool {
	if a.scorer != b.scorer || a.scorer_kind != b.scorer_kind || !search_walk_same_number(a.tanh_factor, b.tanh_factor) || a.payload != b.payload {
		return false
	}
	if a.explain_scores != b.explain_scores || !search_walk_same_count(a.slop, b.slop) || a.in_order != b.in_order || !search_walk_same_count(a.limit, b.limit) {
		return false
	}
	if a.visibility != b.visibility || a.unscored_tags != b.unscored_tags || a.track_matches != b.track_matches || a.matchers != b.matchers {
		return false
	}
	if !search_walk_same_count(a.expansions, b.expansions) || !search_walk_same_count(a.minimum_pattern, b.minimum_pattern) {
		return false
	}
	if a.builtin_patterns != b.builtin_patterns || a.unscored_wildcard != b.unscored_wildcard || a.view != b.view {
		return false
	}
	if a.unscored != b.unscored || a.ordered != b.ordered || a.order_field != b.order_field || a.order_desc != b.order_desc {
		return false
	}
	return a.order_skip == b.order_skip && a.order_ties == b.order_ties
}

@(private = "file")
search_walk_same_vector :: proc(a, b: ^fi.Hybrid_Vector) -> bool {
	if a.field != b.field || string(a.blob) != string(b.blob) || a.k != b.k || a.range != b.range || a.filter != b.filter {
		return false
	}
	return search_walk_same_number(a.radius, b.radius) && search_walk_same_number(a.epsilon, b.epsilon) && a.ef_runtime == b.ef_runtime
}

@(private = "file")
search_walk_same_query :: proc(a, b: ^fi.Query_Options) -> bool {
	if a.dialect != b.dialect || a.verbatim != b.verbatim || a.explain != b.explain || a.no_stop_words != b.no_stop_words || a.language != b.language {
		return false
	}
	if len(a.params) != len(b.params) {
		return false
	}
	for param, i in a.params {
		if param != b.params[i] {
			return false
		}
	}
	return true
}
