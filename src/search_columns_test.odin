package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import dt "doctable"
import fi "ftindex"
import ow "owner"

@(private = "file")
COLUMN_KEYS :: 160

@(private = "file")
COLUMN_FULL :: 1

@(private = "file")
COLUMN_LONG :: 3

@(private = "file")
COLUMN_WIDTH :: 24

@(private = "file")
Column_Twin :: struct {
	bytes: Search_Bytes,
	held:  int,
	quota: int,
	info:  [2]string,
}

@(private = "file")
Column_Shape :: struct {
	name:   string,
	index:  string,
	schema: []string,
	fields: int,
	value:  proc(i, field: int) -> string,
}

@(private = "file")
Column_Rebuilds :: struct {
	part:   rawptr,
	count:  int,
	moved:  int,
	writes: int,
}

@(private = "file")
column_schema := [?]string{
	"SCHEMA", "g", "TAG", "SORTABLE", "g", "AS", "gu", "TAG", "SORTABLE", "UNF", "s", "TEXT", "SORTABLE", "s", "AS", "su", "TEXT", "SORTABLE", "UNF",
	"n", "NUMERIC", "SORTABLE", "k", "AS", "kn", "NUMERIC", "SORTABLE", "NOINDEX", "t", "AS", "tn", "TEXT", "SORTABLE", "NOINDEX", "first", "NUMERIC",
}

@(private = "file")
column_groups := [?]string{"Red", "RED", "red", "blue", "t3", "t2", "Straße", "ÉCOLE", "école"}

@(private = "file")
column_words := [?]string{"pear", "Pear", "fig", "apple pie", "12345", "Fig"}

@(private = "file")
column_numbers := [?]string{"0", "-0", "7", "3.50", "12", "19.25", "1e2", "40", "5", "11"}

@(private = "file")
column_titles := [?]string{"alpha", "alpha beta", "beta gamma", "Gamma"}

@(private = "file")
column_queries := [?]string{"*", "@g:{t3|red}", "@n:[5 20]"}

@(private = "file")
column_full_pipelines := [?][]string{
	{"GROUPBY", "1", "@g", "REDUCE", "COUNT", "0", "AS", "c"},
	{"GROUPBY", "1", "@su", "REDUCE", "SUM", "1", "@n", "AS", "sum", "REDUCE", "TOLIST", "1", "@gu", "AS", "l"},
	{"LOAD", "4", "@g", "@gu", "@s", "@su", "SORTBY", "2", "@n", "ASC", "MAX", "2000"},
	{"SORTBY", "4", "@s", "ASC", "@g", "DESC", "MAX", "2000"},
	{"APPLY", "@n + @kn", "AS", "x", "SORTBY", "2", "@x", "ASC", "MAX", "2000"},
	{"FILTER", "@n > 3", "GROUPBY", "1", "@tn", "REDUCE", "COUNT", "0", "AS", "c"},
}

@(private = "file")
column_late_pipelines := [?][]string{
	{"GROUPBY", "1", "@late", "REDUCE", "COUNT", "0", "AS", "c"},
	{"LOAD", "2", "@late", "@tail", "SORTBY", "2", "@late", "DESC", "MAX", "2000"},
	{"GROUPBY", "1", "@tail", "REDUCE", "SUM", "1", "@late", "AS", "sum"},
	{"FILTER", "exists(@tail)", "SORTBY", "4", "@tail", "ASC", "@n", "DESC", "MAX", "2000"},
}

@(private = "file")
column_fields :: proc(i, v: int) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, "t", column_titles[v % len(column_titles)], "first", fmt.tprintf("%d", v % 4))
	if i % 11 != 0 {
		append(&out, "g", column_groups[(v * 7) % len(column_groups)])
	}
	if i % 19 == COLUMN_LONG {
		append(&out, "s", strings.repeat("L", fi.SORTED_TEXT_MAX + 1 + v % 3, context.temp_allocator))
	} else if i % 7 != 0 {
		append(&out, "s", column_words[(v * 5) % len(column_words)])
	}
	if i % 13 != 0 {
		append(&out, "n", column_numbers[(v * 3) % len(column_numbers)])
	}
	if i % 5 != 0 {
		append(&out, "k", "abc" if i % 17 == 0 else fmt.tprintf("%d", v % 9))
	}
	if i % 3 != 0 {
		append(&out, "late", fmt.tprintf("%d", v % 6), "tail", column_groups[v % len(column_groups)])
	}
	return out[:]
}

