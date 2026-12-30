package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import cp "compute"
import fi "ftindex"
import ht "hashtype"
import lb "label"
import ow "owner"

@(private = "file")
WALK_DOCUMENTS :: 72

@(private = "file")
WALK_SCOPED_DOCUMENTS :: 12

@(private = "file")
WALK_VISIBLE_PARTITIONS :: 2

@(private = "file")
WALK_MANY_PARTITIONS :: 100

@(private = "file")
WALK_COMPARTMENTS :: 8

@(private = "file")
walk_compartments := [WALK_COMPARTMENTS]string{"A", "B", "D", "E", "F", "G", "H", "I"}

@(private = "file")
walk_words := [?]string{"alpha", "alpha beta", "beta gamma", "gamma alpha delta", "delta beta"}

@(private = "file")
walk_schema := [?]string{
	"FT.CREATE", "sw", "PREFIX", "1", "sw:", "SCHEMA", "t", "TEXT", "g", "TAG", "SORTABLE", "n", "NUMERIC", "SORTABLE",
	"name", "TEXT", "SORTABLE", "place", "GEO", "flat", "VECTOR", "FLAT", "6", "TYPE", "FLOAT32", "DIM", "4", "DISTANCE_METRIC", "L2",
	"graph", "VECTOR", "HNSW", "6", "TYPE", "FLOAT32", "DIM", "4", "DISTANCE_METRIC", "L2",
}

@(private = "file")
Walk_Mode :: enum {
	Plain,
	Labels,
	Owners,
}

@(private = "file")
Walk_Form :: struct {
	args:   []string,
	kinds:  string,
	stable: bool,
}

@(private = "file")
Walk_Setup :: struct {
	c:           Conn,
	mode:        Walk_Mode,
	index:       ^Search_Index,
	reader:      ow.Scope,
	hidden:      [dynamic]^fi.Index,
	kept_labels: bool,
	kept_owners: bool,
	kept_scheme: bool,
	kept_access: Access,
	kept_parts:  []Label_Db,
}

@(private = "file")
walk_args :: proc(args: ..string) -> []string {
	out := make([]string, len(args), context.temp_allocator)
	copy(out, args)
	return out
}

@(private = "file")
walk_argv :: proc(args: []string) -> [][]u8 {
	out := make([][]u8, len(args), context.temp_allocator)
	for arg, i in args {
		out[i] = transmute([]u8)arg
	}
	return out
}

@(private = "file")
walk_vector :: proc(i: int) -> string {
	v := [4]f32{f32(i % 7) / 7, f32(i % 5) / 5, f32(i % 3) / 3, f32(i % 11) / 11}
	return strings.clone(string(([^]u8)(&v)[:16]), context.temp_allocator)
}

@(private = "file")
walk_fields :: proc(i: int) -> []string {
	blob := walk_vector(i)
	return walk_args(
		"t", walk_words[i % len(walk_words)], "g", fmt.tprintf("t%d", i % 4), "n", fmt.tprintf("%d", i % 50),
		"name", fmt.tprintf("n%d", i % 7), "place", fmt.tprintf("13.%d,52.%d", i % 9, 3 + i % 5), "flat", blob, "graph", blob,
	)
}

