package ftindex

import "core:mem"
import "core:strings"
import ftq "../ftquery"
import "../retrieve"
import "../vmath"

HYBRID_K_DEFAULT :: 10

Hybrid_Vector :: struct {
	field:      int,
	blob:       []u8,
	k:          int,
	range:      bool,
	radius:     f64,
	epsilon:    f64,
	ef_runtime: int,
	filter:     ^ftq.Parsed,
}

Hybrid_Options :: struct {
	text:     Execute_Options,
	window:   int,
	constant: f64,
	fusion:   ^retrieve.Fusion,
}

Hybrid_Row :: struct {
	doc:        u32,
	score:      f64,
	text_score: f64,
	distance:   f64,
	similarity: f64,
	in_text:    bool,
	in_vector:  bool,
}

Hybrid_Result :: struct {
	rows:      [dynamic]Hybrid_Row,
	total:     int,
	truncated: bool,
	message:   string,
	allocator: mem.Allocator,
}

hybrid_result_destroy :: proc(r: ^Hybrid_Result) {
	delete(r.rows)
	delete(r.message, r.allocator)
	r^ = {}
}

keep_message :: proc(r: ^Hybrid_Result, e: ftq.Error) -> ftq.Error {
	if len(e.message) == 0 {
		return e
	}
	delete(r.message, r.allocator)
	r.message = strings.clone(e.message, r.allocator)
	return ftq.Error{code = e.code, message = r.message}
}

vector_similarity :: proc "contextless" (metric: vmath.Metric, d: f64) -> f64 {
	switch metric {
	case .L2:
		return 1 / (1 + d)
	case .Cosine:
		return 1 - d / 2
	case .IP:
		return (1 + d) / 2
	}
	return 0
}

copy_error :: proc(e: ftq.Error) -> ftq.Error {
	return ftq.Error{code = e.code, message = strings.clone(e.message, context.temp_allocator)}
}

vector_branch :: proc(ix: ^Index, vec: ^Hybrid_Vector, opts: ^Execute_Options, out: ^[dynamic]Vector_Hit) -> (err: Error, query_err: ftq.Error) {
	if vec.field < 0 || vec.field >= len(ix.slots) || ix.slots[vec.field].vector == nil {
		return .Invalid_Definition, {}
	}
	source := ix.slots[vec.field].vector
	if source.count(source.ctx) == 0 {
		return .None, {}
	}
	want := field_vector_bytes(ix, vec.field)
	if len(vec.blob) != want {
		return .Query_Error, blob_size_error(len(vec.blob), want, context.temp_allocator)
	}
	scratch: Result
	result_init(&scratch, context.allocator)
	defer result_destroy(&scratch)
	set := Filter_Set{ix = ix, opts = opts, all = true}
	if vec.filter != nil && vec.filter.query.root != ftq.NO_NODE {
		session: Session
		b: Builder
		builder_init(&b, ix, vec.filter, opts, &session, &scratch)
		if !validate_tree(&b, vec.filter.query.root) {
			return b.err, copy_error(b.query_err)
		}
		built := build(&b, vec.filter.query.root)
		if b.err != .None {
			return b.err, copy_error(b.query_err)
		}
		if built.cursor == nil {
			return .None, {}
		}
		set.all = false
		materialize(&b, built.cursor, &set)
		if b.err != .None {
			return b.err, copy_error(b.query_err)
		}
		if len(set.docs) == 0 {
			return .None, {}
		}
	}
	q := Vector_Query {
		blob       = vec.blob,
		k          = vec.k if vec.k > 0 else HYBRID_K_DEFAULT,
		radius     = vec.radius,
		epsilon    = vec.epsilon,
		ef_runtime = vec.ef_runtime,
		accept     = filter_accept,
		accept_ctx = &set,
		accepted   = -1 if set.all else len(set.docs),
	}
	found := make([dynamic]Vector_Hit, context.temp_allocator)
	if execution_timed_out(opts) {
		return .Timeout, {}
	}
	e := source.within(source.ctx, &q, &found) if vec.range else source.nearest(source.ctx, &q, &found)
	if set.timed_out || execution_timed_out(opts) {
		return .Timeout, {}
	}
	if e == .Blob_Size {
		return .Query_Error, blob_size_error(len(vec.blob), want, context.temp_allocator)
	}
	if e != .None {
		return e, {}
	}
	for h in found {
		if filter_accept(&set, h.doc) {
			if _, err := append(out, h); err != nil {
				return .Out_Of_Memory, {}
			}
		}
		if set.timed_out {
			return .Timeout, {}
		}
	}
	sort_hits(out[:])
	return .None, {}
}