@(private = "file")
column_write :: proc(s: ^Scoped_Test, place: Scoped_Place, key: string, i, v: int) -> string {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "HSET", key)
	append(&args, ..column_fields(i, v))
	return scoped_run(s, place, ..args[:])
}

@(private = "file")
column_lowest :: proc(s: ^Scoped_Test) -> Scoped_Place {
	places := scoped_places[s.mode]
	return places[len(places) - 1]
}

@(private = "file")
column_create :: proc(t: ^testing.T, s: ^Scoped_Test, name: string, schema: []string) -> ^Search_Index {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "FT.CREATE", name, "PREFIX", "1", fmt.tprintf("%s:", name))
	append(&args, ..schema)
	testing.expect_value(t, scoped_run(s, column_lowest(s), ..args[:]), "+OK\r\n")
	index := search_find(name, ow.SHARED_BOTTOM)
	testing.expectf(t, index != nil, "%v: the index %s is missing", s.mode, name)
	return index
}

@(private = "file")
column_close :: proc(s: ^Scoped_Test) {
	if s.opened {
		for name in ([]string{"co", "cf", "cj", "cn", "ci", "cl"}) {
			if index := search_find(name, ow.SHARED_BOTTOM); index != nil {
				search_index_drop(index, false)
			}
		}
	}
	scoped_close(s)
}

@(private = "file")
column_scope :: proc(t: ^testing.T, s: ^Scoped_Test, index: ^Search_Index, place: Scoped_Place) -> (scope: ow.Scope, known: bool) {
	key := fmt.tprintf("%s:mark", index.name)
	scoped_run(s, place, "HSET", key, "mark", "1")
	for at, part in index.partitions {
		if _, held := fi.lookup(&part.data, key); held {
			scope, known = at, true
		}
	}
	scoped_run(s, place, "DEL", key)
	testing.expectf(t, known, "%v: no partition holds a document written at %v", s.mode, place)
	return
}

@(private = "file")
column_charge :: proc(part: ^Search_Partition) -> int {
	pages := (dt.count(&part.data.docs) + dt.PAGE_SIZE - 1) / dt.PAGE_SIZE
	return search_part_charge_bytes(part)[.Documents] - part.base[.Documents] - part.content[.Documents] - pages * (48 << 10)
}

@(private = "file")
column_expected :: proc(documents: int) -> int {
	groups := make(map[string]bool, context.temp_allocator)
	words := make(map[string]bool, context.temp_allocator)
	titles := make(map[string]bool, context.temp_allocator)
	for i in 0 ..< documents {
		fields := column_fields(i, i)
		for at := 0; at < len(fields); at += 2 {
			name, value := fields[at], fields[at + 1]
			if len(value) > 256 {
				continue
			}
			switch name {
			case "g":
				groups[value] = true
			case "s":
				words[value] = true
			case "t":
				titles[value] = true
			}
		}
	}
	bytes := 7 * 16 * documents
	for value in groups {
		bytes += 2 * (256 + 4 * len(value))
	}
	for value in words {
		bytes += 2 * (256 + 4 * len(value))
	}
	for value in titles {
		bytes += 256 + 4 * len(value)
	}
	return bytes
}

@(private = "file")
column_figure :: proc(reply, name: string) -> string {
	at := strings.index(reply, name)
	if at < 0 {
		return ""
	}
	lines := strings.split_n(reply[at:], "\r\n", 4, context.temp_allocator)
	return lines[2] if len(lines) == 4 else ""
}

@(private = "file")
column_twin :: proc(s: ^Scoped_Test, index: ^Search_Index, place: Scoped_Place, scope: ow.Scope) -> (twin: Column_Twin) {
	part := index.partitions[scope]
	if part == nil {
		return
	}
	info := scoped_run(s, place, "FT.INFO", index.name)
	twin.bytes, twin.held, twin.quota = search_part_charge_bytes(part), part.held, search_scope_charged(scope)
	twin.info = {column_figure(info, "doc_table_size_mb"), column_figure(info, "total_index_memory_sz_mb")}
	return
}

