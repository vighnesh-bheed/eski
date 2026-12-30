package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import "core:thread"
import cp "compute"
import fi "ftindex"
import ht "hashtype"
import lb "label"
import "numindex"
import ow "owner"

@(private = "file")
SCOPED_KEYS :: SEARCH_THREAD_MIN_DOCUMENTS + 32

@(private = "file")
SCOPED_ROUNDS :: 200

@(private = "file")
SCOPED_ARGUMENTS :: 256

Scoped_Mode :: enum {
	Labels,
	Owners,
	Both,
}

@(private = "file")
Scoped_Event :: enum {
	None,
	Write,
	Uncovered,
	Shadow_Lapsed,
	Lapsed_Before,
	Document_Lapsed,
}

Scoped_Place :: struct {
	label: string,
	owner: string,
}

Scoped_Kept :: struct {
	labels:   bool,
	owners:   bool,
	scheme:   bool,
	labelled: bool,
	access:   Access,
	words:    [][]u8,
	count:    int,
}

Scoped_Test :: struct {
	using job: Job_Test,
	mode:      Scoped_Mode,
	random:    Walk_Random,
	before:    Scoped_Kept,
	opened:    bool,
	rest:      Cmd_Hot,
	used:      int,
	moved:     int,
	ranked:    int,
	unranked:  int,
}

scoped_places := [Scoped_Mode][]Scoped_Place{
	.Labels = {{"S//A", ""}, {"C//A", ""}, {"C//B", ""}, {"C", ""}, {"U", ""}},
	.Owners = {{"", "u2"}, {"", "u1"}, {"", ""}},
	.Both   = {{"S", "u1"}, {"C", "u1"}, {"C", "u2"}, {"U", "u1"}, {"C", ""}, {"U", ""}},
}

scoped_readers := [Scoped_Mode][]Scoped_Place{
	.Labels = {{"C//A", ""}, {"S//A/B", ""}, {"C", ""}},
	.Owners = {{"", "u1"}, {"", ""}},
	.Both   = {{"C", "u1"}, {"S", "u1"}, {"C", ""}},
}

scoped_hidden := [Scoped_Mode]Scoped_Place{
	.Labels = {"C//B", ""},
	.Owners = {"", "u2"},
	.Both   = {"C", "u2"},
}

@(private = "file")
scoped_events := [?]Scoped_Event{.None, .Write, .Uncovered, .Uncovered, .Shadow_Lapsed, .Shadow_Lapsed, .Lapsed_Before, .Document_Lapsed}

@(private = "file")
scoped_texts := [?]string{"alpha", "alpha beta", "beta gamma", "gamma alpha delta", "delta"}

@(private = "file")
scoped_words_clauses := [?]string{"alpha", "beta gamma", "al*", "%alpa%", "\"alpha beta\"", "~delta", "-gamma"}

@(private = "file")
scoped_field_clauses := [?]string{"@g:{t1}", "@g:{t1 | t2}", "-@g:{t3}", "@n:[10 30]", "@n:[(5 45]", "@place:[13.4 52.5 60 km]", "ismissing(@m)", "-ismissing(@m)"}

@(private = "file")
scoped_scorers := [?]string{"BM25STD", "BM25STD.NORM", "BM25STD.TANH", "TFIDF", "TFIDF.DOCNORM", "DISMAX", "DOCSCORE"}

@(private = "file")
scoped_ask := [?]string{"FT.SEARCH", "sc", "alpha | beta", "WITHSCORES", "LIMIT", "0", "10", "TIMEOUT", "0"}

@(private = "file")
scoped_send :: proc(s: ^Scoped_Test, side: Job_Side, args: []string) {
	pass: cp.Arena
	defer cp.arena_destroy(&pass)
	context.temp_allocator = cp.arena_allocator(&pass)
	for arg, i in args {
		argv_buf[i] = transmute([]u8)strings.clone(arg, context.temp_allocator)
	}
	argc = len(args)
	execute_guarded(s.conns[side], argv_buf[:argc])
	for arg in argv_buf[:argc] {
		for &b in arg {
			b = 0xAA
		}
	}
	argc = 0
}

