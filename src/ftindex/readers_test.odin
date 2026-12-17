package ftindex

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:sys/linux"
import "core:testing"
import "core:thread"
import ftq "../ftquery"
import "../doctable"
import "../rax"
import "../termdict"
import "../vmath"
import vt "../vsettype"

READER_DIM :: 8
READER_DOCS :: 400
READER_OTHER_DOCS :: 300
READER_JSON_DOCS :: 120
READER_K :: 9
READER_SERIALS :: 64
READER_RACERS :: 4
READER_ROUNDS :: 24
READER_RACE_QUERIES :: 6

@(private = "file")
Watch :: struct {
	parent: runtime.Allocator,
	armed:  u32,
	calls:  int,
}

@(private = "file")
watch_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	w := (^Watch)(data)
	if mode != .Query_Features && mode != .Query_Info && intrinsics.atomic_load_explicit(&w.armed, .Acquire) != 0 {
		intrinsics.atomic_add_explicit(&w.calls, 1, .Relaxed)
	}
	return w.parent.procedure(w.parent.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
Corpus :: struct {
	ix:     Index,
	ox:     Index,
	jx:     Index,
	pair:   [2]^Index,
	ledger: vt.Ledger,
	charge: vt.Charge,
	watch:  Watch,
	near:   [2][READER_DIM]f32,
}

@(private = "file")
reader_field :: proc(name: string, method: Vector_Method) -> Field {
	return Field{name = name, source = name, kind = .Vector, weight = 1, separator = ',', vector = {method = method, elem = .F32, metric = .L2, dim = READER_DIM}}
}

@(private = "file")
corpus_make :: proc(t: ^testing.T) -> ^Corpus {
	c := new(Corpus)
	c.charge.root = &c.ledger
	c.watch.parent = vt.charge_allocator(&c.charge)
	allocator := runtime.Allocator{watch_proc, &c.watch}
	fields := [?]Field{field_default("t", .Text), field_default("g", .Tag), field_default("n", .Numeric), reader_field("f", .Flat), reader_field("h", .Hnsw)}
	json := [?]Field{reader_field("m", .Hnsw), reader_field("mf", .Flat)}
	testing.expect_value(t, init(&c.ix, definition_default(fields[:]), allocator = allocator, scoped = true), Error.None)
	testing.expect_value(t, init(&c.ox, definition_default(fields[:]), allocator = allocator, scoped = true), Error.None)
	c.pair = {&c.ix, &c.ox}
	testing.expect_value(t, init(&c.jx, definition_default(json[:]), multi_vector_factory, allocator = allocator, scoped = true), Error.None)
	r := Rng{0x5EAD_E25}
	words := [?]string{"alpha", "beta", "gamma", "delta", "epsilon", "zeta"}
	tags := [?]string{"red", "green", "blue"}
	for i in 0 ..< READER_DOCS {
		values := [?]Value {
			{"t", fmt.tprintf("%s %s w%04d", words[i % len(words)], words[i / len(words) % len(words)], i)},
			{"g", fmt.tprintf("%s,t%04d", tags[i % len(tags)], i)},
			{"n", fmt.tprintf("%d", i % 97)},
			{"f", string(random_blob(&r, .F32, READER_DIM, false))},
			{"h", string(random_blob(&r, .F32, READER_DIM, false))},
		}
		_, err := add(&c.ix, fmt.tprintf("doc:%d", i), values[:])
		testing.expect_value(t, err, Error.None)
	}
	for i in 0 ..< READER_OTHER_DOCS {
		values := [?]Value{{"t", fmt.tprintf("%s v%04d", words[i % len(words)], i)}, {"g", fmt.tprintf("%s,u%04d", tags[(i + 1) % len(tags)], i)}, {"n", fmt.tprintf("%d", i % 50)}}
		_, err := add(&c.ox, fmt.tprintf("other:%d", i), values[:])
		testing.expect_value(t, err, Error.None)
	}
	for i in 0 ..< READER_JSON_DOCS {
		inputs: [2]Field_Input
		for &input, at in inputs {
			input.values = make([]Value, 1 + (i + at) % 3, context.temp_allocator)
			for &value in input.values {
				value = {json[at].name, string(random_blob(&r, .F32, READER_DIM, false))}
			}
		}
		_, err := add(&c.jx, fmt.tprintf("json:%d", i), nil, inputs = inputs[:])
		testing.expect_value(t, err, Error.None)
	}
	for &near in c.near {
		for &x in near {
			x = f32(rng_below(&r, 4001) - 2000) / 1000
		}
	}
	free_all(context.temp_allocator)
	return c
}

@(private = "file")
corpus_free :: proc(c: ^Corpus) {
	destroy(&c.ix)
	destroy(&c.ox)
	destroy(&c.jx)
	free(c)
}

@(private = "file")
corpus_trees :: proc(c: ^Corpus) -> [dynamic]^rax.Rax {
	trees := make([dynamic]^rax.Rax, context.temp_allocator)
	for ix in ([]^Index{&c.ix, &c.ox, &c.jx}) {
		append(&trees, ix.terms.tree)
		for &slot in ix.slots {
			if slot.tag != nil {
				append(&trees, slot.tag.values.values.tree)
			}
		}
	}
	return trees
}

@(private = "file")
corpus_park :: proc(c: ^Corpus) {
	termdict.lookup(&c.ix.terms, "zeta")
	termdict.lookup(&c.ix.slots[1].tag.values.values, "t0399")
	termdict.lookup(&c.ox.terms, "zeta")
	termdict.lookup(&c.ox.slots[1].tag.values.values, "u0299")
}

@(private = "file")
Reader_Case :: struct {
	name:  string,
	a:     string,
	b:     string,
	json:  bool,
	graph: bool,
	view:  bool,
}

@(private = "file")
reader_cases := [?]Reader_Case {
	{name = "text", a = "alpha", b = "gamma delta"},
	{name = "tag", a = "@g:{red}", b = "@g:{blue}"},
	{name = "text over two partitions", a = "alpha w0120", b = "gamma | v0042", view = true},
	{name = "tag over two partitions", a = "@g:{red | t0042}", b = "@g:{blue | u0042}", view = true},
	{name = "numeric", a = "@n:[10 40]", b = "@n:[50 90]"},
	{name = "flat knn", a = "*=>[KNN 9 @f $v AS d]"},
	{name = "flat range", a = "@f:[VECTOR_RANGE 10 $v]=>{$YIELD_DISTANCE_AS: d}"},
	{name = "hnsw knn", a = "*=>[KNN 9 @h $v AS d]", graph = true},
	{name = "hnsw range", a = "@h:[VECTOR_RANGE 10 $v]=>{$YIELD_DISTANCE_AS: d}", graph = true},
	{name = "filtered hnsw knn", a = "(@g:{green})=>[KNN 9 @h $v AS d]", graph = true},
	{name = "json hnsw knn", a = "*=>[KNN 7 @m $v AS d]", json = true, graph = true},
	{name = "json flat knn", a = "*=>[KNN 7 @mf $v AS d]", json = true},
}

@(private = "file")
Reader_Gate :: enum u8 {
	None,
	Accept,
	Kernel,
}

@(private = "file")
Reader :: struct {
	ix:       ^Index,
	view:     []^Index,
	parsed:   ^ftq.Parsed,
	direct:   ^Vector_Source,
	near:     ^[READER_DIM]f32,
	corpus:   ^Corpus,
	gate:     Reader_Gate,
	held:     bool,
	accepted: int,
	entered:  u32,
	release:  u32,
	peak:     [2]int,
	result:   Result,
	hits:     [dynamic]Vector_Hit,
	err:      Error,
	work:     Walk_Work,
	scratch:  [2]bool,
}

@(private = "file")
reader_kernel_inner: vmath.Distance_Proc

@(thread_local, private = "file")
reader_kernel_gate: ^Reader

@(private = "file")
reader_hold :: proc "contextless" (r: ^Reader) {
	r.held = true
	intrinsics.atomic_store_explicit(&r.entered, 1, .Release)
	for intrinsics.atomic_load_explicit(&r.release, .Acquire) == 0 {
		linux.sched_yield()
	}
}

@(private = "file")
reader_kernel :: proc "contextless" (a: [^]u8, aux_a: f32, b: [^]u8, aux_b: f32, dim: int) -> f32 {
	if r := reader_kernel_gate; r != nil {
		reader_kernel_gate = nil
		reader_hold(r)
	}
	return reader_kernel_inner(a, aux_a, b, aux_b, dim)
}

@(private = "file")
reader_accept :: proc(ctx: rawptr, ix: ^Index, id: u32, key: string) -> bool {
	r := (^Reader)(ctx)
	r.accepted += 1
	r.peak = {max(r.peak[0], r.corpus.charge.bytes), max(r.peak[1], r.corpus.ledger.bytes)}
	if r.gate == .Accept && !r.held {
		reader_hold(r)
	}
	return true
}

@(private = "file")
reader_parse :: proc(t: ^testing.T, ix: ^Index, query: string, near: ^[READER_DIM]f32) -> ^ftq.Parsed {
	params := []ftq.Param{{name = "v", value = string(([^]u8)(near)[:size_of(near^)])}}
	parsed, error := parse(ix, query, Query_Options{dialect = 2, verbatim = true, params = params})
	testing.expectf(t, error.code == .None && parsed != nil, "%s: %s", query, error.message)
	return parsed
}

@(private = "file")
reader_run :: proc(r: ^Reader) {
	if r.gate == .Kernel {
		reader_kernel_gate = r
	}
	if r.direct != nil {
		q := Vector_Query{blob = ([^]u8)(r.near)[:size_of(r.near^)], k = READER_K, accepted = -1}
		r.hits = make([dynamic]Vector_Hit, runtime.heap_allocator())
		r.err = r.direct.nearest(r.direct.ctx, &q, &r.hits)
	} else {
		view := Execution_View{indexes = r.view, ctx = r, accept = reader_accept}
		r.result, r.err, _ = execute(r.ix, r.parsed, Execute_Options{view = &view}, runtime.heap_allocator())
	}
	reader_kernel_gate = nil
	r.work = walk_work_take()
	r.scratch[0] = hnsw_query_scratch_ready && hnsw_query_buffer != nil
	hnsw_query_scratch_release()
	r.scratch[1] = hnsw_query_scratch_ready || hnsw_query_buffer != nil
	intrinsics.atomic_store_explicit(&r.entered, 1, .Release)
}

@(private = "file")
reader_branch :: proc(r: ^Reader, field: int, near: ^[READER_DIM]f32) -> Error {
	view := Execution_View{ctx = r, accept = reader_accept}
	opts := Execute_Options{view = &view}
	vec := Hybrid_Vector{field = field, blob = ([^]u8)(near)[:size_of(near^)], k = READER_K}
	hits := make([dynamic]Vector_Hit, context.temp_allocator)
	err, _ := vector_branch(r.ix, &vec, &opts, &hits)
	return err
}

@(private = "file")
reader_close :: proc(r: ^Reader) {
	if r.direct == nil {
		result_destroy(&r.result)
	}
	delete(r.hits)
}

@(private = "file")
hits_same :: proc(a, b: []Vector_Hit) -> bool {
	if len(a) != len(b) {
		return false
	}
	for h, i in a {
		if h.doc != b[i].doc || !same_distance(h.distance, b[i].distance) {
			return false
		}
	}
	return true
}

@(private = "file")
results_same :: proc(x, y: ^Result) -> bool {
	if x.total != y.total || len(x.hits) != len(y.hits) || len(x.yields) != len(y.yields) {
		return false
	}
	for h, i in x.hits {
		o := y.hits[i]
		if h.doc != o.doc || !same_distance(h.score, o.score) || !same_distance(h.distance, o.distance) {
			return false
		}
	}
	for found, i in x.yields {
		if !hits_same(found.hits, y.yields[i].hits) {
			return false
		}
	}
	return true
}

@(private = "file")
reader_same :: proc(a, b: ^Reader) -> bool {
	return a.err == b.err && a.work == b.work && results_same(&a.result, &b.result) && hits_same(a.hits[:], b.hits[:])
}

@(private = "file")
racer_queries := [READER_RACE_QUERIES]string{"alpha", "gamma delta", "w0123 | w0321 | v0007", "@g:{red}", "@g:{t0042 | green}", "beta @g:{blue | u0011}"}

@(private = "file")
Racer :: struct {
	corpus:  ^Corpus,
	queries: [READER_RACE_QUERIES]^ftq.Parsed,
	answers: ^[READER_RACE_QUERIES]Result,
	start:   ^u32,
	offset:  int,
	runs:    int,
	wrong:   int,
}

@(private = "file")
racer_run :: proc(r: ^Racer) {
	for intrinsics.atomic_load_explicit(r.start, .Acquire) == 0 {
		thread.yield()
	}
	view := Execution_View{indexes = r.corpus.pair[:]}
	for step in 0 ..< READER_ROUNDS * READER_RACE_QUERIES {
		at := (step + r.offset) % READER_RACE_QUERIES
		result, err, _ := execute(&r.corpus.ix, r.queries[at], Execute_Options{view = &view}, runtime.heap_allocator())
		if err != .None || !results_same(&result, &r.answers[at]) {
			r.wrong += 1
		}
		r.runs += 1
		result_destroy(&result)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
reader_start :: proc(r: ^Reader) -> ^thread.Thread {
	return thread.create_and_start_with_poly_data(r, reader_run)
}

@(private = "file")
reader_join :: proc(th: ^thread.Thread) {
	thread.join(th)
	thread.destroy(th)
}

@(private = "file")
reader_wait :: proc(r: ^Reader) {
	for intrinsics.atomic_load_explicit(&r.entered, .Acquire) == 0 {
		thread.yield()
	}
}

@(private = "file")
readers_pair :: proc(t: ^testing.T, name: string, templates: [2]Reader, graph: bool) {
	alone, paired := templates, templates
	for &r in alone {
		reader_join(reader_start(&r))
	}
	paired[0].gate = Reader_Gate.Kernel if graph else Reader_Gate.Accept
	first := reader_start(&paired[0])
	reader_wait(&paired[0])
	reader_join(reader_start(&paired[1]))
	intrinsics.atomic_store_explicit(&paired[0].release, 1, .Release)
	reader_join(first)
	testing.expectf(t, paired[0].held, "%s: the first reader finished before the second one started", name)
	for k in 0 ..< 2 {
		testing.expectf(t, reader_same(&alone[k], &paired[k]), "%s: reader %d answered differently beside another reader", name, k)
		testing.expectf(t, alone[k].scratch == [2]bool{graph, false} && paired[k].scratch == [2]bool{graph, false}, "%s: reader %d kept its graph scratch %v", name, k, paired[k].scratch)
		reader_close(&alone[k])
		reader_close(&paired[k])
	}
}

@(private = "file")
Snapshot :: struct {
	bytes:  [dynamic][]u8,
	charge: [2]int,
	calls:  int,
}

@(private = "file")
snapshot_add :: proc(s: ^Snapshot, p: rawptr, n: int) {
	append(&s.bytes, slice.clone(([^]u8)(p)[:n], context.temp_allocator))
}

@(private = "file")
snapshot_source :: proc(s: ^Snapshot, v: ^Vector_Source) {
	snapshot_add(s, v, size_of(Vector_Source))
	switch {
	case v.nearest == multi_vector_nearest:
		m := (^Multi_Vector_Source)(v.ctx)
		snapshot_add(s, m, size_of(Multi_Vector_Source))
		snapshot_source(s, &m.source)
	case v.nearest == hnsw_source_nearest:
		h := (^Hnsw_Source)(v.ctx)
		snapshot_add(s, h, size_of(Hnsw_Source))
	case v.nearest == flat_source_nearest:
		snapshot_add(s, v.ctx, size_of(Flat_Source))
	}
}

@(private = "file")
snapshot_take :: proc(c: ^Corpus) -> (s: Snapshot) {
	s.bytes = make([dynamic][]u8, context.temp_allocator)
	for ix in ([]^Index{&c.ix, &c.ox, &c.jx}) {
		snapshot_add(&s, ix, size_of(Index))
		snapshot_add(&s, raw_data(ix.slots), len(ix.slots) * size_of(Slot))
		for &slot in ix.slots {
			if slot.vector != nil {
				snapshot_source(&s, slot.vector)
			}
		}
	}
	for tree in corpus_trees(c) {
		snapshot_add(&s, tree, size_of(rax.Rax))
	}
	s.charge = {c.charge.bytes, c.ledger.bytes}
	s.calls = intrinsics.atomic_load_explicit(&c.watch.calls, .Acquire)
	return
}

@(private = "file")
snapshot_same :: proc(a, b: Snapshot) -> bool {
	if a.charge != b.charge || a.calls != b.calls || len(a.bytes) != len(b.bytes) {
		return false
	}
	for x, i in a.bytes {
		if !slice.equal(x, b.bytes[i]) {
			return false
		}
	}
	return true
}

@(test)
a_query_leaves_every_index_kind_unchanged :: proc(t: ^testing.T) {
	c := corpus_make(t)
	defer corpus_free(c)
	testing.expect(t, c.ix.serial != 0 && c.jx.serial != 0 && c.ix.serial != c.jx.serial)
	for tree in corpus_trees(c) {
		testing.expectf(t, tree.stored == 0 || tree.nodes > 1, "a dictionary of the corpus has %d nodes, so its finger cannot move between leaves", tree.nodes)
	}
	intrinsics.atomic_store_explicit(&c.watch.armed, 1, .Release)
	for rc in reader_cases {
		ix := &c.jx if rc.json else &c.ix
		for k in 0 ..< 2 {
			query := rc.b if k == 1 && rc.b != "" else rc.a
			r := Reader{ix = ix, corpus = c, near = &c.near[k], parsed = reader_parse(t, ix, query, &c.near[k])}
			if rc.view {
				r.view = c.pair[:]
			}
			corpus_park(c)
			serial, version := ix.serial, ix.version
			before := snapshot_take(c)
			reader_run(&r)
			after := snapshot_take(c)
			testing.expectf(t, r.err == .None && r.accepted > 0, "%s: %v after %d accepted candidates", rc.name, r.err, r.accepted)
			testing.expectf(t, ix.serial == serial && ix.version == version, "%s: a query moved serial %d version %d to serial %d version %d", rc.name, serial, version, ix.serial, ix.version)
			testing.expectf(t, snapshot_same(before, after), "%s: a query changed an index, a vector source, a dictionary tree or the partition charge", rc.name)
			testing.expectf(t, r.peak == before.charge, "%s: the partition charge went from %v to %v during the query", rc.name, before.charge, r.peak)
			reader_close(&r)
			ftq.parsed_destroy(r.parsed)
			free_all(context.temp_allocator)
		}
	}
	for field in ([]int{3, 4}) {
		r := Reader{ix = &c.ix, corpus = c}
		before := snapshot_take(c)
		testing.expect_value(t, reader_branch(&r, field, &c.near[0]), Error.None)
		after := snapshot_take(c)
		testing.expectf(t, r.accepted > 0 && r.peak == before.charge && snapshot_same(before, after), "hybrid vector branch on field %d changed the index or charged the partition", field)
		free_all(context.temp_allocator)
	}
}

@(test)
concurrent_readers_get_the_sequential_answers :: proc(t: ^testing.T) {
	c := corpus_make(t)
	defer corpus_free(c)
	graphs := [2]^Vector_Source{c.ix.slots[4].vector, c.jx.slots[0].vector}
	walked := [2]^Hnsw_Source{(^Hnsw_Source)(graphs[0].ctx), (^Hnsw_Source)((^Multi_Vector_Source)(graphs[1].ctx).source.ctx)}
	reader_kernel_inner = walked[0].vectors.base.distance
	testing.expect(t, walked[1].vectors.base.distance == reader_kernel_inner)
	for h in walked {
		h.vectors.base.distance = reader_kernel
	}
	defer for h in walked {
		h.vectors.base.distance = reader_kernel_inner
	}
	intrinsics.atomic_store_explicit(&c.watch.armed, 1, .Release)
	for source, at in graphs {
		pair := [2]Reader{{corpus = c, direct = source, near = &c.near[0]}, {corpus = c, direct = source, near = &c.near[1]}}
		readers_pair(t, fmt.tprintf("direct graph walk %d", at), pair, true)
	}
	for rc in reader_cases {
		ix := &c.jx if rc.json else &c.ix
		pair: [2]Reader
		for &r, k in pair {
			r = Reader{ix = ix, corpus = c, near = &c.near[k], parsed = reader_parse(t, ix, rc.b if k == 1 && rc.b != "" else rc.a, &c.near[k])}
			if rc.view {
				r.view = c.pair[:]
			}
		}
		readers_pair(t, rc.name, pair, rc.graph)
		for r in pair {
			ftq.parsed_destroy(r.parsed)
		}
		calls := intrinsics.atomic_exchange_explicit(&c.watch.calls, 0, .Acq_Rel)
		testing.expectf(t, calls == 0, "%s: readers called the partition allocator %d times", rc.name, calls)
	}
	answers: [READER_RACE_QUERIES]Result
	racers: [READER_RACERS]Racer
	workers: [READER_RACERS]^thread.Thread
	start: u32
	view := Execution_View{indexes = c.pair[:]}
	for query, at in racer_queries {
		parsed := reader_parse(t, &c.ix, query, &c.near[0])
		answers[at], _, _ = execute(&c.ix, parsed, Execute_Options{view = &view}, runtime.heap_allocator())
		testing.expectf(t, answers[at].total > 0, "racing query %s found nothing", query)
		ftq.parsed_destroy(parsed)
		for &racer in racers {
			racer.queries[at] = reader_parse(t, &c.ix, query, &c.near[0])
		}
	}
	for &racer, i in racers {
		racer.corpus, racer.answers, racer.start, racer.offset = c, &answers, &start, i
		workers[i] = thread.create_and_start_with_poly_data(&racer, racer_run)
	}
	intrinsics.atomic_store_explicit(&start, 1, .Release)
	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	for &racer, i in racers {
		testing.expectf(t, racer.runs == READER_ROUNDS * READER_RACE_QUERIES && racer.wrong == 0, "racer %d: %d of %d answers differed from the sequential ones", i, racer.wrong, racer.runs)
		for parsed in racer.queries {
			ftq.parsed_destroy(parsed)
		}
	}
	for &answer in answers {
		result_destroy(&answer)
	}
	testing.expectf(t, intrinsics.atomic_load_explicit(&c.watch.calls, .Acquire) == 0, "racing readers called the partition allocator")
	free_all(context.temp_allocator)
}

@(private = "file")
Fence_State :: struct {
	version:     u64,
	serial:      u64,
	charge:      int,
	calls:       int,
	docs:        int,
	pending:     int,
	max_id:      int,
	records:     int,
	postings:    int,
	failures:    int,
	collections: int,
}

@(private = "file")
Fence_Probe :: struct {
	corpus: ^Corpus,
	ix:     ^Index,
	calls:  int,
	before: Fence_State,
	seen:   Fence_State,
}

@(thread_local, private = "file")
fence_probe: ^Fence_Probe

@(private = "file")
fence_state :: proc(c: ^Corpus, ix: ^Index) -> Fence_State {
	return Fence_State {
		version = ix.version,
		serial = ix.serial,
		charge = c.charge.bytes,
		calls = intrinsics.atomic_load_explicit(&c.watch.calls, .Acquire),
		docs = doctable.count(&ix.docs),
		pending = doctable.pending(&ix.docs),
		max_id = int(doctable.max_id(&ix.docs)),
		records = ix.records,
		postings = ix.postings,
		failures = ix.errors.failures,
		collections = ix.upkeep.collections,
	}
}

@(private = "file")
fence_count :: proc(ix: ^Index) {
	p := fence_probe
	if p == nil || ix != p.ix {
		return
	}
	p.calls += 1
	if p.calls == 1 {
		p.seen = fence_state(p.corpus, ix)
	}
}

@(private = "file")
fence_arm :: proc(p: ^Fence_Probe, ix: ^Index) {
	p.ix = ix
	p.calls = 0
	p.before = fence_state(p.corpus, ix)
}

@(private = "file")
fence_check :: proc(t: ^testing.T, p: ^Fence_Probe, name: string, alive := true, changes := true) {
	testing.expectf(t, p.calls == 1, "%s called the write hook %d times", name, p.calls)
	testing.expectf(t, p.seen == p.before, "%s changed the index before its write fence: %v became %v", name, p.before, p.seen)
	if !alive {
		return
	}
	after := fence_state(p.corpus, p.ix)
	testing.expectf(t, after.version == p.before.version + 1, "%s moved the version from %d to %d", name, p.before.version, after.version)
	if changes {
		after.version = p.before.version
		testing.expectf(t, after != p.before, "%s changed nothing the probe sees, so its fence order was not observed", name)
	}
}

@(test)
every_mutation_passes_the_write_fence_first :: proc(t: ^testing.T) {
	c := corpus_make(t)
	defer corpus_free(c)
	text := [?]Field{field_default("t", .Text)}
	plain: Index
	testing.expect_value(t, init(&plain, definition_default(text[:]), allocator = runtime.Allocator{watch_proc, &c.watch}), Error.None)
	kept := write_hook
	write_hook = fence_count
	defer write_hook = kept
	p := Fence_Probe{corpus = c}
	fence_probe = &p
	defer fence_probe = nil
	intrinsics.atomic_store_explicit(&c.watch.armed, 1, .Release)
	ix := &c.ix
	fence_arm(&p, ix)
	trim(ix)
	fence_check(t, &p, "trim")
	fence_arm(&p, ix)
	add(ix, "fence:1", []Value{{"t", "omega"}, {"g", "red"}, {"n", "7"}})
	fence_check(t, &p, "add")
	fence_arm(&p, ix)
	add(ix, "fence:1", []Value{{"t", "omega psi"}, {"g", "blue"}, {"n", "8"}})
	fence_check(t, &p, "add replacing a document")
	fence_arm(&p, ix)
	add(ix, "fence:2", []Value{{"n", "not a number"}})
	fence_check(t, &p, "add rejecting a document")
	fence_arm(&p, ix)
	rename(ix, "fence:1", "fence:3")
	fence_check(t, &p, "rename")
	fence_arm(&p, ix)
	remove(ix, "doc:1")
	fence_check(t, &p, "remove")
	fence_arm(&p, ix)
	reject(ix, "doc:2")
	fence_check(t, &p, "reject")
	fence_arm(&p, ix)
	release_work(ix)
	fence_check(t, &p, "release_work")
	for i in 3 ..< 3 + READER_DOCS / 2 {
		remove(ix, fmt.tprintf("doc:%d", i))
	}
	fence_arm(&p, ix)
	upkeep(ix)
	fence_check(t, &p, "upkeep")
	fence_arm(&p, ix)
	collect_dirty(ix)
	fence_check(t, &p, "collect_dirty")
	fence_arm(&p, ix)
	collect(ix)
	fence_check(t, &p, "collect with nothing to collect", changes = false)
	r := Rng{0xFE_7CE}
	vectors := [2]Value{{"m", string(random_blob(&r, .F32, READER_DIM, false))}, {"mf", string(random_blob(&r, .F32, READER_DIM, false))}}
	inputs := [2]Field_Input{{values = vectors[0:1]}, {values = vectors[1:2]}}
	fence_arm(&p, &c.jx)
	add(&c.jx, "fence:json", nil, inputs = inputs[:])
	fence_check(t, &p, "add to a multi-vector index")
	fence_arm(&p, &c.jx)
	remove(&c.jx, "json:0")
	fence_check(t, &p, "remove from a multi-vector index")
	for key in ([]string{"a", "b", "c"}) {
		add(&plain, key, []Value{{"t", "alpha"}})
	}
	remove(&plain, "a")
	fence_arm(&p, &plain)
	collect(&plain)
	fence_check(t, &p, "collect without tracking")
	for rc in reader_cases {
		target := &c.jx if rc.json else &c.ix
		q := Reader{ix = target, corpus = c, near = &c.near[0], parsed = reader_parse(t, target, rc.a, &c.near[0])}
		if rc.view {
			q.view = c.pair[:]
		}
		fence_arm(&p, target)
		reader_run(&q)
		testing.expectf(t, p.calls == 0 && target.version == p.before.version, "%s: a query passed the write fence", rc.name)
		reader_close(&q)
		ftq.parsed_destroy(q.parsed)
	}
	fence_arm(&p, &plain)
	destroy(&plain)
	fence_check(t, &p, "destroy", alive = false)
	free_all(context.temp_allocator)
}

@(private = "file")
Serial_Run :: struct {
	serials: [READER_SERIALS]u64,
}

@(private = "file")
serial_run :: proc(s: ^Serial_Run) {
	fields := [?]Field{field_default("t", .Text)}
	for &serial in s.serials {
		ix: Index
		init(&ix, definition_default(fields[:]))
		serial = ix.serial
		destroy(&ix)
	}
}

@(private = "file")
version_step :: proc(t: ^testing.T, ix: ^Index, version: ^u64, name: string) {
	testing.expectf(t, ix.version == version^ + 1, "%s moved the version from %d to %d", name, version^, ix.version)
	version^ = ix.version
}

@(test)
index_versions_and_serials_never_repeat :: proc(t: ^testing.T) {
	seen := make(map[u64]bool, context.temp_allocator)
	fields := [?]Field{field_default("t", .Text), field_default("g", .Tag)}
	ix: Index
	for round in 0 ..< 4 {
		testing.expect_value(t, init(&ix, definition_default(fields[:]), scoped = round % 2 == 0), Error.None)
		testing.expectf(t, ix.serial != 0 && ix.serial not_in seen && ix.version == 0, "round %d: serial %d version %d", round, ix.serial, ix.version)
		seen[ix.serial] = true
		version := ix.version
		for key in ([]string{"a", "b", "a"}) {
			add(&ix, key, []Value{{"t", "alpha beta"}, {"g", "red"}})
			version_step(t, &ix, &version, "add")
		}
		rename(&ix, "b", "c")
		version_step(t, &ix, &version, "rename")
		remove(&ix, "c")
		version_step(t, &ix, &version, "remove")
		reject(&ix, "a")
		version_step(t, &ix, &version, "reject")
		collect(&ix)
		version_step(t, &ix, &version, "collect")
		upkeep(&ix)
		version_step(t, &ix, &version, "upkeep")
		trim(&ix)
		version_step(t, &ix, &version, "trim")
		release_work(&ix)
		version_step(t, &ix, &version, "release_work")
		result, err := view_test_run(t, &ix, "alpha", nil, {})
		testing.expectf(t, err == .None && ix.version == version, "round %d: a query moved the version to %d", round, ix.version)
		result_destroy(&result)
		destroy(&ix)
	}
	runs: [2]Serial_Run
	workers: [2]^thread.Thread
	for &run, i in runs {
		workers[i] = thread.create_and_start_with_poly_data(&run, serial_run)
	}
	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	for &run in runs {
		for serial, i in run.serials {
			testing.expectf(t, serial != 0 && serial not_in seen && (i == 0 || serial > run.serials[i - 1]), "serial %d was handed out twice or went back", serial)
			seen[serial] = true
		}
	}
}

@(test)
flat_queries_charge_nothing_to_the_partition :: proc(t: ^testing.T) {
	c := corpus_make(t)
	defer corpus_free(c)
	intrinsics.atomic_store_explicit(&c.watch.armed, 1, .Release)
	charge := [2]int{c.charge.bytes, c.ledger.bytes}
	cases := [?]Reader_Case {
		{name = "flat knn", a = "*=>[KNN 9 @f $v AS d]"},
		{name = "filtered flat knn", a = "(@g:{red})=>[KNN 9 @f $v AS d]"},
		{name = "flat range", a = "@f:[VECTOR_RANGE 10 $v]=>{$YIELD_DISTANCE_AS: d}"},
		{name = "json flat knn", a = "*=>[KNN 7 @mf $v AS d]", json = true},
		{name = "json flat range", a = "@mf:[VECTOR_RANGE 10 $v]=>{$YIELD_DISTANCE_AS: d}", json = true},
	}
	for rc in cases {
		ix := &c.jx if rc.json else &c.ix
		r := Reader{ix = ix, corpus = c, near = &c.near[0], parsed = reader_parse(t, ix, rc.a, &c.near[0])}
		reader_run(&r)
		testing.expectf(t, r.err == .None && r.result.total > 0 && r.accepted > 0, "%s: %v with %d hits", rc.name, r.err, r.result.total)
		testing.expectf(t, r.peak == charge, "%s: the partition charge went from %v to %v while the query scanned", rc.name, charge, r.peak)
		reader_close(&r)
		ftq.parsed_destroy(r.parsed)
	}
	branches := [2]^Index{&c.ix, &c.jx}
	fields := [2]int{3, 1}
	for ix, at in branches {
		r := Reader{ix = ix, corpus = c}
		testing.expect_value(t, reader_branch(&r, fields[at], &c.near[1]), Error.None)
		testing.expectf(t, r.accepted > 0 && r.peak == charge, "hybrid vector branch on field %d: the charge went from %v to %v", fields[at], charge, r.peak)
	}
	testing.expectf(t, c.watch.calls == 0 && [2]int{c.charge.bytes, c.ledger.bytes} == charge, "FLAT queries called the partition allocator %d times", c.watch.calls)
	free_all(context.temp_allocator)
}