@(test)
scoped_partitions_keep_sortable_columns :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in Scoped_Mode {
		s: Scoped_Test
		if scoped_open(t, &s, mode) {
			places := scoped_places[mode]
			index := column_create(t, &s, "co", column_schema[:])
			testing.expect_value(t, scoped_run(&s, column_lowest(&s), "FT.CREATE", "cj", "ON", "JSON", "PREFIX", "1", "cj:", "SCHEMA", "$.n", "AS", "n", "NUMERIC", "SORTABLE", "$.g", "AS", "g", "TAG", "SORTABLE"), "+OK\r\n")
			for i in 0 ..< 40 {
				for place, at in places {
					column_write(&s, place, fmt.tprintf("co:%d", i), i, i + at)
				}
				free_all(context.temp_allocator)
			}
			for place in places {
				got := scoped_run(&s, place, "JSON.SET", "cj:1", "$", `{"n":1,"g":"red"}`)
				testing.expectf(t, got == "+OK\r\n", "%v at %v: %q", mode, place, got)
			}
			testing.expect_value(t, len(index.partitions), len(places))
			for _, part in index.partitions {
				if !testing.expectf(t, part.data.sorted != nil, "%v: a partition has no columns", mode) {
					continue
				}
				for &field, i in part.data.definition.fields {
					column := fi.sorted_column(&part.data, i)
					testing.expectf(t, (column != nil) == field.sortable, "%v: %s, sortable %v, has a column %v", mode, field.name, field.sortable, column != nil)
					if column != nil && field.source != "s" {
						testing.expectf(t, fi.sorted_complete(&part.data, column), "%v: %s knows %d of %d documents", mode, field.name, column.known, dt.count(&part.data.docs))
					}
				}
			}
			objects := search_find("cj", ow.SHARED_BOTTOM)
			testing.expect(t, objects != nil && len(objects.partitions) == len(places))
			if objects != nil {
				for _, part in objects.partitions {
					testing.expectf(t, part.data.sorted == nil, "%v: a JSON partition has columns", mode)
				}
			}
			own, known := column_scope(t, &s, index, places[0])
			scoped_run(&s, places[0], "PEXPIRE", "co:1", "1000")
			srv.now_ms += 2000
			view: Search_Query_View
			if known && testing.expect(t, search_query_view_open(&view, index, own, i64(0))) {
				copies := 0
				for &snapshot, i in view.snapshots {
					if snapshot.data.allocator.procedure == nil {
						continue
					}
					copies += 1
					data := view.view.indexes[i]
					testing.expectf(t, data == &snapshot.data && data.sorted != nil, "%v: a snapshot has no columns", mode)
					testing.expect_value(t, dt.count(&data.docs), 39)
					testing.expect(t, fi.sorted_complete(data, fi.sorted_column(data, 0)))
				}
				testing.expect_value(t, copies, 1)
			}
			search_query_view_close(&view)
		}
		column_close(&s)
	}
}

@(test)
column_charges_follow_only_own_content :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in Scoped_Mode {
		s: Scoped_Test
		if scoped_open(t, &s, mode) {
			own, hidden := scoped_readers[mode][0], scoped_hidden[mode]
			index := column_create(t, &s, "co", column_schema[:])
			scope, known := column_scope(t, &s, index, own)
			if !known {
				column_close(&s)
				continue
			}
			testing.expect_value(t, column_charge(index.partitions[scope]), 0)
			for i in 0 ..< COLUMN_KEYS {
				column_write(&s, own, fmt.tprintf("co:%d", i), i, i)
			}
			part := index.partitions[scope]
			want := column_twin(&s, index, own, scope)
			testing.expect_value(t, column_charge(part), column_expected(COLUMN_KEYS))
			testing.expect_value(t, want.held, search_charge_sum(want.bytes))
			testing.expect(t, want.info[0] != "" && want.info[1] != "")
			for i in 0 ..< COLUMN_KEYS {
				key := fmt.tprintf("co:%d", i + i % 2 * COLUMN_KEYS)
				column_write(&s, hidden, key, COLUMN_FULL, i)
				scoped_run(&s, hidden, "HSET", key, "g", fmt.tprintf("hidden%d", i), "s", fmt.tprintf("Hidden %d", i))
				if i % 3 == 0 {
					scoped_run(&s, hidden, "DEL", key)
				}
			}
			testing.expectf(t, len(index.partitions) == 2, "%v: %d partitions", mode, len(index.partitions))
			testing.expectf(t, column_twin(&s, index, own, scope) == want, "%v: documents of another scope moved a figure", mode)
			for step in ([3]int{7, 3, 0}) {
				for i := COLUMN_KEYS - 1; i >= 0; i -= 1 {
					key := fmt.tprintf("co:%d", (i * 37) % COLUMN_KEYS)
					at := (i * 37) % COLUMN_KEYS
					if step == 3 && at % 4 == 0 {
						scoped_run(&s, own, "DEL", key)
					}
					column_write(&s, own, key, at, at + step)
				}
				got := column_twin(&s, index, own, scope)
				if step == 7 {
					for i := COLUMN_KEYS - 1; i >= 0; i -= 1 {
						column_write(&s, own, fmt.tprintf("co:%d", i), i, i)
					}
					got = column_twin(&s, index, own, scope)
				}
				if step != 3 {
					testing.expectf(t, got == want, "%v, %d: the same documents in another order are charged otherwise\nwant: %v\ngot:  %v", mode, step, want, got)
				}
			}
			scoped_run(&s, own, "HSET", "co:1", "g", "a new value")
			moved := column_twin(&s, index, own, scope)
			testing.expectf(t, moved.held > want.held && moved.quota > want.quota && moved.info[0] != want.info[0], "%v: a value of the scope itself moved nothing", mode)
		}
		column_close(&s)
		free_all(context.temp_allocator)
	}
}