@(private = "file")
scoped_headed :: proc(s: ^Scoped_Test, place: Scoped_Place, args: []string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, "LABEL", "AS")
	if s.mode != .Owners {
		append(&out, place.label)
	}
	if s.mode != .Labels {
		if place.owner == "" {
			append(&out, "SHARED")
		} else {
			append(&out, "OWNER", place.owner)
		}
	}
	append(&out, ..args)
	return out[:]
}

scoped_run :: proc(s: ^Scoped_Test, place: Scoped_Place, args: ..string) -> string {
	threads := compute_threads
	compute_threads = 0
	s.conns[.Other].resp = s.conns[.Asker].resp
	scoped_send(s, .Other, scoped_headed(s, place, args))
	compute_threads = threads
	return job_answer(&s.job, .Other)
}

@(private = "file")
scoped_login :: proc(t: ^testing.T, s: ^Scoped_Test, name: string, rules: ..string) {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "ACL", "SETUSER", name, "on", "nopass", "~*", "&*", "+@all")
	append(&args, ..rules)
	c := s.conns[.Other]
	testing.expect_value(t, set_test_call(c, cmd_acl, args[:]), "+OK\r\n")
	c.wlen = 0
}

@(private = "file")
scoped_enter :: proc(c: ^Conn, name: string) -> bool {
	words := [?][]u8{transmute([]u8)string("AUTH"), transmute([]u8)name, transmute([]u8)string("any")}
	return acl_authenticate(c, words[:], words[1], words[2])
}

scoped_open :: proc(t: ^testing.T, s: ^Scoped_Test, mode: Scoped_Mode) -> bool {
	if !job_begin(t, &s.job) {
		return false
	}
	s.rest.flags = {.Skip_Slowlog}
	for &slot in cmd_table {
		if slot.cmd != nil && slot.stats == nil {
			slot.stats = &s.rest
		}
	}
	acl_init()
	access_init()
	s.mode, s.random, s.opened = mode, {WALK_TEST_SEED}, true
	s.before = {labels_on, owners_on, label_scheme_runtime, label_scheme_labelled, access, argv_buf, argc}
	lb.config_destroy(&label_scheme)
	label_table_drop()
	if mode == .Owners {
		lb.config_default(&label_scheme)
	} else {
		lb.config_init(&label_scheme)
		for name in ([]string{"U", "C", "S"}) {
			testing.expect_value(t, lb.config_add_level(&label_scheme, name), lb.Config_Error.None)
		}
		for name in ([]string{"A", "B"}) {
			testing.expect_value(t, lb.config_add_compartment(&label_scheme, name), lb.Config_Error.None)
		}
	}
	lb.table_init(&label_table)
	labels_on, owners_on, label_scheme_runtime, label_scheme_labelled = true, mode != .Labels, true, mode != .Owners
	access_scheme_changed()
	access = {}
	argv_buf, argc = make([][]u8, SCOPED_ARGUMENTS), 0
	keyspace_labels_enable()
	scoped_login(t, s, "scoped", "clearance:*")
	if owners_on {
		scoped_login(t, s, "scoped", "owners:*", "owner-shared", "owner-operator")
	}
	for side in Job_Side {
		testing.expect(t, scoped_enter(s.conns[side], "scoped"))
	}
	lowest := scoped_places[mode][len(scoped_places[mode]) - 1]
	testing.expect_value(t, scoped_run(s, lowest, "FT.CREATE", "sc", "PREFIX", "1", "sc:", "SCHEMA", "t", "TEXT", "g", "TAG", "SORTABLE", "n", "NUMERIC", "SORTABLE", "place", "GEO", "m", "TAG", "INDEXMISSING", "flat", "VECTOR", "FLAT", "6", "TYPE", "FLOAT32", "DIM", "4", "DISTANCE_METRIC", "L2"), "+OK\r\n")
	testing.expect_value(t, scoped_run(s, lowest, "FT.CREATE", "sj", "ON", "JSON", "PREFIX", "1", "sj:", "SCHEMA", "$.t", "AS", "t", "TEXT", "$.v[*]", "AS", "v", "VECTOR", "FLAT", "6", "TYPE", "FLOAT32", "DIM", "4", "DISTANCE_METRIC", "L2"), "+OK\r\n")
	return testing.expect(t, cp.init(&compute_pool, 1, vset_worker_enter, vset_worker_leave), "the pool did not start")
}

