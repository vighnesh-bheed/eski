package termstats

import "base:runtime"
import "../label"

Pair :: struct {
	label: label.Id,
	count: u32,
}

Term :: struct {
	first: Pair,
	more:  ^[dynamic]Pair,
}

Stats :: struct {
	documents: label.Counters,
	lengths:   label.Counters,
	terms:     [dynamic]Term,
	allocator: runtime.Allocator,
}

Totals :: struct {
	documents:    u64,
	total_length: u64,
}

EMPTY :: label.ID_NONE

init :: proc(s: ^Stats, allocator := context.allocator) {
	s^ = Stats{allocator = allocator}
	label.counters_init(&s.documents, allocator)
	label.counters_init(&s.lengths, allocator)
	s.terms = make([dynamic]Term, 0, 0, allocator)
}

destroy :: proc(s: ^Stats) {
	for &t in s.terms {
		release(s, &t)
	}
	delete(s.terms)
	label.counters_destroy(&s.documents)
	label.counters_destroy(&s.lengths)
	s^ = Stats{}
}

release :: proc(s: ^Stats, t: ^Term) {
	if t.more != nil {
		delete(t.more^)
		free(t.more, s.allocator)
	}
	t^ = Term{first = Pair{label = EMPTY}}
}

document_add :: proc(s: ^Stats, id: label.Id, length: u32) -> label.Error {
	label.counters_add(&s.documents, id, 1) or_return
	if e := label.counters_add(&s.lengths, id, u64(length)); e != .None {
		label.counters_sub(&s.documents, id, 1)
		return e
	}
	return .None
}

document_remove :: proc(s: ^Stats, id: label.Id, length: u32) -> label.Error {
	if label.counters_get(&s.documents, id) == 0 || label.counters_get(&s.lengths, id) < u64(length) {
		return .Underflow
	}
	label.counters_sub(&s.documents, id, 1) or_return
	return label.counters_sub(&s.lengths, id, u64(length))
}