@(test)
column_charges_survive_reload_and_compaction :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in Scoped_Mode {
		s: Scoped_Test
		if scoped_open(t, &s, mode) {
			places := scoped_places[mode]
			index := column_create(t, &s, "co", column_schema[:])
			for _ in 0 ..< 3000 {
				i := walk_next(&s.random, COLUMN_KEYS)
				place, key := places[walk_next(&s.random, len(places))], fmt.tprintf("co:%d", i)
				if walk_next(&s.random, 4) == 0 {
					scoped_run(&s, place, "DEL", key)
				} else {
					column_write(&s, place, key, i, walk_next(&s.random, 1000))
				}
				free_all(context.temp_allocator)
			}
			for place, at in places {
				column_write(&s, place, fmt.tprintf("co:own%d", at), COLUMN_FULL, at)
			}
			want := make(map[ow.Scope]Search_Bytes, context.temp_allocator)
			for scope, part in index.partitions {
				if dt.count(&part.data.docs) > 0 {
					want[scope] = search_part_charge_bytes(part)
				}
			}
			testing.expect_value(t, len(want), len(places))
			for step in ([3]string{"a reload", "a compaction", "a second reload"}) {
				if step == "a compaction" {
					search_rebuild_schema(index, len(index.spec.definition.fields), true)
				} else {
					search_rebuild_db0()
				}
				for scope, bytes in want {
					part := index.partitions[scope]
					if testing.expectf(t, part != nil, "%v: %s lost a partition", mode, step) {
						testing.expectf(t, search_part_charge_bytes(part) == bytes && part.held == search_charge_sum(bytes), "%v: %s moved the charge\nwant: %v\ngot:  %v", mode, step, bytes, search_part_charge_bytes(part))
					}
				}
			}
		}
		column_close(&s)
	}
}

@(private = "file")
column_value_short :: proc(i, field: int) -> string {
	return fmt.tprintf("A%X", i * 7 + field)
}

@(private = "file")
column_value_long :: proc(i, field: int) -> string {
	return fmt.tprintf("%s%08d", strings.repeat("\u023a", 124, context.temp_allocator), i * 7 + field)
}

@(private = "file")
column_value_shared :: proc(i, field: int) -> string {
	return "Red"
}

@(private = "file")
column_value_number :: proc(i, field: int) -> string {
	return fmt.tprintf("%d", i + field)
}

@(private = "file")
column_wide_schema :: proc(kind: string) -> []string {
	out := make([dynamic]string)
	append(&out, "SCHEMA")
	for i in 0 ..< COLUMN_WIDTH {
		append(&out, fmt.aprintf("f%d", i), kind, "SORTABLE", "NOINDEX")
	}
	return out[:]
}

@(private = "file")
column_wide_free :: proc(schema: []string) {
	for i in 0 ..< COLUMN_WIDTH {
		delete(schema[1 + 4 * i])
	}
	delete(schema)
}

