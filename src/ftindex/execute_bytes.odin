package ftindex

import "core:math"
import ftq "../ftquery"
import "../doctable"
import "../numindex"
import "../prefix"
import "../retrieve"
import "../roaring"
import "../termdict"

EXECUTE_BLOCK_BYTES :: 64 * 1024

EXECUTE_CURSOR_BYTES :: size_of(retrieve.Term_Cursor) + 2048

EXECUTE_LISTED_BYTES :: 24

EXECUTE_KEPT_BYTES :: 64

EXECUTE_RANKED_BYTES :: 128

EXECUTE_NEAREST_BYTES :: 192

EXECUTE_WITHIN_BYTES :: 48

EXECUTE_FILTER_BYTES :: 36

EXECUTE_TRACE_BYTES :: 256

@(private = "file")
execute_expansions :: proc(ix: ^Index, options: ^Execute_Options) -> int {
	listed := termdict.count(&ix.terms)
	for &slot in ix.slots {
		if slot.tag != nil {
			listed = max(listed, termdict.count(&slot.tag.values.values))
		}
	}
	wanted := options.expansions.? or_else prefix.LIMIT
	return listed if wanted < 0 else min(wanted, listed)
}

@(private = "file")
execute_listed :: proc(ix: ^Index, node: ^ftq.Node) -> int {
	if node.field < 0 || node.field >= len(ix.slots) {
		return 0
	}
	slot := &ix.slots[node.field]
	if node.kind == .Geo {
		return len(slot.locations)
	}
	numbers := slot.numbers
	if numbers == nil || len(numbers.leaves) == 0 || math.is_nan(node.min) || math.is_nan(node.max) {
		return 0
	}
	lo, hi := range_bounds(node.min, node.max, node.min_open, node.max_open)
	first := numindex.leaf_for(numbers, numindex.Entry{value = lo.value, doc = 0})
	last := numindex.leaf_for(numbers, numindex.Entry{value = hi.value, doc = max(u32)})
	return min(max(last - first + 1, 0) * numindex.LEAF_MAX, numindex.count(numbers))
}

@(private = "file")
execute_vector_bytes :: proc(ix: ^Index, q: ^ftq.Query, node: ^ftq.Node) -> u128 {
	v := node.vector
	if v == nil || v.field < 0 || v.field >= len(ix.slots) {
		return 0
	}
	vectors := u128(vector_count(ix, v.field))
	bytes := 2 * u128(field_vector_bytes(ix, v.field)) + 4096
	if v.kind == .Range {
		return bytes + EXECUTE_WITHIN_BYTES * vectors
	}
	bytes += EXECUTE_NEAREST_BYTES * min(u128(v.k), vectors)
	if len(node.children) > 0 && ftq.node_get(q, node.children[0]).kind != .Wildcard {
		bytes += EXECUTE_FILTER_BYTES * u128(doctable.count(&ix.docs))
	}
	return bytes
}

execute_bytes :: proc(ix: ^Index, parsed: ^ftq.Parsed, options: ^Execute_Options) -> u128 {
	documents := u128(doctable.count(&ix.docs))
	expansions := u128(execute_expansions(ix, options))
	cursors, lists: u128
	vectors := false
	for &node in parsed.query.nodes {
		cursors += EXECUTE_CURSOR_BYTES
		#partial switch node.kind {
		case .Prefix, .Suffix, .Infix, .Wildcard_Pattern, .Fuzzy:
			cursors += expansions * EXECUTE_CURSOR_BYTES
		case .Numeric, .Geo:
			lists += u128(execute_listed(ix, &node)) * EXECUTE_LISTED_BYTES
		case .Vector:
			vectors = true
			lists += execute_vector_bytes(ix, &parsed.query, &node)
		}
	}
	nearest := false
	if parsed.query.root != ftq.NO_NODE {
		root := ftq.node_get(&parsed.query, parsed.query.root)
		nearest = root.kind == .Vector && root.vector.kind == .Knn
	}
	b := Builder{ix = ix, opts = options, limit = options.limit.? or_else -1}
	plain := options.unscored && !options.explain_scores && !options.track_matches
	bytes := 2 * EXECUTE_BLOCK_BYTES + cursors + cursors / 8 + lists
	switch {
	case nearest:
	case plain && options.ordered && !vectors && order_numbers(&b) != nil:
		words := (u128(doctable.max_id(&ix.docs) >> 16) + 1) * roaring.BITSET_WORDS
		bytes += 2 * words * size_of(u64) + EXECUTE_KEPT_BYTES * min(u128(b.limit), documents)
	case options.ordered || b.limit < 0:
		bytes += EXECUTE_KEPT_BYTES * documents
	case:
		bytes += EXECUTE_RANKED_BYTES * min(u128(b.limit), documents)
	}
	if options.explain_scores || options.track_matches {
		bytes += EXECUTE_TRACE_BYTES * documents
	}
	return bytes
}
