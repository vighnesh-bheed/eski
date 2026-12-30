package main

import dt "doctable"
import fi "ftindex"
import fq "ftquery"

SEARCH_THREAD_MIN_DOCUMENTS :: 64

Search_Route :: enum u8 {
	Eligible,
	Disabled,
	Transaction,
	Script,
	Socketless,
	Tracking,
	Hamming,
	Labelled_Graph,
	Labelled_Nested,
	Empty,
	Lapsed,
	Small,
	Unjudged,
}

search_route_work: [Search_Route]int
search_route_last: Search_Route

search_route_of :: proc(c: ^Conn, view: ^Search_Query_View, scorer: fi.Scorer_Kind, clauses: Search_Route) -> Search_Route {
	switch {
	case compute_threads == 0:
		return .Disabled
	case tx_exec_conn != nil:
		return .Transaction
	case lua_active != nil:
		return .Script
	case c.fd < 0 || pst.in_child:
		return .Socketless
	case .Tracking in c.ps:
		return .Tracking
	case scorer == .Hamming:
		return .Hamming
	case clauses != .Eligible:
		return clauses
	case len(view.snapshots) == 0:
		return .Empty
	}
	for &part in view.snapshots {
		if part.data.allocator.procedure != nil {
			return .Lapsed
		}
	}
	documents := 0
	for data in view.view.indexes {
		documents += dt.count(&data.docs)
	}
	switch {
	case documents < SEARCH_THREAD_MIN_DOCUMENTS:
		return .Small
	case !labels_on && !view.state.judged:
		return .Unjudged
	}
	return .Eligible
}

@(private = "file")
search_route_graph_field :: proc(fields: []fi.Field, field: int) -> bool {
	return field >= 0 && field < len(fields) && fields[field].kind == .Vector && !fi.vector_has(fields[field].vector, .Exhaustive)
}

search_route_clauses :: proc(data: ^fi.Index, parsed: ^fq.Parsed, filter: ^fq.Parsed = nil, field := -1) -> Search_Route {
	if !labels_on {
		return .Eligible
	}
	fields := data.definition.fields
	if search_route_graph_field(fields, field) {
		return .Labelled_Graph
	}
	route := Search_Route.Eligible
	for query, at in ([2]^fq.Parsed{parsed, filter}) {
		if query == nil {
			continue
		}
		for node, i in query.query.nodes {
			if node.kind != .Vector || node.vector == nil {
				continue
			}
			if search_route_graph_field(fields, node.vector.field) {
				return .Labelled_Graph
			}
			if fq.Node_Id(i) != query.query.root || (at == 1 && node.vector.kind == .Knn) {
				route = .Labelled_Nested
			}
		}
	}
	return route
}

search_route_note :: proc(c: ^Conn, view: ^Search_Query_View, scorer: fi.Scorer_Kind, parsed: ^fq.Parsed, filter: ^fq.Parsed = nil, field := -1) {
	search_route_last = search_route_of(c, view, scorer, search_route_clauses(view.view.indexes[0], parsed, filter, field))
	search_route_work[search_route_last] += 1
}