@(private = "file")
scoped_partition_free :: proc(d: ^Db) {
	ht.registry_destroy(d.hreg)
	free(d.hreg)
	free(d.sctx)
	free(d.zctx)
	free(d)
}

@(private = "file")
scoped_partitions_drop :: proc() {
	parts := make([dynamic]^Owner_Part, context.temp_allocator)
	for name in ([]string{"u1", "u2"}) {
		e := owner_lookup(transmute([]u8)name)
		if e == nil {
			continue
		}
		owner_parts_of(e, &parts)
		for p in parts {
			owner_part_flush(p, false, true)
		}
		keyspace_owner_forget(e)
		owner_drop(e.number)
	}
	db_flush_all()
	for &ld, i in label_dbs {
		for d in ld.by_id {
			if d != nil && d != &dbs[i] {
				scoped_partition_free(d)
			}
		}
		scoped_partition_free(ld.sentinel)
		dbs[i].role &~= LABEL_ROLE_ORDERED
		delete(ld.by_id)
		delete(ld.order)
		delete(ld.copies)
	}
	delete(label_dbs)
	label_dbs = nil
	resize(&db_parts, len(dbs))
	label_partitions, label_active, label_stream_owner = 0, false, -1
	clear(&label_streams)
}

scoped_close :: proc(s: ^Scoped_Test) {
	defer for &slot in cmd_table {
		if slot.stats == &s.rest {
			slot.stats = nil
		}
	}
	job_release(&s.job)
	compute_threads = 1
	compute_shutdown()
	if s.opened {
		for side in Job_Side {
			if s.conns[side] != nil {
				scoped_enter(s.conns[side], "default")
			}
		}
		set_test_call(s.conns[.Other], cmd_acl, []string{"ACL", "DELUSER", "scoped", "guest"})
		for name in ([]string{"sc", "sj"}) {
			if index := search_find(name, ow.SHARED_BOTTOM); index != nil {
				search_index_drop(index, false)
			}
		}
		ft_cursor_shutdown()
		db_cur = &dbs[0]
		scoped_partitions_drop()
		delete(argv_buf)
		argv_buf, argc, access = s.before.words, s.before.count, s.before.access
		labels_on, owners_on, label_scheme_runtime, label_scheme_labelled = s.before.labels, s.before.owners, s.before.scheme, s.before.labelled
		lb.config_destroy(&label_scheme)
		label_table_drop()
		lb.config_default(&label_scheme)
		lb.table_init(&label_table)
		access_scheme_changed()
		hooks_update()
	}
	job_close(&s.job)
}

@(private = "file")
scoped_document :: proc(s: ^Scoped_Test, place: Scoped_Place, key: string) -> string {
	text := scoped_texts[walk_next(&s.random, len(scoped_texts))]
	at := walk_next(&s.random, 1000)
	if strings.has_prefix(key, "sj:") {
		near: [2]string
		for &vector, i in near {
			vector = fmt.tprintf("[%.3f,%.3f,%.3f,%.3f]", f32((at + i) % 7) / 7, f32((at + i) % 5) / 5, f32(at % 3) / 3, f32(at % 11) / 11)
		}
		return scoped_run(s, place, "JSON.SET", key, "$", strings.concatenate({`{"t":"`, text, `","v":[`, near[0], ",", near[1], `]}`}, context.temp_allocator))
	}
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "HSET", key, "t", text, "g", fmt.tprintf("t%d", at % 4), "place", fmt.tprintf("13.%d,52.%d", at % 9, 3 + at % 5), "flat", job_vector(at))
	if at % 3 == 0 {
		append(&args, "m", "some")
	}
	if at % 8 != 0 {
		append(&args, "n", fmt.tprintf("%d", at % 50))
	}
	return scoped_run(s, place, ..args[:])
}