@(private = "file")
column_step :: proc(t: ^testing.T, index: ^Search_Index, scope: ow.Scope, seen: ^Column_Rebuilds, what: string) -> bool {
	part := index.partitions[scope]
	if !testing.expectf(t, part != nil, "%s: the partition is gone", what) {
		return false
	}
	if seen.part != nil {
		seen.writes += 1
		if seen.part != rawptr(part) {
			seen.count += 1
			seen.moved += dt.count(&part.data.docs)
		}
	}
	seen.part = part
	charge := search_charge_sum(search_part_charge_bytes(part))
	return testing.expectf(t, part.held == charge && !search_charge_warned, "%s: held %d, charge %d, real %d", what, part.held, charge, search_part_real(part))
}

@(private = "file")
column_shape_follow :: proc(t: ^testing.T, s: ^Scoped_Test, shape: ^Column_Shape) {
	DOCUMENTS :: 420
	own := scoped_readers[s.mode][0]
	index := column_create(t, s, shape.index, shape.schema)
	scope, known := column_scope(t, s, index, own)
	if !known {
		return
	}
	seen: Column_Rebuilds
	write :: proc(s: ^Scoped_Test, shape: ^Column_Shape, own: Scoped_Place, i, v: int) {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, "HSET", fmt.tprintf("%s:%d", shape.index, i))
		for field in 0 ..< shape.fields {
			append(&args, fmt.tprintf("f%d", field), shape.value(v, field))
		}
		scoped_run(s, own, ..args[:])
	}
	what := fmt.aprintf("%v, %s", s.mode, shape.name)
	defer delete(what)
	for i in 0 ..< DOCUMENTS {
		write(s, shape, own, i, i)
		if !column_step(t, index, scope, &seen, what) {
			return
		}
		free_all(context.temp_allocator)
	}
	for round in 0 ..< 3 * DOCUMENTS {
		write(s, shape, own, walk_next(&s.random, DOCUMENTS), DOCUMENTS + round)
		if !column_step(t, index, scope, &seen, what) {
			return
		}
		free_all(context.temp_allocator)
	}
	for i in 0 ..< DOCUMENTS - 1 {
		scoped_run(s, own, "DEL", fmt.tprintf("%s:%d", shape.index, i))
		if !column_step(t, index, scope, &seen, what) {
			return
		}
		free_all(context.temp_allocator)
	}
	for round in 0 ..< 2 * DOCUMENTS {
		write(s, shape, own, DOCUMENTS - 1, round)
		if !column_step(t, index, scope, &seen, what) {
			return
		}
		free_all(context.temp_allocator)
	}
	testing.expectf(t, seen.count <= 4 + seen.writes / 16, "%s: %d rebuilds in %d writes", what, seen.count, seen.writes)
	testing.expectf(t, seen.moved <= DOCUMENTS + 8 * seen.writes, "%s: %d documents indexed again in %d writes", what, seen.moved, seen.writes)
}

@(test)
a_rebuilt_partition_stays_below_its_charge :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	tags, texts, numbers := column_wide_schema("TAG"), column_wide_schema("TEXT"), column_wide_schema("NUMERIC")
	defer column_wide_free(tags)
	defer column_wide_free(texts)
	defer column_wide_free(numbers)
	single := []string{"SCHEMA", "f0", "NUMERIC", "SORTABLE", "NOINDEX"}
	indexed := []string{"SCHEMA", "f0", "TAG", "SORTABLE", "f1", "TEXT", "SORTABLE", "f2", "TAG", "SORTABLE", "NOINDEX"}
	warned := search_charge_warned
	defer search_charge_warned = warned
	for mode in Scoped_Mode {
		s: Scoped_Test
		search_charge_warned = false
		if scoped_open(t, &s, mode) {
			shapes := [?]Column_Shape{
				{"many short tags", "co", tags, COLUMN_WIDTH, column_value_short},
				{"many long texts", "cf", texts, COLUMN_WIDTH, column_value_long},
				{"many numbers", "cn", numbers, COLUMN_WIDTH, column_value_number},
				{"one number", "ci", single, 1, column_value_number},
				{"indexed values", "cl", indexed, 3, column_value_short},
				{"one shared value", "co", tags, COLUMN_WIDTH, column_value_shared},
			}
			for &shape in shapes {
				column_shape_follow(t, &s, &shape)
				if index := search_find(shape.index, ow.SHARED_BOTTOM); index != nil {
					search_index_drop(index, false)
				}
				free_all(context.temp_allocator)
			}
		}
		column_close(&s)
	}
}

