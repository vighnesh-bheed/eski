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
execute_vector_bytes :: proc(ix: ^Index, field: int, k: u64, ranged: bool) -> u128 {
	if field < 0 || field >= len(ix.slots) {
		return 0
	}
	vectors := u128(vector_count(ix, field))
	bytes := 2 * u128(field_vector_bytes(ix, field)) + 4096
	if ranged {
		return bytes + EXECUTE_WITHIN_BYTES * vectors
	}
	return bytes + EXECUTE_NEAREST_BYTES * min(u128(k), vectors)
}

@(private = "file")
execute_clauses :: proc(ix: ^Index, q: ^ftq.Query, options: ^Execute_Options) -> (bytes: u128, vectors: bool) {
	expansions := u128(execute_expansions(ix, options))
	cursors, lists: u128
	for &node in q.nodes {
		cursors += EXECUTE_CURSOR_BYTES
		#partial switch node.kind {
		case .Prefix, .Suffix, .Infix, .Wildcard_Pattern, .Fuzzy:
			cursors += expansions * EXECUTE_CURSOR_BYTES
		case .Numeric, .Geo:
			lists += u128(execute_listed(ix, &node)) * EXECUTE_LISTED_BYTES
		case .Vector:
			vectors = true
			if v := node.vector; v != nil {
				lists += execute_vector_bytes(ix, v.field, v.k, v.kind == .Range)
				if v.kind == .Knn && len(node.children) > 0 && ftq.node_get(q, node.children[0]).kind != .Wildcard {
					lists += EXECUTE_FILTER_BYTES * u128(doctable.count(&ix.docs))
				}
			}
		}
	}
	return cursors + cursors / 8 + lists, vectors
}

execute_bytes :: proc(ix: ^Index, parsed: ^ftq.Parsed, options: ^Execute_Options) -> u128 {
	documents := u128(doctable.count(&ix.docs))
	clauses, vectors := execute_clauses(ix, &parsed.query, options)
	nearest := false
	if parsed.query.root != ftq.NO_NODE {
		root := ftq.node_get(&parsed.query, parsed.query.root)
		nearest = root.kind == .Vector && root.vector.kind == .Knn
	}
	b := Builder{ix = ix, opts = options, limit = options.limit.? or_else -1}
	plain := options.unscored && !options.explain_scores && !options.track_matches
	bytes := 2 * EXECUTE_BLOCK_BYTES + clauses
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

vector_branch_bytes :: proc(ix: ^Index, vector: ^Hybrid_Vector, options: ^Execute_Options) -> u128 {
	nearest := u64(vector.k if vector.k > 0 else HYBRID_K_DEFAULT)
	bytes := 2 * EXECUTE_BLOCK_BYTES + execute_vector_bytes(ix, vector.field, nearest, vector.range)
	if vector.filter == nil || vector.filter.query.root == ftq.NO_NODE {
		return bytes
	}
	documents := u128(doctable.count(&ix.docs))
	clauses, _ := execute_clauses(ix, &vector.filter.query, options)
	bytes += clauses + EXECUTE_FILTER_BYTES * documents
	if options.track_matches {
		bytes += EXECUTE_TRACE_BYTES * documents
	}
	return bytes
}