@(private = "file")
scoped_fill :: proc(s: ^Scoped_Test, prefix: string, i: int) {
	key := fmt.tprintf("%s%d", prefix, i)
	places := scoped_places[s.mode]
	#reverse for place in places {
		scoped_run(s, place, "DEL", key)
	}
	upper := len(places) - 1
	for place, at in places {
		switch {
		case at == upper:
			scoped_document(s, place, key)
		case i % 4 == 0 && at == i / 4 % upper:
			scoped_run(s, place, "SET", key, "shadow")
		case walk_next(&s.random, 3) == 0:
			scoped_document(s, place, key)
		}
	}
}

@(private = "file")
scoped_base :: proc(s: ^Scoped_Test) {
	places := scoped_places[s.mode]
	for i in 0 ..< SCOPED_KEYS {
		scoped_document(s, places[len(places) - 1], fmt.tprintf("sc:%d", i))
	}
	s.counts = job_counts(&s.job)
}

@(private = "file")
scoped_clause :: proc(s: ^Scoped_Test) -> string {
	at := walk_next(&s.random, len(scoped_words_clauses) + len(scoped_field_clauses))
	return scoped_words_clauses[at] if at < len(scoped_words_clauses) else scoped_field_clauses[at - len(scoped_words_clauses)]
}

@(private = "file")
scoped_query :: proc(s: ^Scoped_Test) -> []string {
	one, two := scoped_clause(s), scoped_clause(s)
	text := one
	switch walk_next(&s.random, 4) {
	case 0:
		text = "*"
	case 1:
		text = fmt.tprintf("(%s) (%s)", one, two)
	case 2:
		text = fmt.tprintf("(%s) | (%s)", one, two)
	}
	words := scoped_words_clauses[walk_next(&s.random, len(scoped_words_clauses))]
	scorer := scoped_scorers[walk_next(&s.random, len(scoped_scorers))]
	page, k := fmt.tprintf("%d", 1 + walk_next(&s.random, 12)), 1 + walk_next(&s.random, 12)
	near := fmt.tprintf("%s=>[KNN %d @flat $q AS d]", "*" if text == "*" else fmt.tprintf("(%s)", text), k)
	forms := [][]string{
		{"FT.SEARCH", "sc", text, "WITHSCORES", "SCORER", scorer, "LIMIT", "0", page},
		{"FT.SEARCH", "sc", text, "WITHSCORES", "EXPLAINSCORE", "SCORER", scorer, "LIMIT", "0", "4"},
		{"FT.SEARCH", "sc", text, "SORTBY", "n", "DESC", "LIMIT", "1", page},
		{"FT.SEARCH", "sc", text, "SORTBY", "n", "ASC", "WITHSORTKEYS", "NOCONTENT", "LIMIT", page, page},
		{"FT.SEARCH", "sc", text, "SORTBY", "n", "ASC", "NOCONTENT", "LIMIT", "0", "100"},
		{"FT.SEARCH", "sc", text, "NOCONTENT", "LIMIT", "0", "100"},
		{"FT.SEARCH", "sc", text, "LIMIT", "0", "0"},
		{"FT.SEARCH", "sc", text, "INKEYS", "4", "sc:1", "sc:4", "sc:8", "sc:12"},
		{"FT.SEARCH", "sc", near, "SORTBY", "d", "WITHSCORES"},
		{"FT.SEARCH", "sc", "@flat:[VECTOR_RANGE 0.6 $q]=>{$YIELD_DISTANCE_AS: d}", "SORTBY", "d", "RETURN", "2", "d", "t", "LIMIT", "0", "30"},
		{"FT.SEARCH", "sj", fmt.tprintf("(%s)=>[KNN %d @v $q AS d]", words, k), "SORTBY", "d"},
		{"FT.SEARCH", "sj", "@v:[VECTOR_RANGE 0.6 $q]=>{$YIELD_DISTANCE_AS: d}", "SORTBY", "d", "RETURN", "1", "d", "LIMIT", "0", "30"},
		{"FT.SEARCH", "sj", words, "WITHSCORES", "LIMIT", "0", page},
		{"FT.AGGREGATE", "sc", text, "ADDSCORES", "APPLY", "matched_terms()", "AS", "words", "SORTBY", "2", "@__score", "DESC", "LIMIT", "0", page},
		{"FT.AGGREGATE", "sc", text, "GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c", "REDUCE", "SUM", "1", "@n", "AS", "total"},
		{"FT.AGGREGATE", "sc", near, "LOAD", "2", "@__key", "@d"},
		{"FT.HYBRID", "sc", "SEARCH", text, "VSIM", "@flat", "$q", "LOAD", "1", "@__key"},
		{"FT.HYBRID", "sc", "SEARCH", text, "VSIM", "@flat", "$q", "KNN", "2", "K", page, "FILTER", two, "LOAD", "2", "@__key", "@t"},
		{"FT.HYBRID", "sc", "SEARCH", one, "VSIM", "@flat", "$q", "RANGE", "2", "RADIUS", "0.6", "FILTER", two, "EXPLAINSCORE"},
		{"FT.HYBRID", "sj", "SEARCH", words, "VSIM", "@v", "$q", "LOAD", "1", "@__key"},
	}
	form := forms[walk_next(&s.random, len(forms))]
	out := make([dynamic]string, context.temp_allocator)
	append(&out, ..form)
	append(&out, "PARAMS", "2", "q", job_vector(walk_next(&s.random, 40)))
	if form[0] != "FT.HYBRID" {
		append(&out, "DIALECT", "2")
	}
	append(&out, "TIMEOUT", "0")
	return out[:]
}