@(test)
labels_off_columns_and_charges_are_unchanged :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 20}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer {
		set_test_call(&c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "co"})
		ft_cursor_shutdown()
		db_flush_all()
		stats_reset()
		runtime.heap_free(c.wbuf)
		search_work, ft_direct_work = {}, {}
	}
	create := make([dynamic]string, context.temp_allocator)
	append(&create, "FT.CREATE", "co", "PREFIX", "1", "co:")
	append(&create, ..column_schema[:])
	testing.expect_value(t, set_test_call(&c, cmd_ft_create, create[:]), "+OK\r\n")
	for i in 0 ..< COLUMN_KEYS {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, "HSET", fmt.tprintf("co:%d", i))
		append(&args, ..column_fields(COLUMN_FULL, i))
		set_test_call(&c, cmd_hset, args[:])
	}
	index := search_find("co", ow.SHARED_BOTTOM)
	if !testing.expect(t, index != nil && len(index.partitions) == 1) {
		return
	}
	part := index.partitions[ow.SHARED_BOTTOM]
	if !testing.expect(t, part != nil && part.data.sorted != nil) {
		return
	}
	testing.expect(t, part.sorted.bytes > 0)
	testing.expect_value(t, column_charge(part), part.sorted.bytes)
	search_work, ft_direct_work = {}, {}
	for pipeline in column_full_pipelines {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, "FT.AGGREGATE", "co", "*")
		append(&args, ..pipeline)
		append(&args, "TIMEOUT", "0")
		reply := set_test_call(&c, cmd_ft_aggregate, args[:])
		testing.expectf(t, len(reply) > 0 && reply[0] != '-', "%v answered %q", args[:], reply)
	}
	testing.expect_value(t, search_work[.Documents], 0)
	testing.expect_value(t, search_work[.Fields], 0)
	testing.expect(t, ft_direct_work[.Planned] > 0)
	entries := search_work[.Entries]
	set_test_call(&c, cmd_ft_aggregate, []string{"FT.AGGREGATE", "co", "*", "GROUPBY", "1", "@g", "REDUCE", "SUM", "1", "@first", "AS", "sum"})
	testing.expect(t, search_work[.Entries] > entries)
}

@(private = "file")
column_ask :: proc(s: ^Scoped_Test, reader: Scoped_Place, args: []string, whole: bool) -> (reply: string, work: [Search_Work_Kind]int) {
	saved := search_work_whole
	search_work_whole = whole
	search_work = {}
	reply = scoped_run(s, reader, ..args)
	work = search_work
	search_work_whole = saved
	search_work = {}
	return
}

@(private = "file")
column_pages :: proc(s: ^Scoped_Test, reader: Scoped_Place, args: []string, whole: bool) -> string {
	out := strings.builder_make(context.temp_allocator)
	reply, _ := column_ask(s, reader, args, whole)
	body, id := order_cursor_id(reply)
	strings.write_string(&out, body)
	for pages := 0; id != 0 && pages < 200; pages += 1 {
		reply, _ = column_ask(s, reader, []string{"FT.CURSOR", "READ", args[1], fmt.tprintf("%d", id)}, whole)
		body, id = order_cursor_id(reply)
		strings.write_string(&out, "|")
		strings.write_string(&out, body)
	}
	return strings.to_string(out)
}

@(private = "file")
column_compare :: proc(t: ^testing.T, s: ^Scoped_Test, pipelines: [][]string, label: string) -> bool {
	for reader in scoped_readers[s.mode] {
		for query in column_queries {
			for pipeline, which in pipelines {
				args := make([dynamic]string, context.temp_allocator)
				append(&args, "FT.AGGREGATE", "co", query)
				append(&args, ..pipeline)
				append(&args, "TIMEOUT", "0")
				whole, _ := column_ask(s, reader, args[:], true)
				part, _ := column_ask(s, reader, args[:], false)
				if whole != part || len(part) == 0 {
					testing.expectf(t, false, "seed %d, %v, %s: replies at %v differ for %v\nwhole: %q\npart:  %q", WALK_TEST_SEED, s.mode, label, reader, args[:], whole, part)
					return false
				}
				if which % 4 == 0 {
					append(&args, "WITHCURSOR", "COUNT", "7")
					if column_pages(s, reader, args[:], true) != column_pages(s, reader, args[:], false) {
						testing.expectf(t, false, "seed %d, %v, %s: cursor pages at %v differ for %v", WALK_TEST_SEED, s.mode, label, reader, args[:])
						return false
					}
				}
				free_all(context.temp_allocator)
			}
		}
	}
	return true
}