@(private = "file")
walk_forms :: proc() -> []Walk_Form {
	q := walk_vector(3)
	forms := [?]Walk_Form{
		{walk_args("FT.SEARCH", "sw", "alpha"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "@g:{t1}", "SORTBY", "n", "DESC", "LIMIT", "2", "5"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "@n:[10 30]", "SORTBY", "n", "ASC", "WITHSORTKEYS", "NOCONTENT", "LIMIT", "0", "20"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "@place:[13.4 52.5 50 km]", "NOCONTENT", "LIMIT", "0", "40"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "*=>[KNN 3 @flat $q AS d]", "PARAMS", "2", "q", q, "SORTBY", "d", "DIALECT", "2"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "*=>[KNN 3 @graph $q AS d]", "PARAMS", "2", "q", q, "SORTBY", "d", "DIALECT", "2"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "(@g:{t2})=>[KNN 4 @flat $q AS d]", "PARAMS", "2", "q", q, "SORTBY", "d", "RETURN", "1", "d", "DIALECT", "2"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "@flat:[VECTOR_RANGE 0.5 $q]", "PARAMS", "2", "q", q, "NOCONTENT", "DIALECT", "2"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "@graph:[VECTOR_RANGE 0.5 $q]", "PARAMS", "2", "q", q, "NOCONTENT", "DIALECT", "2"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "gamma", "HIGHLIGHT", "FIELDS", "1", "t", "LIMIT", "0", "3"), "QH", true},
		{walk_args("FT.SEARCH", "sw", "@name:n1", "SORTBY", "name", "LIMIT", "0", "4", "RETURN", "1", "name"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "*", "LIMIT", "0", "0"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "alpha", "WITHSCORES", "EXPLAINSCORE", "LIMIT", "0", "2"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "beta", "INKEYS", "2", "sw:1", "sw:2"), "Q", true},
		{walk_args("FT.SEARCH", "sw", "delta", "DIALECT", "4", "LIMIT", "0", "3"), "Q", true},
		{walk_args("FT.AGGREGATE", "sw", "alpha", "LOAD", "1", "@n", "SORTBY", "2", "@n", "ASC"), "Q", true},
		{walk_args("FT.AGGREGATE", "sw", "*", "GROUPBY", "1", "@name", "REDUCE", "COUNT", "0", "AS", "c"), "P", true},
		{walk_args("FT.AGGREGATE", "sw", "@g:{t1}", "GROUPBY", "1", "@name", "REDUCE", "COUNT", "0", "AS", "c"), "D", true},
		{walk_args("FT.AGGREGATE", "sw", "*", "GROUPBY", "1", "@name", "REDUCE", "SUM", "1", "@n", "AS", "total"), "D", true},
		{walk_args("FT.AGGREGATE", "sw", "*", "LOAD", "1", "@n", "FILTER", "@n > 5", "GROUPBY", "1", "@name", "REDUCE", "COUNT", "0", "AS", "c"), "D", true},
		{walk_args("FT.AGGREGATE", "sw", "@n:[0 40]", "LOAD", "2", "@__key", "@n", "APPLY", "@n * 2", "AS", "twice", "FILTER", "@twice > 30", "SORTBY", "2", "@__key", "ASC", "LIMIT", "0", "6"), "Q", true},
		{walk_args("FT.AGGREGATE", "sw", "*=>[KNN 4 @flat $q AS d]", "PARAMS", "2", "q", q, "LOAD", "2", "@__key", "@d", "SORTBY", "2", "@d", "ASC", "DIALECT", "2"), "Q", true},
		{walk_args("FT.AGGREGATE", "sw", "alpha", "LOAD", "1", "@n", "SORTBY", "2", "@n", "ASC", "WITHCURSOR", "COUNT", "4"), "Q", false},
		{walk_args("FT.HYBRID", "sw", "SEARCH", "alpha", "VSIM", "@flat", "$q", "PARAMS", "2", "q", q), "QV", true},
		{walk_args("FT.HYBRID", "sw", "SEARCH", "beta", "VSIM", "@graph", "$q", "KNN", "2", "K", "4", "COMBINE", "LINEAR", "4", "ALPHA", "0.7", "BETA", "0.3", "PARAMS", "2", "q", q), "QV", true},
		{walk_args("FT.HYBRID", "sw", "SEARCH", "gamma", "VSIM", "@flat", "$q", "RANGE", "2", "RADIUS", "0.5", "FILTER", "@g:{t2}", "PARAMS", "2", "q", q), "QV", true},
		{walk_args("FT.HYBRID", "sw", "SEARCH", "alpha", "VSIM", "@flat", "$q", "COMBINE", "RRF", "4", "WINDOW", "10", "CONSTANT", "60", "LOAD", "2", "@__key", "@name", "LIMIT", "0", "5", "PARAMS", "2", "q", q), "QV", true},
		{walk_args("FT.HYBRID", "sw", "SEARCH", "alpha", "VSIM", "@flat", "$q", "WITHCURSOR", "COUNT", "2", "PARAMS", "2", "q", q), "QV", false},
	}
	out := make([]Walk_Form, len(forms), context.temp_allocator)
	copy(out, forms[:])
	return out
}

@(private = "file")
walk_label :: proc(t: ^testing.T, text: string) -> lb.Id {
	marking, failure := lb.parse(&label_scheme, text)
	testing.expectf(t, failure.error == .None, "%s: %v", text, failure.error)
	id, interned := access_intern(marking)
	testing.expectf(t, interned, "%s was not interned", text)
	return id
}