@(private = "file")
scoped_round :: proc(t: ^testing.T, s: ^Scoped_Test, round: int) {
	places, readers := scoped_places[s.mode], scoped_readers[s.mode]
	reader := readers[walk_next(&s.random, len(readers))]
	args := scoped_query(s)
	s.conns[.Asker].resp = u8(2 + walk_next(&s.random, 2))
	prefix := "sj:" if args[1] == "sj" else "sc:"
	event := scoped_events[walk_next(&s.random, len(scoped_events))]
	i := walk_next(&s.random, SCOPED_KEYS / 4) * 4
	at := i / 4 % (len(places) - 1)
	if event == .Write || event == .Document_Lapsed {
		i, at = i + 1, walk_next(&s.random, len(places))
	}
	key, place := fmt.tprintf("%s%d", prefix, i), places[at]
	if event == .Document_Lapsed && prefix == "sc:" && round % 2 == 0 {
		scoped_run(s, place, "HPEXPIRE", key, "1000", "FIELDS", "1", "t")
	} else if event == .Shadow_Lapsed || event == .Lapsed_Before || event == .Document_Lapsed {
		scoped_run(s, place, "PEXPIRE", key, "1000")
	}
	if event == .Lapsed_Before {
		srv.now_ms += 2000
	}
	before := job_shown(args, scoped_run(s, reader, ..args))
	answered := search_job_events[.Answered]
	scoped_send(s, .Asker, scoped_headed(s, reader, args))
	name := fmt.tprintf("%v, round %d: %v at %v with %v of %s at %v", s.mode, round, args, reader, event, key, place)
	testing.expectf(t, job_task(&s.job) != nil, "%s was not a job", name)
	#partial switch event {
	case .Write:
		scoped_document(s, place, key)
	case .Uncovered:
		scoped_run(s, place, "DEL", key)
	case .Shadow_Lapsed, .Document_Lapsed:
		srv.now_ms += 2000
	}
	want := job_shown(args, scoped_run(s, reader, ..args))
	fi.execute_work = {}
	got := job_shown(args, job_answer(&s.job))
	testing.expectf(t, got == want && len(got) > 0 && got[0] != '-', "%s\ninline: %q\npublished: %q", name, want, got)
	if search_job_events[.Answered] > answered {
		s.ranked += fi.execute_work[.Ordered]
		s.unranked += fi.execute_work[.Unordered]
		s.used += 1
		s.moved += int(want != before)
	}
	scoped_fill(s, prefix, i)
}