@(private = "file")
column_fill :: proc(s: ^Scoped_Test) {
	places := scoped_places[s.mode]
	upper := len(places) - 1
	for i in 0 ..< COLUMN_KEYS {
		key := fmt.tprintf("co:%d", i)
		for place, at in places {
			switch {
			case i % 4 == 0 && at == i / 4 % upper:
				scoped_run(s, place, "SET", key, "shadow")
			case at == upper || walk_next(&s.random, 3) == 0:
				column_write(s, place, key, i, walk_next(&s.random, 1000))
			}
			column_write(s, place, fmt.tprintf("cf:%d", i), COLUMN_FULL, walk_next(&s.random, 1000))
		}
		free_all(context.temp_allocator)
	}
}

@(private = "file")
column_untouched :: proc(t: ^testing.T, s: ^Scoped_Test) {
	for reader in scoped_readers[s.mode] {
		for pipeline in column_full_pipelines {
			args := make([dynamic]string, context.temp_allocator)
			append(&args, "FT.AGGREGATE", "cf", "*")
			append(&args, ..pipeline)
			append(&args, "TIMEOUT", "0")
			whole, read := column_ask(s, reader, args[:], true)
			part, kept := column_ask(s, reader, args[:], false)
			testing.expectf(t, whole == part && len(part) > 0 && part[0] != '-', "%v: replies at %v differ or fail for %v\nwhole: %q\npart:  %q", s.mode, reader, args[:], whole, part)
			testing.expectf(t, read[.Documents] > 0 && kept[.Documents] == 0 && kept[.Fields] == 0, "%v: %v at %v read %d documents and %d fields, the whole path %d", s.mode, args[:], reader, kept[.Documents], kept[.Fields], read[.Documents])
			free_all(context.temp_allocator)
		}
		_, plain := column_ask(s, reader, []string{"FT.AGGREGATE", "cf", "*", "GROUPBY", "1", "@g", "REDUCE", "SUM", "1", "@first", "AS", "sum"}, false)
		testing.expectf(t, plain[.Documents] > 0 && plain[.Entries] == 0, "%v: a field that is not sortable read %d documents and %d numbers", s.mode, plain[.Documents], plain[.Entries])
	}
}

@(test)
scoped_aggregates_answer_as_the_whole_paths :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in Scoped_Mode {
		s: Scoped_Test
		if scoped_open(t, &s, mode) {
			places := scoped_places[mode]
			lowest := column_lowest(&s)
			column_create(t, &s, "co", column_schema[:])
			column_create(t, &s, "cf", column_schema[:])
			column_fill(&s)
			column_untouched(t, &s)
			good := column_compare(t, &s, ORDER_STORE_PIPELINES[:], "fresh")
			testing.expect_value(t, scoped_run(&s, lowest, "FT.ALTER", "co", "SCHEMA", "ADD", "late", "NUMERIC", "SORTABLE"), "+OK\r\n")
			testing.expect_value(t, scoped_run(&s, lowest, "FT.ALTER", "co", "SKIPINITIALSCAN", "SCHEMA", "ADD", "tail", "TAG", "SORTABLE"), "+OK\r\n")
			for i in 0 ..< COLUMN_KEYS / 4 {
				column_write(&s, places[i % len(places)], fmt.tprintf("co:%d", 1 + 4 * i), 1 + 4 * i, 1000 + i)
			}
			good = good && column_compare(t, &s, column_late_pipelines[:], "added fields")
			for i in 0 ..< COLUMN_KEYS / 4 {
				place := places[i % (len(places) - 1)]
				scoped_run(&s, place, "PEXPIRE", fmt.tprintf("co:%d", 4 * i), "1000")
				scoped_run(&s, places[i % len(places)], "HPEXPIRE", fmt.tprintf("co:%d", 4 * i + 1), "1000", "FIELDS", "2", "g", "n")
				scoped_run(&s, places[i % len(places)], "PEXPIRE", fmt.tprintf("co:%d", 4 * i + 2), "1000")
			}
			free_all(context.temp_allocator)
			good = good && column_compare(t, &s, column_late_pipelines[:], "before the deadlines")
			srv.now_ms += 2000
			good = good && column_compare(t, &s, ORDER_STORE_PIPELINES[:], "after the deadlines")
			good = good && column_compare(t, &s, column_late_pipelines[:], "added fields after the deadlines")
			testing.expect(t, good)
		}
		column_close(&s)
	}
}