@(private = "file")
walk_marking :: proc(level: string, compartments: int) -> string {
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, level)
	separator := "//"
	for name, i in walk_compartments {
		if compartments & (1 << uint(i)) != 0 {
			strings.write_string(&out, separator)
			strings.write_string(&out, name)
			separator = "/"
		}
	}
	return strings.to_string(out)
}

@(private = "file")
walk_document :: proc(scope: ow.Scope, key: string, i: int) {
	fields := walk_fields(i)
	h := ht.create()
	for at := 0; at + 1 < len(fields); at += 2 {
		ht.set(h, transmute([]u8)fields[at], transmute([]u8)fields[at + 1])
	}
	holder := new(Db, context.temp_allocator)
	holder.label, holder.owner = scope.label, scope.owner
	search_hash_changed(holder, transmute([]u8)key, h)
	ht.destroy(h)
}

@(private = "file")
walk_fill :: proc(w: ^Walk_Setup, scope: ow.Scope, tag: string, hidden := false) {
	for i in 0 ..< WALK_SCOPED_DOCUMENTS {
		walk_document(scope, fmt.tprintf("sw:%s:%d", tag, i), i)
	}
	if part := w.index.partitions[scope]; hidden && part != nil {
		append(&w.hidden, &part.data)
	}
}

@(private = "file")
walk_setup_open :: proc(t: ^testing.T, w: ^Walk_Setup, mode: Walk_Mode) -> bool {
	if len(dbs) == 0 {
		db_init()
	}
	w.mode = mode
	db_cur = &dbs[0]
	w.c = Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 22}
	w.c.wbuf = cast([^]u8)runtime.heap_alloc(w.c.wcap)
	w.hidden = make([dynamic]^fi.Index, context.temp_allocator)
	if mode == .Plain {
		db_flush_all()
		testing.expect_value(t, set_test_call(&w.c, cmd_ft_create, walk_schema[:]), "+OK\r\n")
		for i in 0 ..< WALK_DOCUMENTS {
			args := make([dynamic]string, context.temp_allocator)
			append(&args, "HSET", fmt.tprintf("sw:%d", i))
			append(&args, ..walk_fields(i))
			db_cur = w.c.db
			set_test_call(&w.c, cmd_hset, args[:])
		}
		w.reader = ow.SHARED_BOTTOM
		w.index = search_find("sw", w.reader)
		return w.index != nil
	}
	w.kept_labels, w.kept_owners, w.kept_scheme, w.kept_access, w.kept_parts = labels_on, owners_on, label_scheme_runtime, access, label_dbs
	access_init()
	lb.config_destroy(&label_scheme)
	label_table_drop()
	lb.config_init(&label_scheme)
	for name in ([]string{"U", "C", "S"}) {
		testing.expect_value(t, lb.config_add_level(&label_scheme, name), lb.Config_Error.None)
	}
	lb.table_init(&label_table)
	access_scheme_changed()
	labels_on, owners_on, label_scheme_runtime = true, mode == .Owners, true
	access = {}
	if label_dbs == nil {
		label_dbs = make([]Label_Db, len(dbs))
	}
	spec, problem := search_create_parse(walk_argv(walk_schema[:]))
	testing.expect_value(t, problem, "")
	if problem != "" {
		return false
	}
	w.index = search_index_create("sw", ow.SHARED_BOTTOM, spec, false)
	low, middle, high := walk_label(t, "U"), walk_label(t, "C"), walk_label(t, "S")
	if mode == .Labels {
		w.reader = {middle, ow.SHARED}
		walk_fill(w, {low, ow.SHARED}, "u")
		walk_fill(w, {middle, ow.SHARED}, "c")
		walk_fill(w, {high, ow.SHARED}, "s", true)
	} else {
		holder, other := ow.Owner(9_420_001), ow.Owner(9_420_002)
		w.reader = {low, holder}
		walk_fill(w, {low, ow.SHARED}, "shared")
		walk_fill(w, {low, holder}, "mine")
		walk_fill(w, {low, other}, "theirs", true)
		walk_fill(w, {high, holder}, "above", true)
	}
	access = Access{id = w.reader.label, vis = access_visibility(w.reader.label), owner = w.reader.owner}
	testing.expectf(t, len(w.index.partitions) == WALK_VISIBLE_PARTITIONS + len(w.hidden), "%v: %d partitions for %d hidden ones", mode, len(w.index.partitions), len(w.hidden))
	return true
}