@(private = "file")
scoped_accept_all :: proc(ctx: rawptr, data: ^fi.Index, id: u32, key: string) -> bool {
	return true
}

@(private = "file")
scoped_unscreened :: proc(s: ^Scoped_Test, args: []string) -> string {
	c := s.conns[.Other]
	argv := make([][]u8, len(args), context.temp_allocator)
	for arg, i in args {
		argv[i] = transmute([]u8)arg
	}
	p: FT_Search_Prepared
	defer ft_search_close(&p)
	if ft_search_prepare(c, argv, &p, nil) {
		p.view.view.accept = scoped_accept_all
		ft_search_finish(c, &p, nil)
	}
	reply := strings.clone(string(c.wbuf[c.wpos:c.wlen]), context.temp_allocator)
	c.wpos, c.wlen = 0, 0
	return reply
}

@(private = "file")
scoped_hold :: proc(t: ^testing.T, s: ^Scoped_Test) -> ^Search_Task {
	job_gate(&s.job, JOB_GATE_SAMPLE)
	scoped_send(s, .Asker, scoped_headed(s, scoped_readers[s.mode][0], scoped_ask[:]))
	task := job_task(&s.job)
	return task if testing.expectf(t, job_held(&s.job, task), "%v: the worker did not stop in the middle of the query", s.mode) else nil
}

@(private = "file")
scoped_finish :: proc(t: ^testing.T, s: ^Scoped_Test, name: string, expected: Job_Counts) {
	want := scoped_run(s, scoped_readers[s.mode][0], ..scoped_ask[:])
	job_release(&s.job)
	got := job_answer(&s.job)
	testing.expectf(t, got == want, "%v, %s\ninline: %q\npublished: %q", s.mode, name, want, got)
	counts := expected
	counts.submitted, counts.completed, counts.calls = 1, 1, 2
	job_expect(t, &s.job, fmt.tprintf("%v, %s", s.mode, name), counts)
}

@(private = "file")
scoped_interrupt :: proc(t: ^testing.T, s: ^Scoped_Test) {
	places := scoped_places[s.mode]
	hidden, own, lowest := scoped_hidden[s.mode], scoped_readers[s.mode][0], places[len(places) - 1]
	scoped_base(s)
	index := search_find("sc", ow.SHARED_BOTTOM)
	task := scoped_hold(t, s)
	if task == nil || !testing.expect_value(t, len(index.partitions), 1) {
		return
	}
	testing.expect_value(t, scoped_run(s, hidden, "SET", "apart", "value"), "+OK\r\n")
	testing.expect_value(t, scoped_run(s, hidden, "GET", "apart"), "$5\r\nvalue\r\n")
	testing.expect_value(t, scoped_run(s, hidden, "HSET", "sc:hidden", "t", "alpha"), ":1\r\n")
	testing.expect_value(t, scoped_run(s, hidden, "HSET", "sc:hidden", "t", "alpha beta"), ":0\r\n")
	testing.expectf(t, len(index.partitions) == 2 && task.reading && !cp.cancelled(&task.job) && job_held(&s.job, task), "%v: a write the reader cannot see reached the query", s.mode)
	scoped_finish(t, s, "a hidden write", {answered = 1})
	task = scoped_hold(t, s)
	if task == nil {
		return
	}
	testing.expect_value(t, scoped_run(s, own, "HSET", "sc:own", "t", "alpha"), ":1\r\n")
	testing.expectf(t, len(index.partitions) == 3 && task.reading && job_held(&s.job, task), "%v: a new partition reached a query that does not read it", s.mode)
	scoped_finish(t, s, "a new visible partition", {missed = 1, redone = 1})
	task = scoped_hold(t, s)
	if task == nil {
		return
	}
	testing.expect_value(t, scoped_run(s, lowest, "HSET", "sc:lowest", "t", "alpha"), ":1\r\n")
	testing.expectf(t, !task.reading && !cp.reading(&task.job) && len(task.memos) == 2 && !task.memos[0].ready && !task.memos[1].ready, "%v: a visible write left the query running", s.mode)
	scoped_finish(t, s, "a visible write", {waited = job_waited(&s.job), missed = 2, redone = 1})
}

