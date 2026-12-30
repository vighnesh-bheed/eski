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
	parts:    []Search_Walk_Part,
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
	walks:  [dynamic]Search_Walk_Request,
}

Search_Walker :: struct {
	walks: [dynamic]Search_Walk_Request,
}

#assert(intrinsics.type_struct_field_count(fi.Execute_Options) == 22)
#assert(intrinsics.type_struct_field_count(fi.Query_Options) == 6)
#assert(intrinsics.type_struct_field_count(fi.Hybrid_Vector) == 8)
#assert(intrinsics.type_struct_field_count(fi.Execution_View) == 7)
#assert(intrinsics.type_struct_field_count(Search_Walk_Request) == 12)

search_walk_query :: #force_inline proc(walker: ^Search_Walker, kind: Search_Walk_Kind, view: ^Search_Query_View, data: ^fi.Index, parsed: ^fq.Parsed, options: fi.Execute_Options) -> (fi.Result, fi.Error, fq.Error) {
	if walker != nil {
		search_walker_record(walker, kind, view, data, parsed, options, nil)
	}
	return fi.execute(data, parsed, options)
}

search_walk_vector :: #force_inline proc(walker: ^Search_Walker, view: ^Search_Query_View, data: ^fi.Index, vector: ^fi.Hybrid_Vector, options: ^fi.Execute_Options, out: ^[dynamic]fi.Vector_Hit) -> (fi.Error, fq.Error) {
	if walker != nil {
		search_walker_record(walker, .Vector, view, data, vector.filter, options^, vector)
	}
	return fi.vector_branch(data, vector, options, out)
}

@(private = "file")
search_walker_record :: proc(walker: ^Search_Walker, kind: Search_Walk_Kind, view: ^Search_Query_View, data: ^fi.Index, parsed: ^fq.Parsed, options: fi.Execute_Options, vector: ^fi.Hybrid_Vector) {
	ordinal := -1
	for other, i in view.view.indexes {
		if other == data {
			ordinal = i
			break
		}
	}
	k: u64
	if vector == nil && parsed != nil {
		if knn := search_knn(parsed); knn != nil {
			k = knn.k
		}
	}
	append(&walker.walks, search_walk_request(kind, ordinal, view, parsed, options, k, vector))
}

search_walk_request :: proc(kind: Search_Walk_Kind, ordinal: int, view: ^Search_Query_View, parsed: ^fq.Parsed, options: fi.Execute_Options, k: u64, vector: ^fi.Hybrid_Vector = nil) -> (out: Search_Walk_Request) {
	out = {kind = kind, ordinal = ordinal, k = k, parsed = parsed, options = options}
	out.options.view = nil
	out.parts = make([]Search_Walk_Part, len(view.view.indexes), context.temp_allocator)
	for data, i in view.view.indexes {
		out.parts[i] = {data, data.serial, data.version}
	}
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

search_walk_plan_begin :: proc(plan: ^Search_Walk_Plan, index: ^Search_Index, query: ^fi.Query_Options) {
	plan.index, plan.age, plan.config, plan.query = index, index.age, ft_config_generation, query^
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
	if len(a.parts) != len(b.parts) {
		return false
	}
	for part, i in a.parts {
		if part != b.parts[i] {
			return false
		}
	}
	return search_walk_same_options(&a.options, &b.options) && search_walk_same_vector(&a.vector, &b.vector)
}

search_walk_plans_same :: proc(a, b: ^Search_Walk_Plan) -> bool {
	if a.index != b.index || a.age != b.age || a.config != b.config || len(a.walks) != len(b.walks) || !search_walk_same_query(&a.query, &b.query) {
		return false
	}
	for &walk, i in a.walks {
		if walk.optional != b.walks[i].optional || !search_walk_same(&walk, &b.walks[i]) {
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
	return a.unscored == b.unscored && a.ordered == b.ordered && a.order_field == b.order_field && a.order_desc == b.order_desc && a.order_skip == b.order_skip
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
