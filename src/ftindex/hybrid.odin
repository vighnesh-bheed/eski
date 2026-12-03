package ftindex

import "core:mem"
import "core:strings"
import ftq "../ftquery"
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