@(test)
deferred_acceptance_matches_acceptance_inside_the_walk :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in Scoped_Mode {
		s: Scoped_Test
		if scoped_open(t, &s, mode) {
			for i in 0 ..< SCOPED_KEYS {
				scoped_fill(&s, "sc:", i)
				scoped_fill(&s, "sj:", i)
				free_all(context.temp_allocator)
			}
			for round in 0 ..< SCOPED_ROUNDS {
				scoped_round(t, &s, round)
				free_all(context.temp_allocator)
			}
			testing.expectf(t, s.used > SCOPED_ROUNDS / 2, "%v: only %d of %d recorded walks were used", mode, s.used, SCOPED_ROUNDS)
			testing.expectf(t, s.moved > 0, "%v: no document was uncovered between a walk and its publication", mode)
			testing.expectf(t, s.ranked > 0 && s.unranked > 0, "%v: %d recorded walks were ordered by the index and %d left to the row sort", mode, s.ranked, s.unranked)
			control := []string{"FT.SEARCH", "sc", "*", "NOCONTENT", "LIMIT", "0", "400", "TIMEOUT", "0"}
			accepted := scoped_run(&s, scoped_readers[mode][0], ..control)
			testing.expectf(t, scoped_unscreened(&s, control) != accepted, "%v: a query without acceptance answers the same: %q", mode, accepted)
		}
		scoped_close(&s)
	}
}

@(test)
an_ordered_scoped_page_is_published_from_its_recorded_walks :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	args := []string{"FT.SEARCH", "sc", "*", "SORTBY", "n", "ASC", "NOCONTENT", "WITHSORTKEYS", "LIMIT", "0", "10", "TIMEOUT", "0"}
	for mode in Scoped_Mode {
		s: Scoped_Test
		if scoped_open(t, &s, mode) {
			own := scoped_readers[mode][0]
			for i in 0 ..< SCOPED_KEYS {
				scoped_document(&s, own, fmt.tprintf("sc:own:%d", i))
			}
			scoped_base(&s)
			for bent in -1 ..< 2 {
				scoped_send(&s, .Asker, scoped_headed(&s, own, args))
				task := job_task(&s.job)
				if !testing.expectf(t, task != nil && !task.coordinated && len(task.memos) == 2, "%v: the query did not reach the pool with two walks", mode) {
					break
				}
				cp.wait_done(&compute_pool, &task.job)
				numbers: ^numindex.Index
				entry: numindex.Entry
				if bent >= 0 {
					data := task.plan.parts[bent].data
					field, _ := fi.field_index(data, "n")
					numbers = data.slots[field].numbers
					entry = numbers.leaves[0].entries[0]
					testing.expect(t, numindex.remove(numbers, entry.doc, entry.value))
					numindex.add(numbers, entry.doc, entry.value - 1)
				}
				fi.execute_work = {}
				search_plain_work = {}
				got := job_answer(&s.job)
				work, plain := fi.execute_work, search_plain_work
				want := scoped_run(&s, own, ..args)
				testing.expectf(t, got == want && len(got) > 0 && got[0] != '-', "%v, bent %d\ninline: %q\npublished: %q", mode, bent, want, got)
				testing.expectf(t, plain[.Refused] == int(bent >= 0) && plain[.Redone] == int(bent >= 0), "%v, bent %d: %v", mode, bent, plain)
				answered := 2 if bent < 0 else bent + 1
				testing.expectf(t, work[.Ordered] == answered && (bent >= 0 || work[.Scored] == 0), "%v, bent %d: %v", mode, bent, work)
				job_expect(t, &s.job, fmt.tprintf("%v, bent %d", mode, bent), {submitted = 1, completed = 1, redone = i64(bent >= 0), answered = i64(answered), calls = 2})
				if bent >= 0 {
					testing.expect(t, numindex.remove(numbers, entry.doc, entry.value - 1))
					numindex.add(numbers, entry.doc, entry.value)
				}
			}
		}
		scoped_close(&s)
	}
}

