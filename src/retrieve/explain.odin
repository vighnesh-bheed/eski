package retrieve

import "core:mem"

Score_Trace :: struct {
	label: string,
	leaf: Leaf,
	frequency: u32,
	value: f64,
	children: []Score_Trace,
	positions: []u32,
}

Score_Trace_Context :: struct {
	nodes: [dynamic]Score_Trace,
	allocator: mem.Allocator,
	track_positions, explain: bool,
}

trace_leaf :: proc(s: ^Scoring, cursor: ^Cursor, l: Leaf, frequency: u32, label: string, value: f64) {
	if s == nil || s.trace == nil {
		return
	}
	entry := Score_Trace{label = label, leaf = l, frequency = frequency if l.kind != .Filter else 0, value = value}
	if s.trace.track_positions && l.kind == .Term {
		pos := make([dynamic]u32, s.trace.allocator)
		if positions(cursor, &pos) {
			entry.positions = pos[:]
		}
	}
	append(&s.trace.nodes, entry)
}

trace_zero :: proc(s: ^Scoring, weight: f64, frequency: u32) {
	append(&s.trace.nodes, Score_Trace{leaf = leaf(.Filter, weight), frequency = frequency})
}

trace_group :: proc(s: ^Scoring, first: int, weight, value: f64) {
	if s == nil || s.trace == nil {
		return
	}
	nodes := &s.trace.nodes
	children := make([]Score_Trace, len(nodes^) - first, s.trace.allocator)
	copy(children, nodes^[first:])
	resize(nodes, first)
	append(nodes, Score_Trace{leaf = {weight = weight}, children = children, value = value})
}

trace_start :: #force_inline proc(s: ^Scoring) -> int {
	return len(s.trace.nodes) if s != nil && s.trace != nil else 0
}