@(private = "file")
walk_setup_close :: proc(w: ^Walk_Setup) {
	if w.mode == .Plain {
		w.c.db = &dbs[0]
		db_cur = w.c.db
		set_test_call(&w.c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "sw"})
		ft_cursor_shutdown()
		db_flush_all()
	} else {
		if w.index != nil {
			search_index_drop(w.index, false)
		}
		ft_cursor_shutdown()
		if w.kept_parts == nil {
			delete(label_dbs)
		}
		label_dbs = w.kept_parts
		labels_on, owners_on, label_scheme_runtime, access = w.kept_labels, w.kept_owners, w.kept_scheme, w.kept_access
		lb.config_destroy(&label_scheme)
		label_table_drop()
		lb.config_default(&label_scheme)
		lb.table_init(&label_table)
		access_scheme_changed()
	}
	runtime.heap_free(w.c.wbuf)
}

@(private = "file")
walk_prepare :: proc(c: ^Conn, args: []string, plan: ^Search_Walk_Plan) -> bool {
	argv := walk_argv(args)
	c.wlen, c.wpos = 0, 0
	switch args[0] {
	case "FT.SEARCH":
		p: FT_Search_Prepared
		defer ft_search_close(&p)
		return ft_search_prepare(c, argv, &p, plan)
	case "FT.AGGREGATE":
		p: FT_Aggregate_Prepared
		defer ft_aggregate_close(&p)
		return ft_aggregate_prepare(c, argv, &p, plan)
	case "FT.HYBRID":
		p: FT_Hybrid_Prepared
		defer ft_hybrid_close(&p)
		return ft_hybrid_prepare(c, argv, &p, plan)
	}
	return false
}

@(private = "file")
walk_run :: proc(c: ^Conn, args: []string, walker: ^Search_Walker, plan: ^Search_Walk_Plan) -> string {
	argv := walk_argv(args)
	c.wlen, c.wpos = 0, 0
	switch args[0] {
	case "FT.SEARCH":
		ft_search_command(c, argv, walker, plan)
	case "FT.AGGREGATE":
		ft_aggregate_command(c, argv, walker, plan)
	case "FT.HYBRID":
		ft_hybrid_command(c, argv, walker, plan)
	}
	return strings.clone(string(c.wbuf[:c.wlen]), context.temp_allocator)
}

@(private = "file")
walk_handler_reply :: proc(c: ^Conn, args: []string) -> string {
	handler: Command_Proc = cmd_ft_search
	switch args[0] {
	case "FT.AGGREGATE":
		handler = cmd_ft_aggregate
	case "FT.HYBRID":
		handler = cmd_ft_hybrid
	}
	return strings.clone(set_test_call(c, handler, args), context.temp_allocator)
}

@(private = "file")
walk_stable :: proc(reply: string) -> string {
	if at := strings.index(reply, "execution_time"); at >= 0 {
		return reply[:at]
	}
	return reply
}

@(private = "file")
walk_letters :: proc(walks: []Search_Walk_Request) -> string {
	letters := [Search_Walk_Kind]u8{.Query = 'Q', .Probe = 'P', .Direct = 'D', .Vector = 'V', .Highlight = 'H'}
	out := make([]u8, len(walks), context.temp_allocator)
	for walk, i in walks {
		out[i] = letters[walk.kind]
	}
	return string(out)
}

@(private = "file")
walk_expected :: proc(w: ^Walk_Setup, form: Walk_Form) -> string {
	if w.mode == .Plain {
		return form.kinds
	}
	out := make([dynamic]u8, context.temp_allocator)
	for _ in 0 ..< WALK_VISIBLE_PARTITIONS {
		append(&out, 'Q')
	}
	if form.args[0] == "FT.HYBRID" {
		for _ in 0 ..< WALK_VISIBLE_PARTITIONS {
			append(&out, 'V')
		}
	}
	return string(out[:])
}

@(private = "file")
walk_matches :: proc(t: ^testing.T, w: ^Walk_Setup, name: []string, plan: ^Search_Walk_Plan, walks: []Search_Walk_Request) {
	testing.expectf(t, plan.index == w.index && plan.age == w.index.age && plan.config == ft_config_generation, "%v %v: the plan names another index or configuration", w.mode, name)
	at := 0
	for &planned in plan.walks {
		for at < len(walks) && walks[at].kind == .Highlight {
			at += 1
		}
		if at < len(walks) && search_walk_same(&planned, &walks[at]) && planned.parsed == walks[at].parsed {
			at += 1
			continue
		}
		testing.expectf(t, planned.optional, "%v %v: the planned %v walk of partition %d is not the next walk issued", w.mode, name, planned.kind, planned.ordinal)
	}
	for at < len(walks) && walks[at].kind == .Highlight {
		at += 1
	}
	testing.expectf(t, at == len(walks), "%v %v: %d issued walks were not planned", w.mode, name, len(walks) - at)
}