@(test)
a_scoped_query_is_interrupted_only_by_a_write_it_can_see :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in Scoped_Mode {
		s: Scoped_Test
		if scoped_open(t, &s, mode) {
			scoped_interrupt(t, &s)
		}
		scoped_close(&s)
	}
}

@(test)
a_walk_recorded_at_another_scope_is_neither_used_nor_billed :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in ([]Scoped_Mode{.Labels, .Owners}) {
		from, to := Scoped_Place{"C", ""}, Scoped_Place{"S", ""}
		rules := [2]string{"clearance:C", "clearance:S"}
		if mode == .Owners {
			from, to = {"", "u1"}, {"", "u2"}
			rules = {"owner:u1", "owner:u2"}
		}
		s: Scoped_Test
		if scoped_open(t, &s, mode) {
			testing.expect_value(t, scoped_run(&s, to, "HSET", "sc:new", "t", "alpha"), ":1\r\n")
			scoped_base(&s)
			scoped_login(t, &s, "guest", rules[0])
			testing.expect(t, scoped_enter(s.conns[.Asker], "guest"))
			scoped_send(&s, .Asker, scoped_ask[:])
			task := job_task(&s.job)
			if testing.expectf(t, task != nil && !task.coordinated, "%v: the query did not reach the pool", mode) {
				cp.wait_done(&compute_pool, &task.job)
				task.job.elapsed_ns = 3_000_000_000
				was := scoped_run(&s, from, ..scoped_ask[:])
				scoped_login(t, &s, "guest", rules[1])
				want := scoped_run(&s, to, ..scoped_ask[:])
				billed := s.hot[.Search].usec
				got := job_answer(&s.job)
				testing.expectf(t, got == want && want != was, "%v\nbefore: %q\ninline: %q\npublished: %q", mode, was, want, got)
				testing.expectf(t, s.hot[.Search].usec - billed < 3_000_000, "%v: the time of the other scope was billed", mode)
				job_expect(t, &s.job, fmt.tprintf("%v, another scope", mode), {submitted = 1, completed = 1, redone = 1, calls = 3})
			}
		}
		scoped_close(&s)
	}
}

@(test)
an_evicted_login_gets_no_reply_from_its_query :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for held in ([]bool{true, false}) {
		s: Scoped_Test
		if scoped_open(t, &s, .Both) {
			scoped_base(&s)
			c := s.conns[.Asker]
			scoped_login(t, &s, "guest", "clearance:C", "owner:u1")
			testing.expect(t, scoped_enter(c, "guest"))
			if held {
				job_gate(&s.job, JOB_GATE_SAMPLE)
			}
			scoped_send(&s, .Asker, scoped_ask[:])
			task := job_task(&s.job)
			if testing.expect(t, task != nil && !task.coordinated, "the query did not reach the pool") {
				if held {
					testing.expect(t, job_held(&s.job, task), "the worker did not stop in the middle of the query")
				} else {
					cp.wait_done(&compute_pool, &task.job)
				}
				testing.expect_value(t, set_test_call(s.conns[.Other], cmd_acl, []string{"ACL", "DELUSER", "guest"}), ":1\r\n")
				testing.expect(t, acl_is_doomed(c) && c.close_after && c.compute == &task.base, "the login was not evicted while its query ran")
				job_release(&s.job)
				for compute_pending > 0 {
					compute_tick()
					thread.yield()
				}
				testing.expectf(t, c.compute == nil && c.wlen == 0 && len(job_heard(s.peers[.Asker])) == 0, "held: %v: an evicted login was answered", held)
				job_expect(t, &s.job, "evicted", {submitted = 1, cancelled = 1})
				acl_close_doomed()
				s.conns[.Asker] = nil
				linux.close(s.peers[.Asker])
			}
		}
		scoped_close(&s)
	}
}
