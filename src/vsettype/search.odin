package vsettype

import "core:math"
import "core:slice"
import "../hnsw"
import "../vfilter"
import "../vmath"

Query_Kind :: enum u8 {
	Vector,
	Element,
}

Search_Request :: struct {
	kind:        Query_Kind,
	vector:      []f32,
	element:     []u8,
	count:       int,
	ef:          int,
	epsilon:     f64,
	use_epsilon: bool,
	filter:      string,
	use_filter:  bool,
	filter_ef:   int,
	truth:       bool,
}

Hit :: struct {
	score: f64,
	seq:   u64,
	slot:  u32,
	part:  u32,
}

Filter :: struct {
	program: vfilter.Program,
	stack:   []vfilter.Value,
	result:  bool,
	deep:    bool,
	ready:   bool,
}

Accept_Context :: struct {
	part:   ^Part_Head,
	filter: ^Filter,
	shadow: []u32,
}

hit_better :: proc(a, b: Hit) -> bool {
	an := math.is_nan(a.score)
	bn := math.is_nan(b.score)
	if an != bn {
		return bn
	}
	if !an && a.score != b.score {
		return a.score > b.score
	}
	if a.seq != b.seq {
		return a.seq < b.seq
	}
	return a.slot < b.slot
}

make_hit :: #force_inline proc "contextless" (p: ^Part_Head, q: vmath.Query, slot: u32) -> Hit {
	return Hit{score = vmath.arena_query_score(&p.arena, q, slot), seq = p.elements[slot].seq, slot = slot, part = p.id}
}

filter_compile :: proc(f: ^Filter, expression: string, sc: ^Scratch) -> Failure {
	program, near, cerr := vfilter.compile(expression, sc.allocator)
	switch cerr {
	case .None:
	case .Syntax:
		return Failure{err = .Filter_Syntax, near = near}
	case .Out_Of_Memory:
		return failure(.Out_Of_Memory)
	}
	f^ = Filter{program = program, ready = true}
	if program.depth > vfilter.STACK_INLINE {
		if resize(&sc.stack, program.depth) != nil {
			filter_destroy(f, sc)
			return failure(.Out_Of_Memory)
		}
		f.stack = sc.stack[:program.depth]
		f.deep = true
		if program.constant {
			f.result = len(program.code) > 0 && vfilter.program_execute(&f.program, nil, f.stack)
		}
	}
	return {}
}

filter_destroy :: proc(f: ^Filter, sc: ^Scratch) {
	if f.ready {
		vfilter.program_destroy(&f.program, sc.allocator)
	}
	f^ = {}
}

filter_never :: proc "contextless" (f: ^Filter) -> bool {
	if !f.program.constant {
		return false
	}
	if f.deep {
		return !f.result
	}
	return !(f.program.result && len(f.program.code) > 0)
}

filter_accept :: proc(f: ^Filter, attr: ^vfilter.Attribute) -> bool {
	if attr.blob == nil {
		return false
	}
	if !f.deep {
		return vfilter.evaluate(&f.program, attr)
	}
	if f.program.constant {
		return f.result
	}
	return vfilter.program_execute(&f.program, attr.blob, f.stack)
}

accept_hook :: proc(ctx: rawptr, slot: u32) -> bool {
	c := (^Accept_Context)(ctx)
	return filter_accept(c.filter, &c.part.elements[slot].attr)
}

hit_worse :: #force_inline proc(a, b: Hit) -> bool {
	return hit_better(b, a)
}

heap_push_bounded :: proc(h: ^[dynamic]Hit, x: Hit, k: int) {
	if len(h) < k {
		append(h, x)
		i := len(h) - 1
		for i > 0 {
			parent := (i - 1) / 2
			if !hit_worse(h[i], h[parent]) {
				break
			}
			h[i], h[parent] = h[parent], h[i]
			i = parent
		}
		return
	}
	if !hit_better(x, h[0]) {
		return
	}
	h[0] = x
	n := len(h)
	i := 0
	for {
		l := 2 * i + 1
		if l >= n {
			break
		}
		w := l
		if l + 1 < n && hit_worse(h[l + 1], h[l]) {
			w = l + 1
		}
		if !hit_worse(h[w], h[i]) {
			break
		}
		h[i], h[w] = h[w], h[i]
		i = w
	}
}

part_exact_scan :: proc(p: ^Part_Head, q: vmath.Query, k: int, accept: ^Accept_Context, sc: ^Scratch, out: ^[dynamic]Hit) -> Failure {
	heap := &sc.hits
	clear(heap)
	if reserve(heap, k) != nil {
		return failure(.Out_Of_Memory)
	}
	for i in 0 ..< p.count {
		slot := p.order[i]
		if accept != nil && !filter_accept(accept.filter, &p.elements[slot].attr) {
			continue
		}
		heap_push_bounded(heap, make_hit(p, q, slot), k)
	}
	start := len(out)
	if reserve(out, start + len(heap)) != nil {
		return failure(.Out_Of_Memory)
	}
	append(out, ..heap[:])
	clear(heap)
	slice.sort_by(out[start:], hit_better)
	return {}
}

saturating_mul :: #force_inline proc "contextless" (a: int, b: int) -> int {
	if a > max(int) / b {
		return max(int)
	}
	return a * b
}

filter_check :: proc(req: ^Search_Request, sc: ^Scratch) -> Failure {
	if !req.use_filter {
		return {}
	}
	filter: Filter
	f := filter_compile(&filter, req.filter, sc)
	filter_destroy(&filter, sc)
	return f
}

part_graph_candidates :: proc(p: ^Partition, q: vmath.Query, k: int, search_ef: int, actx: rawptr, accept: hnsw.Accept_Proc, budget: int, sc: ^Scratch) -> (n: int, f: Failure) {
	cands, ok := scratch_candidates(sc, k)
	if !ok {
		return 0, failure(.Out_Of_Memory)
	}
	ef := search_ef if search_ef > 0 else SEARCH_EF_DEFAULT
	aq := vmath.Arena_Query{arena = &p.arena, query = q}
	err: hnsw.Error
	if actx != nil {
		n, _, err = hnsw.search_filtered(&p.graph, &sc.graph, vmath.arena_query_hook, &aq, k, ef, accept, actx, budget, cands, vmath.arena_batch_hook)
	} else {
		n, err = hnsw.search(&p.graph, &sc.graph, vmath.arena_query_hook, &aq, k, ef, cands, vmath.arena_batch_hook)
	}
	if err != .None {
		return 0, failure(.Out_Of_Memory)
	}
	return n, {}
}