@(private = "file")
walk_visible :: proc(t: ^testing.T, w: ^Walk_Setup, name: []string, plan: ^Search_Walk_Plan) {
	visible := 1 if w.mode == .Plain else WALK_VISIBLE_PARTITIONS
	testing.expectf(t, len(plan.parts) == visible, "%v %v: the plan lists %d partitions of %d", w.mode, name, len(plan.parts), visible)
	for part in plan.parts {
		for hidden in w.hidden {
			testing.expectf(t, part.data != hidden, "%v %v: the plan names a hidden partition", w.mode, name)
		}
		seen := false
		for scope, held in w.index.partitions {
			if &held.data == part.data {
				seen = w.mode == .Plain || scope_sees(w.reader, scope)
			}
		}
		testing.expectf(t, seen, "%v %v: the plan names a partition the reader cannot see", w.mode, name)
	}
	for walk in plan.walks {
		testing.expectf(t, walk.ordinal >= 0 && walk.ordinal < len(plan.parts), "%v %v: a %v walk reads partition %d of %d", w.mode, name, walk.kind, walk.ordinal, len(plan.parts))
	}
}

@(private = "file")
walk_issue :: proc(t: ^testing.T, w: ^Walk_Setup, form: Walk_Form) {
	name := form.args[:3]
	search_walk_work_take()
	plain := walk_handler_reply(&w.c, form.args)
	plain_work := search_walk_work_take()
	walker := Search_Walker{walks = make([dynamic]Search_Walk_Request, context.temp_allocator)}
	plan: Search_Walk_Plan
	recorded := walk_run(&w.c, form.args, &walker, &plan)
	recorded_work := search_walk_work_take()
	testing.expectf(t, len(recorded) > 0 && recorded[0] != '-', "%v %v answered %q", w.mode, name, recorded)
	if form.stable {
		testing.expectf(t, walk_stable(recorded) == walk_stable(plain), "%v %v: the recording walker changed the reply\nplain:     %q\nrecording: %q", w.mode, name, plain, recorded)
	}
	testing.expectf(t, plain_work.walk == recorded_work.walk, "%v %v: the recording walker did other index work: %v against %v", w.mode, name, recorded_work.walk, plain_work.walk)
	walk_matches(t, w, name, &plan, walker.walks[:])
	issued, expected := walk_letters(walker.walks[:]), walk_expected(w, form)
	testing.expectf(t, issued == expected, "%v %v issued the walks %q, expected %q", w.mode, name, issued, expected)
	walk_visible(t, w, name, &plan)
}

@(test)
two_prepares_of_one_request_plan_the_same_walks :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in Walk_Mode {
		w: Walk_Setup
		opened := walk_setup_open(t, &w, mode)
		testing.expectf(t, opened, "%v: the fixture did not open", mode)
		if opened {
			search_walk_work_take()
			for form in walk_forms() {
				first, second: Search_Walk_Plan
				prepared := walk_prepare(&w.c, form.args, &first)
				again := walk_prepare(&w.c, form.args, &second)
				name := form.args[:3]
				testing.expectf(t, prepared && again, "%v %v: prepare answered %q", mode, name, string(w.c.wbuf[:w.c.wlen]))
				testing.expectf(t, w.c.wlen == 0, "%v %v: a successful prepare wrote a reply", mode, name)
				testing.expectf(t, len(first.walks) > 0 && first.index == w.index, "%v %v planned no walk of the index", mode, name)
				testing.expectf(t, search_walk_plans_same(&first, &second), "%v %v: two prepares planned different walks", mode, name)
				walk_visible(t, &w, name, &first)
			}
			taken := search_walk_work_take()
			testing.expectf(t, taken.walk == fi.Walk_Work{}, "%v: preparing walked an index: %v", mode, taken.walk)
			before, after: Search_Walk_Plan
			args := walk_forms()[0].args
			testing.expect(t, walk_prepare(&w.c, args, &before))
			testing.expect_value(t, ft_config_set(.Timeout, transmute([]u8)fmt.tprintf("%d", ft_config_numbers[.Timeout])), "")
			testing.expect(t, walk_prepare(&w.c, args, &after))
			testing.expectf(t, after.config == before.config + 1 && !search_walk_plans_same(&before, &after), "%v: an FT.CONFIG SET left the plan's configuration generation alone", mode)
		}
		walk_setup_close(&w)
	}
}

@(test)
every_accepted_ft_config_change_moves_the_plan_generation :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	kept, kept_scorer := ft_config_numbers, ft_config_scorer
	for option in FT_Config_Option {
		value := fi.scorer_name(ft_config_scorer) if option == .Scorer else fmt.tprintf("%d", ft_config_numbers[option])
		before := ft_config_generation
		testing.expect_value(t, ft_config_set(option, transmute([]u8)value), "")
		testing.expectf(t, ft_config_generation == before + 1, "setting %v moved the generation by %d", option, ft_config_generation - before)
		testing.expectf(t, ft_config_numbers == kept && ft_config_scorer == kept_scorer, "setting %v to its own value changed a setting", option)
		testing.expectf(t, ft_config_set(option, transmute([]u8)string("not a value")) != "", "%v accepted a value it should refuse", option)
		testing.expectf(t, ft_config_generation == before + 1, "a refused %v moved the generation", option)
	}
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 16}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer runtime.heap_free(c.wbuf)
	settled := ft_config_generation
	set_test_call(&c, cmd_ft_config, []string{"FT.CONFIG", "GET", "*"})
	set_test_call(&c, cmd_ft_config, []string{"FT.CONFIG", "HELP", "TIMEOUT"})
	testing.expect_value(t, ft_config_generation, settled)
	timeout := fmt.tprintf("%d", ft_config_numbers[.Timeout])
	testing.expect_value(t, set_test_call(&c, cmd_ft_config, []string{"FT.CONFIG", "SET", "TIMEOUT", timeout}), "+OK\r\n")
	testing.expect_value(t, ft_config_generation, settled + 1)
}

@(test)
the_planned_walks_are_the_walks_finish_issues :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in Walk_Mode {
		w: Walk_Setup
		opened := walk_setup_open(t, &w, mode)
		testing.expectf(t, opened, "%v: the fixture did not open", mode)
		if opened {
			for resp in ([]u8{2, 3}) {
				w.c.resp = resp
				for form in walk_forms() {
					walk_issue(t, &w, form)
				}
			}
		}
		walk_setup_close(&w)
	}
}

@(test)
a_plan_over_many_partitions_grows_with_their_number_and_keeps_their_order :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	w: Walk_Setup
	defer walk_setup_close(&w)
	if !walk_setup_open(t, &w, .Labels) {
		return
	}
	for name in walk_compartments {
		testing.expect_value(t, lb.config_add_compartment(&label_scheme, name), lb.Config_Error.None)
	}
	access_scheme_changed()
	reader := walk_label(t, walk_marking("C", 1 << WALK_COMPARTMENTS - 1))
	held: [3]int
	arenas: [3]cp.Arena
	plans: [3]Search_Walk_Plan
	for &plan, step in plans {
		for i in 1 ..= WALK_MANY_PARTITIONS {
			level, at := "C", i + step * WALK_MANY_PARTITIONS
			if step == 2 {
				level, at = "S", i
			}
			walk_document({walk_label(t, walk_marking(level, at)), ow.SHARED}, fmt.tprintf("sw:%d:%d", step, i), i)
		}
		access = Access{id = reader, vis = access_visibility(reader), owner = ow.SHARED}
		context.temp_allocator = cp.arena_allocator(&arenas[step])
		testing.expect(t, walk_prepare(&w.c, walk_args("FT.SEARCH", "sw", "alpha"), &plan), "the query was refused")
		held[step] = arenas[step].held
	}
	visible := WALK_VISIBLE_PARTITIONS + WALK_MANY_PARTITIONS
	testing.expect(t, len(plans[0].parts) == visible && len(plans[1].parts) == visible + WALK_MANY_PARTITIONS && len(plans[1].walks) == len(plans[1].parts), "the plans do not name every visible partition once")
	testing.expectf(t, 2 * held[1] <= 5 * held[0], "a plan holds %d bytes for %d partitions and %d bytes for %d", held[0], len(plans[0].parts), held[1], len(plans[1].parts))
	testing.expect(t, len(w.index.partitions) == visible + 1 + 2 * WALK_MANY_PARTITIONS && search_walk_plans_same(&plans[1], &plans[2]), "partitions the reader cannot see changed the plan")
	for &arena in arenas {
		cp.arena_destroy(&arena)
	}
}
