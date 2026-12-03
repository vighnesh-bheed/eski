package main

import "core:fmt"
import "core:log"
import "core:strings"
import "core:testing"
import "jsondoc"
import "rdb"

@(private = "file")
JSON_TEST_ROW :: `{"title":"amber basil cedar","body":"amber delta amber basil ember amber cedar basil gamma amber harbor fennel","tag":"t5","num":4211,"tags":["k2","k6"],"vec":[0.5,-0.25,0.125,0.75,-0.5,0.0625,0.375,-0.875,0.25,-0.125,0.625,0.9375,-0.75,0.1875,-0.3125,0.4375]}`

@(private = "file")
JSON_TEST_USER :: `{"name":"user0000001","age":19,"active":true,"score":1.5,"tags":["alpha","bravo","charlie"],"address":{"city":"delta","zip":"00001"}}`

@(private = "file")
json_test_text :: proc(object: ^Json_Object, space: ^jsondoc.Workspace) -> string {
	text, err := jsondoc.serialize(object.doc.root, {}, space.allocator)
	return text if err == "" else err
}

@(private = "file")
json_test_run :: proc(object: ^Json_Object, space: ^jsondoc.Workspace, op: jsondoc.Operation, args: ..string) -> Json_Counts {
	before := json_counts
	json_execute(object, op, args, 2, space.allocator)
	json_object_settle(object)
	jsondoc.workspace_reset(space)
	after := json_counts
	return {
		after.heap_allocs - before.heap_allocs,
		after.heap_frees - before.heap_frees,
		after.block_allocs - before.block_allocs,
		after.block_frees - before.block_frees,
		after.compactions - before.compactions,
	}
}

@(private = "file")
json_test_args :: proc(buf: ^[24]string, items: ..string) -> []string {
	copy(buf[:], items)
	return buf[:len(items)]
}

@(test)
json_document_written_whole_holds_no_spare_room :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	numbers := strings.builder_make(context.temp_allocator)
	strings.write_string(&numbers, "[")
	for i in 0 ..< 100 {
		fmt.sbprintf(&numbers, "%s%d.5", "," if i > 0 else "", i)
	}
	strings.write_string(&numbers, "]")
	members := strings.builder_make(context.temp_allocator)
	strings.write_string(&members, "{")
	for i in 0 ..< 40 {
		fmt.sbprintf(&members, `%s"member%d":[%d,"%d"]`, "," if i > 0 else "", i, i, i)
	}
	strings.write_string(&members, "}")
	long := strings.builder_make(context.temp_allocator)
	strings.write_string(&long, `{"long":"`)
	for _ in 0 ..< 300 {
		strings.write_byte(&long, 'x')
	}
	strings.write_string(&long, `","short":"y"}`)
	named := strings.builder_make(context.temp_allocator)
	strings.write_string(&named, `{"`)
	for _ in 0 ..< 70000 {
		strings.write_byte(&named, 'n')
	}
	strings.write_string(&named, `":1,"eight888":[1,"b"],"`)
	for _ in 0 ..< 65534 {
		strings.write_byte(&named, 'm')
	}
	strings.write_string(&named, `":2}`)
	texts := [?]string{`1`, `null`, `"a"`, `[]`, `{}`, `[1,2,3]`, `{"a":1}`, JSON_TEST_ROW, JSON_TEST_USER, strings.to_string(numbers), strings.to_string(members), strings.to_string(long), strings.to_string(named)}
	larges := [?]int{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 2}
	for text, i in texts {
		before := json_counts
		object := json_object_new()
		out := json_execute(object, .Set, {"$", text}, 2, space.allocator)
		testing.expect_value(t, out.reply.text, "OK")
		json_object_settle(object)
		idle, _ := json_object_idle(object)
		testing.expect_value(t, idle, 0)
		testing.expect(t, object.chunk != nil && object.chunk.next == nil)
		testing.expect_value(t, object.live, jsondoc.clone_footprint(object.doc.root, JSON_SMALL_BYTES))
		held := jsondoc.held_memory(object.doc.root, json_block_held)
		testing.expect_value(t, object.bytes, size_of(Json_Object) + size_of(Json_Chunk) + held)
		testing.expect_value(t, (json_counts.heap_allocs - before.heap_allocs) - (json_counts.heap_frees - before.heap_frees), 2 + larges[i])
		testing.expect_value(t, json_counts.compactions - before.compactions, 0)
		copy := json_object_dup(object)
		testing.expect_value(t, copy.bytes, object.bytes)
		testing.expect_value(t, json_test_text(copy, &space), json_test_text(object, &space))
		testing.expect(t, json_object_compact(copy))
		testing.expect_value(t, copy.bytes, object.bytes)
		testing.expect_value(t, json_test_text(copy, &space), json_test_text(object, &space))
		json_object_release(copy)
		json_object_release(object)
		testing.expect_value(t, json_counts.heap_allocs - before.heap_allocs, json_counts.heap_frees - before.heap_frees)
		testing.expect_value(t, json_counts.block_allocs - before.block_allocs, json_counts.block_frees - before.block_frees)
		jsondoc.workspace_reset(&space)
	}
}

@(test)
json_edited_document_stays_bounded_and_keeps_its_content :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	before := json_counts
	object := json_object_new()
	plain := jsondoc.init()
	defer jsondoc.destroy(&plain)
	sizes := [?]int{10, 80, 200, 300, 505, 504, 0, 9, 8, 700}
	top := 0
	for round in 0 ..< 4000 {
		op := jsondoc.Operation.Set
		buf: [24]string
		args: []string
		switch round % 16 {
		case 0:
			if round % 112 == 0 {
				args = json_test_args(&buf, "$", JSON_TEST_ROW)
			} else {
				args = json_test_args(&buf, "$.extra", `{"p":[1,2,3],"q":"a string of thirty bytes or so"}`)
			}
		case 1:
			op = .Arr_Append
			args = json_test_args(&buf, "$.tags", `"extra"`, `"more"`, `12345`, `{"deep":[true,null]}`)
		case 2:
			op = .Num_Incr
			args = json_test_args(&buf, "$.num", "3")
		case 3:
			op = .Merge
			args = json_test_args(&buf, "$", fmt.tprintf(`{"tag":"t%d","note":{"a":%d,"b":[%d]}}`, round % 16, round, round))
		case 4:
			op = .Str_Append
			args = json_test_args(&buf, "$.title", `" more"`)
		case 5:
			op = .Arr_Pop
			args = json_test_args(&buf, "$.tags")
		case 6:
			op = .Del
			args = json_test_args(&buf, "$.extra")
		case 7:
			args = json_test_args(&buf, "$.title", `"amber basil cedar"`)
		case 8:
			body := strings.builder_make(context.temp_allocator)
			strings.write_byte(&body, '"')
			for _ in 0 ..< sizes[(round / 16) % len(sizes)] {
				strings.write_byte(&body, 'w')
			}
			strings.write_byte(&body, '"')
			args = json_test_args(&buf, "$.body", strings.to_string(body))
		case 9:
			op = .Arr_Insert
			args = json_test_args(&buf, "$.vec", "3", "1.5", "2.5", `"text"`)
		case 10:
			op = .Arr_Trim
			args = json_test_args(&buf, "$.vec", "0", "15")
		case 11:
			op = .Del
			args = json_test_args(&buf, "$.note")
		case 12:
			op = .Arr_Append
			args = json_test_args(&buf, "$.tags", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15", "16", "17", "18", "19", "20")
		case 13:
			op = .Arr_Trim
			args = json_test_args(&buf, "$.tags", "0", "1")
		case 14:
			if round % 32 == 14 {
				op = .Toggle
				args = json_test_args(&buf, "$.flag")
			} else {
				op = .Clear
				args = json_test_args(&buf, "$.note")
			}
		case 15:
			if round % 64 == 15 {
				args = json_test_args(&buf, "$.flag", "true")
			} else {
				args = json_test_args(&buf, fmt.tprintf("$.m%d", round % 40), fmt.tprintf("%d", round))
			}
		}
		ours := json_execute(object, op, args, 2, space.allocator)
		json_object_settle(object)
		theirs := jsondoc.execute(&plain, op, args, 2, space.allocator)
		testing.expect_value(t, ours.reply.kind, theirs.reply.kind)
		testing.expect_value(t, ours.reply.text, theirs.reply.text)
		testing.expect_value(t, ours.changed, theirs.changed)
		idle, large := json_object_idle(object)
		if !testing.expect(t, idle < JSON_IDLE_BYTES || idle * 2 <= object.live + large) {
			break
		}
		top = max(top, object.bytes)
		if round % 37 == 0 || round == 3999 {
			a, a_err := jsondoc.serialize(object.doc.root, {}, space.allocator)
			b, b_err := jsondoc.serialize(plain.root, {}, space.allocator)
			testing.expect_value(t, a_err, b_err)
			if !testing.expect_value(t, a, b) {
				break
			}
			testing.expect_value(t, jsondoc.charge(object.doc.root), jsondoc.content_memory(plain.root))
		}
		jsondoc.workspace_reset(&space)
		free_all(context.temp_allocator)
	}
	testing.expect(t, json_counts.compactions - before.compactions > 0)
	fresh := json_object_dup(object)
	log.infof("edited document: %d bytes held, %d for a fresh copy of the same content, %d at most during 4000 edits, %d compactions",
		object.bytes, fresh.bytes, top, json_counts.compactions - before.compactions)
	testing.expect(t, object.bytes <= 2 * fresh.bytes + 1024)
	json_object_release(fresh)
	json_object_release(object)
	testing.expect_value(t, json_counts.heap_allocs - before.heap_allocs, json_counts.heap_frees - before.heap_frees)
	testing.expect_value(t, json_counts.block_allocs - before.block_allocs, json_counts.block_frees - before.block_frees)
}

@(test)
json_commands_reach_the_heap_only_to_grow :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	names := [?]string{"row", "user"}
	texts := [?]string{JSON_TEST_ROW, JSON_TEST_USER}
	numeric := [?]string{"$.num", "$.age"}
	textual := [?]string{"$.title", "$.name"}
	same := [?]string{`"cedar basil amber"`, `"user0000002"`}
	shorter := [?]string{`"cedar basil"`, `"user00002"`}
	for text, i in texts {
		before := json_counts
		object := json_object_new()
		set := json_test_run(object, &space, .Set, "$", text)
		testing.expect_value(t, set.heap_allocs, 1)
		testing.expect_value(t, set.block_frees, 0)
		incr := json_test_run(object, &space, .Num_Incr, numeric[i], "3")
		testing.expect_value(t, incr, Json_Counts{})
		path := json_test_run(object, &space, .Set, numeric[i], "77")
		testing.expect_value(t, path, Json_Counts{})
		grow := json_test_run(object, &space, .Arr_Append, "$.tags", `"extra"`)
		testing.expect(t, grow.heap_allocs >= 1 && grow.heap_allocs <= 2)
		pop := json_test_run(object, &space, .Arr_Pop, "$.tags")
		testing.expect_value(t, pop.heap_allocs, 0)
		append := json_test_run(object, &space, .Arr_Append, "$.tags", `"extra"`)
		testing.expect_value(t, append, Json_Counts{0, 0, 1, 0, 0})
		json_test_run(object, &space, .Arr_Pop, "$.tags")
		add := json_test_run(object, &space, .Set, "$.extra", "1")
		del := json_test_run(object, &space, .Del, "$.extra")
		testing.expect_value(t, del.heap_allocs, 0)
		again := json_test_run(object, &space, .Set, "$.extra", "1")
		testing.expect_value(t, again, Json_Counts{0, 0, 2, 0, 0})
		json_test_run(object, &space, .Del, "$.extra")
		merge := json_test_run(object, &space, .Merge, "$", `{"tag":"t9"}`)
		testing.expect_value(t, merge.heap_allocs, 0)
		whole := json_test_run(object, &space, .Set, "$", text)
		testing.expect_value(t, whole.compactions, 0)
		testing.expect_value(t, whole.heap_allocs, 1)
		idle, _ := json_object_idle(object)
		testing.expect_value(t, idle, 0)
		testing.expect(t, object.chunk != nil && object.chunk.next == nil)
		testing.expect_value(t, json_test_run(object, &space, .Set, textual[i], same[i]), Json_Counts{})
		testing.expect_value(t, json_test_run(object, &space, .Str_Append, textual[i], `""`), Json_Counts{})
		pristine, _ := json_object_idle(object)
		testing.expect_value(t, pristine, 0)
		shrunk := json_test_run(object, &space, .Set, textual[i], shorter[i])
		class_changed := (len(same[i]) - 2 + 7) / 8 != (len(shorter[i]) - 2 + 7) / 8
		testing.expect_value(t, shrunk.heap_allocs, int(class_changed))
		testing.expect(t, json_test_run(object, &space, .Set, textual[i], same[i]).heap_allocs <= 1)
		log.infof("%s: heap allocations, heap frees, block allocations, block frees, compactions per command: whole set %v, numincrby %v, set at a path %v, first arrappend %v, arrpop %v, arrappend %v, first set of a new member %v, del of a member %v, set of a new member %v, merge %v, set over the whole document %v",
			names[i], set, incr, path, grow, pop, append, add, del, again, merge, whole)
		json_object_release(object)
		testing.expect_value(t, json_counts.heap_allocs - before.heap_allocs, json_counts.heap_frees - before.heap_frees)
		testing.expect_value(t, json_counts.block_allocs - before.block_allocs, json_counts.block_frees - before.block_frees)
	}
}

@(test)
json_heap_failures_leave_a_consistent_document :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	defer json_heap_budget = -1
	wide := strings.builder_make(context.temp_allocator)
	strings.write_string(&wide, "{")
	for i in 0 ..< 30 {
		fmt.sbprintf(&wide, `%s"member%d":"a string of thirty bytes or so %d"`, "," if i > 0 else "", i, i)
	}
	strings.write_string(&wide, "}")
	long := strings.builder_make(context.temp_allocator)
	strings.write_byte(&long, '"')
	for _ in 0 ..< 700 {
		strings.write_byte(&long, 'z')
	}
	strings.write_byte(&long, '"')
	Step :: struct {
		op: jsondoc.Operation,
		args: [3]string,
		count: int,
	}
	steps := [?]Step {
		{.Set, {"$", JSON_TEST_USER, ""}, 2},
		{.Set, {"$.title", `"a title that is a good deal longer than the one before it"`, ""}, 2},
		{.Str_Append, {"$.body", `" and a tail of some forty more bytes of text"`, ""}, 2},
		{.Set, {"$.tag", strings.to_string(long), ""}, 2},
		{.Arr_Append, {"$.tags", `{"deep":[1,2,3,"four"]}`, `"another string of some length"`}, 3},
		{.Set, {"$.extra", strings.to_string(wide), ""}, 2},
		{.Merge, {"$", `{"note":{"a":[1,2,3]},"tag":null,"num":"now a string of some length"}`, ""}, 2},
		{.Arr_Insert, {"$.vec", "3", `"inserted text of some length"`}, 3},
		{.Set, {"$.vec", "7", ""}, 2},
		{.Del, {"$.tags", "", ""}, 1},
	}
	before := json_counts
	failures, successes := 0, 0
	for budget in 0 ..< 6 {
		for step in steps {
			json_heap_budget = -1
			object := json_object_new()
			if !testing.expect(t, object != nil) {
				return
			}
			json_execute(object, .Set, {"$", JSON_TEST_ROW}, 2, space.allocator)
			json_object_settle(object)
			json_execute(object, .Arr_Append, {"$.tags", `"one more"`, `"and another"`}, 2, space.allocator)
			was := strings.clone(json_test_text(object, &space), context.temp_allocator)
			args := step.args
			json_heap_budget = budget
			out := json_execute(object, step.op, args[:step.count], 2, space.allocator)
			json_object_settle(object)
			failed := out.reply.kind == .Error
			if failed {
				testing.expect_value(t, out.reply.text, jsondoc.OUT_OF_MEMORY)
				failures += 1
			} else {
				successes += 1
			}
			if failed && !out.changed {
				testing.expect_value(t, json_test_text(object, &space), was)
			}
			testing.expect_value(t, jsondoc.charge(object.doc.root), jsondoc.content_memory(object.doc.root))
			text := strings.clone(json_test_text(object, &space), context.temp_allocator)
			json_heap_budget = 0
			testing.expect(t, !json_object_compact(object))
			testing.expect_value(t, json_test_text(object, &space), text)
			json_heap_budget = -1
			testing.expect(t, json_object_compact(object))
			testing.expect_value(t, json_test_text(object, &space), text)
			idle, _ := json_object_idle(object)
			testing.expect_value(t, idle, 0)
			testing.expect(t, object.chunk != nil && object.chunk.next == nil)
			json_object_release(object)
			jsondoc.workspace_reset(&space)
		}
	}
	log.infof("heap failure injection: %d commands refused for memory, %d completed", failures, successes)
	testing.expect(t, failures >= 8)
	testing.expect(t, successes >= 8)
	testing.expect_value(t, json_counts.heap_allocs - before.heap_allocs, json_counts.heap_frees - before.heap_frees)
	testing.expect_value(t, json_counts.block_allocs - before.block_allocs, json_counts.block_frees - before.block_frees)
}

@(test)
json_small_writes_do_not_copy_a_document_of_large_blocks :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	text := strings.builder_make(context.temp_allocator)
	strings.write_string(&text, `{"big":"`)
	for _ in 0 ..< 1 << 20 {
		strings.write_byte(&text, 'x')
	}
	strings.write_string(&text, `","list":[1,2,3],"small":{}}`)
	member := strings.builder_make(context.temp_allocator)
	strings.write_byte(&member, '"')
	for _ in 0 ..< 400 {
		strings.write_byte(&member, 'y')
	}
	strings.write_byte(&member, '"')
	start := json_counts
	object := json_object_new()
	out := json_execute(object, .Set, {"$", strings.to_string(text)}, 2, space.allocator)
	testing.expect_value(t, out.reply.text, "OK")
	json_object_settle(object)
	jsondoc.workspace_reset(&space)
	before := json_counts
	fresh := object.bytes
	for _ in 0 ..< 300 {
		json_test_run(object, &space, .Set, "$.small.m", strings.to_string(member))
		json_test_run(object, &space, .Del, "$.small.m")
		json_test_run(object, &space, .Arr_Pop, "$.list")
		json_test_run(object, &space, .Arr_Append, "$.list", "7")
	}
	testing.expect_value(t, json_counts.compactions - before.compactions, 0)
	testing.expect(t, json_counts.heap_allocs - before.heap_allocs <= 4)
	idle, large := json_object_idle(object)
	testing.expect(t, large > 1 << 20)
	testing.expect(t, idle < JSON_IDLE_BYTES || idle * 2 <= object.live + large)
	testing.expect(t, object.bytes <= fresh + 4096)
	json_object_release(object)
	testing.expect_value(t, json_counts.heap_allocs - start.heap_allocs, json_counts.heap_frees - start.heap_frees)
	testing.expect_value(t, json_counts.block_allocs - start.block_allocs, json_counts.block_frees - start.block_frees)
}

@(test)
json_large_document_is_loaded_without_a_second_copy :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	large := strings.builder_make(context.temp_allocator)
	strings.write_string(&large, `{"vec":[`)
	for i in 0 ..< 60000 {
		fmt.sbprintf(&large, "%s%d.5", "," if i > 0 else "", i)
	}
	strings.write_string(&large, `],"rows":[`)
	for i in 0 ..< 6000 {
		strings.write_string(&large, `,{"id":` if i > 0 else `{"id":`)
		fmt.sbprintf(&large, `%d,"name":"a name of some length %d","tags":["a","b"]`, i, i)
		strings.write_string(&large, "}")
	}
	strings.write_string(&large, `]}`)
	texts := [?]string{strings.to_string(large), JSON_TEST_ROW}
	copies := [?]int{0, 1}
	start := json_counts
	for text, i in texts {
		object := json_object_new()
		out := json_execute(object, .Set, {"$", text}, 2, space.allocator)
		testing.expect_value(t, out.reply.text, "OK")
		json_object_settle(object)
		w: rdb.Writer
		rdb.writer_init_mem(&w, false, false)
		json_rdb_save(&w, object)
		testing.expect(t, !w.failed)
		r: rdb.Reader
		rdb.reader_init_mem(&r, rdb.writer_bytes(&w), false)
		_, _, got := rdb.get_len_enc(&r)
		testing.expect(t, got)
		before := json_counts
		loaded := json_rdb_load(&r)
		if testing.expect(t, loaded != nil) {
			testing.expect_value(t, json_counts.compactions - before.compactions, copies[i])
			testing.expect(t, (object.bytes > JSON_LOAD_BYTES) == (copies[i] == 0))
			testing.expect(t, loaded.bytes >= object.bytes)
			testing.expect(t, loaded.bytes <= object.bytes + object.bytes / 16)
			testing.expect_value(t, json_test_text(loaded, &space), json_test_text(object, &space))
			testing.expect_value(t, jsondoc.charge(loaded.doc.root), jsondoc.charge(object.doc.root))
			log.infof("document of %d bytes written whole holds %d bytes after a load, %d compactions", object.bytes, loaded.bytes, json_counts.compactions - before.compactions)
			json_object_release(loaded)
		}
		rdb.reader_destroy(&r)
		rdb.writer_destroy(&w)
		json_object_release(object)
		jsondoc.workspace_reset(&space)
	}
	testing.expect_value(t, json_counts.heap_allocs - start.heap_allocs, json_counts.heap_frees - start.heap_frees)
	testing.expect_value(t, json_counts.block_allocs - start.block_allocs, json_counts.block_frees - start.block_frees)
}

@(test)
json_number_arrays_are_held_packed :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	Case :: struct {
		text: string,
		width: int,
		charge: int,
	}
	cases := [?]Case {
		{`[0.5,-0.25,0.0,-0.0,65504.0,0.0009765625]`, 2, 8 + 6 * 16},
		{`[0.5,65505.0,16777216.0,1.0000001192092896]`, 4, 8 + 4 * 16},
		{`[0.5,0.1,1e300,5e-324]`, 8, 8 + 4 * 16},
		{`[0,1,-1,127,-128]`, 1, 8 + 5 * 8},
		{`[0,128,-129,32767,-32768]`, 2, 8 + 5 * 8},
		{`[32768,-32769,2147483647,-2147483648]`, 4, 8 + 4 * 8},
		{`[2147483648,-2147483649,9223372036854775807,-9223372036854775808]`, 8, 8 + 4 * 8},
		{`[9223372036854775808,18446744073709551615]`, 8, 8 + 2 * 16},
		{`[1,0.5,18446744073709551615,-7]`, jsondoc.PACKED_WORDS, 8 + 8 + 16 + 16 + 8},
		{`["a","","eight888",true,false,null,3]`, jsondoc.PACKED_WORDS, 8 + 9 + 8 + 16 + 8 + 8 + 8 + 8},
		{`[1,"nine99999"]`, 0, 8 + 8 + 17},
		{`[1,[2]]`, 0, 8 + 8 + 16},
		{`[]`, 0, 8},
	}
	start := json_counts
	for c in cases {
		object := json_object_new()
		out := json_execute(object, .Set, {"$", c.text}, 2, space.allocator)
		testing.expect_value(t, out.reply.text, "OK")
		json_object_settle(object)
		root := object.doc.root
		packed := jsondoc.as_packed(root)
		testing.expect_value(t, int(packed.width) if packed != nil else 0, c.width)
		testing.expect_value(t, jsondoc.charge(root), c.charge)
		testing.expect_value(t, jsondoc.content_memory(root), c.charge)
		testing.expect_value(t, json_test_text(object, &space), c.text)
		testing.expect_value(t, object.live, jsondoc.clone_footprint(root, JSON_SMALL_BYTES))
		idle, _ := json_object_idle(object)
		testing.expect_value(t, idle, 0)
		count, listed := jsondoc.array_count(root)
		testing.expect(t, listed)
		whole := object.bytes
		w: rdb.Writer
		rdb.writer_init_mem(&w, false, false)
		json_rdb_save(&w, object)
		r: rdb.Reader
		rdb.reader_init_mem(&r, rdb.writer_bytes(&w), false)
		_, _, got := rdb.get_len_enc(&r)
		testing.expect(t, got)
		loaded := json_rdb_load(&r)
		if testing.expect(t, loaded != nil) {
			testing.expect_value(t, loaded.bytes, whole)
			testing.expect_value(t, json_test_text(loaded, &space), c.text)
			testing.expect_value(t, jsondoc.charge(loaded.doc.root), c.charge)
			again := jsondoc.as_packed(loaded.doc.root)
			testing.expect_value(t, int(again.width) if again != nil else 0, c.width)
			json_object_release(loaded)
		}
		rdb.reader_destroy(&r)
		rdb.writer_destroy(&w)
		if count > 0 {
			first := json_execute(object, .Get, {"$[0]"}, 2, space.allocator)
			testing.expect(t, first.reply.kind != .Error)
			testing.expect_value(t, jsondoc.as_packed(object.doc.root) != nil, c.width != 0)
			json_execute(object, .Arr_Append, {"$", `"a string of some length"`}, 2, space.allocator)
			json_object_settle(object)
			testing.expect(t, jsondoc.as_packed(object.doc.root) == nil)
			testing.expect_value(t, jsondoc.charge(object.doc.root), c.charge + 8 + 23)
			testing.expect_value(t, jsondoc.content_memory(object.doc.root), c.charge + 8 + 23)
			popped := json_execute(object, .Arr_Pop, {"."}, 2, space.allocator)
			testing.expect_value(t, popped.reply.text, `"a string of some length"`)
			json_object_settle(object)
			testing.expect_value(t, json_test_text(object, &space), c.text)
			testing.expect(t, json_object_compact(object))
			back := jsondoc.as_packed(object.doc.root)
			testing.expect_value(t, int(back.width) if back != nil else 0, c.width)
			testing.expect_value(t, object.bytes, whole)
			testing.expect_value(t, json_test_text(object, &space), c.text)
			testing.expect_value(t, jsondoc.charge(object.doc.root), c.charge)
		}
		json_object_release(object)
		jsondoc.workspace_reset(&space)
	}
	testing.expect_value(t, json_counts.heap_allocs - start.heap_allocs, json_counts.heap_frees - start.heap_frees)
	testing.expect_value(t, json_counts.block_allocs - start.block_allocs, json_counts.block_frees - start.block_frees)
}

@(private = "file")
json_test_member :: proc(v: ^jsondoc.Value, name: string) -> ^jsondoc.Value {
	object := jsondoc.as_object(v)
	if object == nil {
		return nil
	}
	return jsondoc.object_lookup(object, name)
}

@(test)
json_writes_spread_only_arrays_of_the_document_they_change :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	start := json_counts
	exact :: proc(t: ^testing.T, object: ^Json_Object) {
		json_object_settle(object)
		held := jsondoc.held_memory(object.doc.root, json_block_held)
		small := jsondoc.clone_footprint(object.doc.root, JSON_SMALL_BYTES)
		idle, large := json_object_idle(object)
		testing.expect(t, object.live >= small)
		testing.expect(t, held + size_of(Json_Object) <= object.bytes)
		testing.expect(t, object.live + idle + large <= object.bytes)
	}
	object := json_object_new()
	testing.expect_value(t, json_execute(object, .Set, {"$", `{"a":1,"b":2}`}, 2, space.allocator).reply.text, "OK")
	exact(t, object)
	live, bytes := object.live, object.bytes
	jsondoc.workspace_reset(&space)
	changed := json_execute(object, .Num_Incr, {`$[?(first(last(append([0],[1,2])))==1)]`, "10"}, 2, space.allocator)
	testing.expect(t, changed.changed)
	jsondoc.workspace_reset(&space)
	testing.expect_value(t, json_test_text(object, &space), `{"a":11,"b":12}`)
	testing.expect_value(t, object.live, live)
	testing.expect_value(t, object.bytes, bytes)
	exact(t, object)
	jsondoc.workspace_reset(&space)
	json_execute(object, .Set, {"$.c", `"0123456789abcdef"`}, 2, space.allocator)
	jsondoc.workspace_reset(&space)
	json_execute(object, .Set, {"$.e", `"fedcba9876543210"`}, 2, space.allocator)
	jsondoc.workspace_reset(&space)
	testing.expect_value(t, json_test_text(object, &space), `{"a":11,"b":12,"c":"0123456789abcdef","e":"fedcba9876543210"}`)
	testing.expect(t, json_object_compact(object))
	exact(t, object)
	json_object_release(object)
	jsondoc.workspace_reset(&space)

	object = json_object_new()
	json_execute(object, .Set, {"$", `{"items":[{"vec":[1,2,3],"n":1},{"vec":[-1,2,3],"n":5}]}`}, 2, space.allocator)
	json_object_settle(object)
	jsondoc.workspace_reset(&space)
	vec :: proc(object: ^Json_Object, at: int) -> ^jsondoc.Value {
		items := json_test_member(object.doc.root, "items")
		slot: jsondoc.Value
		return json_test_member(jsondoc.array_item(items, at, &slot), "vec")
	}
	whole := object.bytes
	json_execute(object, .Num_Incr, {`$.items[?(@.vec[0]>0)].n`, "1"}, 2, space.allocator)
	jsondoc.workspace_reset(&space)
	testing.expect_value(t, json_test_text(object, &space), `{"items":[{"vec":[1,2,3],"n":2},{"vec":[-1,2,3],"n":5}]}`)
	testing.expect(t, jsondoc.as_packed(vec(object, 0)) != nil && jsondoc.as_packed(vec(object, 1)) != nil)
	testing.expect_value(t, object.bytes, whole)
	jsondoc.workspace_reset(&space)
	json_execute(object, .Num_Incr, {`$.items[1].vec[?(@>100)]`, "1"}, 2, space.allocator)
	jsondoc.workspace_reset(&space)
	testing.expect(t, jsondoc.as_packed(vec(object, 1)) != nil)
	testing.expect_value(t, object.bytes, whole)
	json_execute(object, .Num_Incr, {`$.items[0].vec[?(@>2)]`, "1"}, 2, space.allocator)
	jsondoc.workspace_reset(&space)
	testing.expect_value(t, json_test_text(object, &space), `{"items":[{"vec":[1,2,4],"n":2},{"vec":[-1,2,3],"n":5}]}`)
	testing.expect(t, jsondoc.as_packed(vec(object, 0)) == nil && jsondoc.as_packed(vec(object, 1)) != nil)
	exact(t, object)
	json_object_release(object)
	jsondoc.workspace_reset(&space)

	for count in ([]int{jsondoc.PACKED_ITEMS, jsondoc.PACKED_ITEMS + 1}) {
		for filler in ([]string{"1", "true"}) {
			text := strings.builder_make(context.temp_allocator)
			strings.write_string(&text, "[")
			for i in 0 ..< count {
				strings.write_string(&text, "," if i > 0 else "")
				strings.write_string(&text, filler)
			}
			strings.write_string(&text, "]")
			object = json_object_new()
			json_execute(object, .Set, {"$", strings.to_string(text)}, 2, space.allocator)
			json_object_settle(object)
			jsondoc.workspace_reset(&space)
			testing.expect_value(t, jsondoc.as_packed(object.doc.root) != nil, count <= jsondoc.PACKED_ITEMS)
			w: rdb.Writer
			rdb.writer_init_mem(&w, false, false)
			json_rdb_save(&w, object)
			r: rdb.Reader
			rdb.reader_init_mem(&r, rdb.writer_bytes(&w), false)
			_, _, got := rdb.get_len_enc(&r)
			testing.expect(t, got)
			loaded := json_rdb_load(&r)
			if testing.expect(t, loaded != nil) {
				testing.expect_value(t, jsondoc.as_packed(loaded.doc.root) != nil, count <= jsondoc.PACKED_ITEMS)
				testing.expect_value(t, loaded.bytes, object.bytes)
				testing.expect_value(t, json_test_text(loaded, &space), strings.to_string(text))
				json_object_release(loaded)
			}
			rdb.reader_destroy(&r)
			rdb.writer_destroy(&w)
			json_object_release(object)
			jsondoc.workspace_reset(&space)
		}
	}
	testing.expect_value(t, json_counts.heap_allocs - start.heap_allocs, json_counts.heap_frees - start.heap_frees)
	testing.expect_value(t, json_counts.block_allocs - start.block_allocs, json_counts.block_frees - start.block_frees)
}

@(test)
json_explicit_memory_preserves_packed_and_mutated_subtree_sizes :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	object := json_object_new()
	defer json_object_release(object)
	text := strings.builder_make(context.temp_allocator)
	strings.write_string(&text, `{"a":[`)
	for i in 0 ..< 63 {
		if i > 0 { strings.write_string(&text, ",") }
		fmt.sbprintf(&text, "%d", i % 12)
	}
	strings.write_string(&text, `],"m":{`)
	for i in 0 ..< 30 {
		if i > 0 { strings.write_string(&text, ",") }
		fmt.sbprintf(&text, `"key%d":"VVVVVVVVVVVVVVVV"`, i)
	}
	strings.write_string(&text, `},"z":[0,1,2,3,4,5,6,7,8]}`)
	json_test_run(object, &space, .Set, "$", strings.to_string(text))
	a := json_test_member(object.doc.root, "a")
	testing.expect(t, jsondoc.as_packed(a) != nil)
	testing.expect_value(t, jsondoc.held_memory(a, json_block_held, true), 2064)
	slot: jsondoc.Value
	testing.expect_value(t, jsondoc.held_memory(jsondoc.array_item(a, 0, &slot), json_block_held, true), 24)
	for i in 0 ..< 30 {
		json_test_run(object, &space, .Del, fmt.tprintf("$.m.key%d", i))
	}
	for i in 0 ..= 30 {
		json_test_run(object, &space, .Set, fmt.tprintf("$.m.new%d", i), fmt.tprintf("%d", i))
	}
	m := json_test_member(object.doc.root, "m")
	testing.expect_value(t, jsondoc.held_memory(m, json_block_held, true, object.editing), 4438)
	testing.expect_value(t, jsondoc.held_memory(object.doc.root, json_block_held, true, object.editing), 6990)
}

@(test)
json_reading_items_of_packed_arrays_leaves_the_match_list_in_place :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	text := strings.builder_make(context.temp_allocator)
	strings.write_string(&text, "[")
	for row in 0 ..< 200 {
		strings.write_string(&text, ",[" if row > 0 else "[")
		for i in 0 ..< 200 {
			fmt.sbprintf(&text, "%s%d", "," if i > 0 else "", i % 10)
		}
		strings.write_string(&text, "]")
	}
	strings.write_string(&text, "]")
	object := json_object_new()
	json_execute(object, .Set, {"$", strings.to_string(text)}, 2, space.allocator)
	json_object_settle(object)
	jsondoc.workspace_reset(&space)
	bytes := object.bytes
	out := json_execute(object, .Get, {"$[*][*]"}, 2, space.allocator)
	testing.expect_value(t, len(out.reply.text), 2 * 40000 + 1)
	testing.expect(t, space.slot_run != nil)
	used := int(space.arena.total_used)
	log.infof("reading 40000 items of 200 packed arrays took %d bytes of the workspace and %d of the slot region", used, int(space.slots.total_used))
	testing.expectf(t, used < 4 * 1024 * 1024, "the workspace holds %d bytes after reading 40000 items, the match list was copied", used)
	testing.expect_value(t, object.bytes, bytes)
	jsondoc.workspace_reset(&space)
	testing.expect(t, space.slot_run == nil)
	json_object_release(object)
}

@(test)
json_records_preserve_the_native_tree_and_explicit_memory :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	before := json_counts
	for text, i in ([?]string{JSON_TEST_ROW, JSON_TEST_USER, `{"":{"b":"\u0000","s":"","u":18446744073709551615},"v":[-0.0,1.125],"a":[true,null,"b",7]}`}) {
		object := json_object_new()
		args := []string{"$", text} if i < 2 else []string{"$", text, "FPHA", "FP32"}
		out := json_execute(object, .Set, args, 2, space.allocator)
		testing.expect_value(t, out.reply.text, "OK")
		was := object.bytes
		charge := json_object_content_memory(object)
		explicit := jsondoc.held_memory(object.doc.root, json_block_held, true)
		baseline: rdb.Writer
		rdb.writer_init_mem(&baseline, false, false)
		json_rdb_save(&baseline, object)
		if !testing.expect(t, json_record_pack(object)) {
			json_object_release(object)
			rdb.writer_destroy(&baseline)
			return
		}
		testing.expect(t, was > object.bytes)
		if i < 2 {
			testing.expect(t, was - object.bytes >= 200)
		}
		first, second: Json_Record_View
		root := json_read_root(object, &first)
		other := json_read_root(object, &second)
		testing.expect(t, root != other)
		testing.expect_value(t, root.charge, charge)
		testing.expect_value(t, jsondoc.content_memory(other), charge)
		testing.expect_value(t, jsondoc.held_memory(root, json_block_held, true), explicit)
		testing.expect_value(t, json_object_content_memory(object), charge)
		copy := json_object_dup(object)
		if testing.expect(t, copy != nil) {
			testing.expect_value(t, jsondoc.held_memory(copy.doc.root, json_block_held, true), explicit)
			testing.expect_value(t, json_object_content_memory(copy), charge)
			json_object_release(copy)
		}
		check :: proc(t: ^testing.T, object: ^Json_Object, baseline: ^rdb.Writer) {
			current: rdb.Writer
			rdb.writer_init_mem(&current, false, false)
			defer rdb.writer_destroy(&current)
			json_rdb_save(&current, object)
			testing.expect_value(t, string(rdb.writer_bytes(&current)), string(rdb.writer_bytes(baseline)))
		}
		check(t, object, &baseline)
		wire := object.doc.record
		held := object.bytes
		json_heap_budget = 0
		failed := json_execute(object, .Set, {"$.nope", "1"}, 2, space.allocator)
		json_heap_budget = -1
		testing.expect_value(t, failed.reply.text, jsondoc.OUT_OF_MEMORY)
		testing.expect(t, object.encoded && object.doc.record == wire)
		testing.expect_value(t, object.bytes, held)
		check(t, object, &baseline)
		testing.expect(t, json_record_open(object))
		check(t, object, &baseline)
		testing.expect_value(t, object.bytes, was)
		testing.expect_value(t, jsondoc.held_memory(object.doc.root, json_block_held, true), explicit)
		testing.expect(t, json_record_pack(object))
		changed := json_execute(object, .Set, {"$.new", "12"}, 2, space.allocator)
		testing.expect_value(t, changed.reply.text, "OK")
		testing.expect(t, !object.encoded && changed.changed)
		testing.expect_value(t, json_execute(object, .Get, {"$.new"}, 2, space.allocator).reply.text, "[12]")
		json_object_release(object)
		rdb.writer_destroy(&baseline)
		jsondoc.workspace_reset(&space)
	}
	testing.expect_value(t, json_counts.heap_allocs - before.heap_allocs, json_counts.heap_frees - before.heap_frees)
	testing.expect_value(t, json_counts.block_allocs - before.block_allocs, json_counts.block_frees - before.block_frees)
}

@(test)
json_record_limits_leave_the_original_tree_owned :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	many := strings.builder_make(context.temp_allocator)
	strings.write_byte(&many, '{')
	for i in 0 ..= jsondoc.MAP_MEMBERS {
		fmt.sbprintf(&many, `%s"k%d":%d`, "," if i != 0 else "", i, i)
	}
	strings.write_byte(&many, '}')
	for text in ([?]string{`[1,2,3]`, `{"v":[{"i":0}]}`, strings.to_string(many), JSON_TEST_USER}) {
		object := json_object_new()
		testing.expect_value(t, json_execute(object, .Set, {"$", text}, 2, space.allocator).reply.text, "OK")
		pointer, bytes := object.doc.root, object.bytes
		if text == JSON_TEST_USER {
			json_heap_budget = 0
		}
		testing.expect(t, !json_record_pack(object))
		json_heap_budget = -1
		testing.expect(t, !object.encoded && object.doc.root == pointer)
		testing.expect_value(t, object.bytes, bytes)
		testing.expect_value(t, json_test_text(object, &space), text)
		json_object_release(object)
		jsondoc.workspace_reset(&space)
	}
}

@(private = "file")
json_test_view_text :: proc(object: ^Json_Object, space: ^jsondoc.Workspace) -> string {
	view: Json_Record_View
	text, err := jsondoc.serialize(json_read_root(object, &view), {}, space.allocator)
	return text if err == "" else err
}

@(private = "file")
json_test_spans :: proc(t: ^testing.T, v: ^jsondoc.Value) {
	whole := json_record_held(v)
	testing.expect(t, whole > 0)
	#partial switch v.kind {
	case .Object:
		parts := 2
		for member in jsondoc.as_object(v).members {
			part := json_record_held(member.value)
			testing.expect(t, part > 0 && part < whole)
			parts += 1 + len(jsondoc.member_name(member)) + part
			json_test_spans(t, member.value)
		}
		testing.expect_value(t, parts, whole)
	case .Packed:
		p := jsondoc.as_packed(v)
		items := 0
		for i in 0 ..< int(p.count) {
			slot: jsondoc.Value
			item := json_record_held(jsondoc.array_item(v, i, &slot))
			testing.expect_value(t, item, int(p.width))
			items += item
		}
		own := whole - items
		testing.expect(t, own >= 1 + size_of(jsondoc.Packed) && own < 1 + size_of(jsondoc.Packed) + align_of(jsondoc.Packed))
	case .Text:
		text, _ := jsondoc.value_data(v).(string)
		testing.expect_value(t, whole, 2 + len(text))
	case .Signed, .Unsigned, .Double:
		testing.expect_value(t, whole, 9)
	case:
		testing.expect_value(t, whole, 1)
	}
}

@(test)
json_record_memory_figures_share_one_unit :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	for text, i in ([?]string{JSON_TEST_ROW, JSON_TEST_USER, `{"":{"b":"\u0000","s":"","u":18446744073709551615},"v":[-0.0,1.125],"a":[true,null,"b",7]}`}) {
		object := json_object_new()
		args := []string{"$", text} if i < 2 else []string{"$", text, "FPHA", "FP32"}
		testing.expect_value(t, json_execute(object, .Set, args, 2, space.allocator).reply.text, "OK")
		if testing.expect(t, json_record_pack(object)) {
			view: Json_Record_View
			root := json_read_root(object, &view)
			testing.expect_value(t, json_record_held(root), object.bytes - size_of(Json_Object))
			json_test_spans(t, root)
			if i == 1 {
				testing.expect_value(t, json_record_held(root), 132)
				tags := json_test_member(root, "tags")
				slot: jsondoc.Value
				testing.expect_value(t, json_record_held(tags), 38)
				testing.expect_value(t, json_record_held(jsondoc.array_item(tags, 0, &slot)), 9)
				testing.expect_value(t, json_record_held(json_test_member(root, "address")), 25)
				testing.expect_value(t, json_record_held(json_test_member(root, "active")), 1)
			}
			jsondoc.debug_held = json_block_held
			jsondoc.debug_value = json_record_held
			jsondoc.debug_path = true
			whole := json_execute(object, .Debug_Memory, {"$"}, 2, space.allocator).reply
			jsondoc.debug_path = false
			plain := json_execute(object, .Debug_Memory, nil, 2, space.allocator).reply
			jsondoc.debug_held = nil
			jsondoc.debug_value = nil
			testing.expect_value(t, plain.integer, i64(object.bytes - size_of(Json_Object)))
			if testing.expect_value(t, len(whole.items), 1) {
				testing.expect_value(t, whole.items[0].integer, plain.integer)
			}
			charge := json_execute(object, .Debug_Memory, {"$"}, 2, space.allocator).reply
			if testing.expect_value(t, len(charge.items), 1) {
				testing.expect_value(t, charge.items[0].integer, i64(json_object_content_memory(object)))
			}
		}
		json_object_release(object)
		jsondoc.workspace_reset(&space)
	}
}

@(test)
json_edited_trees_pack_into_the_record_of_a_compacted_copy :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	start := json_counts
	for script in 0 ..< 8 {
		object := json_object_new()
		json_test_run(object, &space, .Set, "$", JSON_TEST_ROW)
		testing.expect(t, json_record_pack(object))
		switch script {
		case 0:
			json_test_run(object, &space, .Num_Incr, "$.num", "1")
		case 1:
			json_test_run(object, &space, .Arr_Append, "$.tags", `"k9"`)
		case 2:
			json_test_run(object, &space, .Arr_Append, "$.tags", `"k9"`)
			json_test_run(object, &space, .Arr_Pop, "$.tags")
		case 3:
			json_test_run(object, &space, .Set, "$.extra", "1")
			json_test_run(object, &space, .Del, "$.extra")
		case 4:
			json_test_run(object, &space, .Merge, "$", `{"tag":"t9"}`)
		case 5:
			json_test_run(object, &space, .Str_Append, "$.title", `" dill"`)
		case 6:
			json_test_run(object, &space, .Num_Incr, "$.vec[0]", "1")
			json_test_run(object, &space, .Set, "$.flag", "true")
		case 7:
			for i in 0 ..< 11 {
				json_test_run(object, &space, .Set, fmt.tprintf("$.m%d", i), fmt.tprintf("%d", i))
			}
			for i in 0 ..< 11 {
				json_test_run(object, &space, .Del, fmt.tprintf("$.m%d", i))
			}
		}
		testing.expect(t, !object.encoded)
		text := json_test_text(object, &space)
		charge := json_object_content_memory(object)
		before: rdb.Writer
		rdb.writer_init_mem(&before, false, false)
		json_rdb_save(&before, object)
		control := json_object_dup(object)
		packed := control != nil && json_record_pack(control) && json_record_pack(object, true)
		testing.expectf(t, packed, "script %d left a tree the record refuses", script)
		if packed {
			size := object.bytes - size_of(Json_Object)
			testing.expect(t, object.encoded && !object.editing && !object.waiting && object.chunk == nil && object.spare == 0)
			testing.expect_value(t, object.bytes, control.bytes)
			if object.bytes == control.bytes {
				testing.expect(t, string(object.doc.record[:size]) == string(control.doc.record[:size]))
			}
			testing.expect_value(t, json_object_content_memory(object), charge)
			testing.expect_value(t, json_test_view_text(object, &space), text)
			after: rdb.Writer
			rdb.writer_init_mem(&after, false, false)
			json_rdb_save(&after, object)
			testing.expect_value(t, string(rdb.writer_bytes(&after)), string(rdb.writer_bytes(&before)))
			rdb.writer_destroy(&after)
			view: Json_Record_View
			root := json_read_root(object, &view)
			testing.expect_value(t, json_record_held(root), size)
			json_test_spans(t, root)
			jsondoc.workspace_reset(&space)
			json_test_run(object, &space, .Num_Incr, "$.num", "1")
			testing.expect(t, !object.encoded && !object.editing)
			testing.expect_value(t, json_execute(object, .Get, {"$.num"}, 2, space.allocator).reply.text, "[4213]" if script == 0 else "[4212]")
		}
		if control != nil {
			json_object_release(control)
		}
		json_object_release(object)
		rdb.writer_destroy(&before)
		jsondoc.workspace_reset(&space)
	}
	testing.expect_value(t, json_counts.heap_allocs - start.heap_allocs, json_counts.heap_frees - start.heap_frees)
	testing.expect_value(t, json_counts.block_allocs - start.block_allocs, json_counts.block_frees - start.block_frees)
}

@(test)
json_edited_pack_leaves_a_tree_the_record_cannot_hold :: proc(t: ^testing.T) {
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	start := json_counts
	for script in 0 ..< 5 {
		object := json_object_new()
		json_test_run(object, &space, .Set, "$", JSON_TEST_USER)
		testing.expect(t, json_record_pack(object))
		switch script {
		case 0:
			json_test_run(object, &space, .Arr_Append, "$.tags", `"a tag of more than eight bytes"`)
		case 1:
			json_test_run(object, &space, .Set, "$.address.rooms", `[]`)
		case 2:
			for i in 0 ..< 11 {
				json_test_run(object, &space, .Set, fmt.tprintf("$.m%d", i), "1")
			}
		case 3:
			json_test_run(object, &space, .Set, "$.address.rows", `[{"n":1}]`)
		case 4:
			json_test_run(object, &space, .Toggle, "$.active")
			json_heap_budget = 0
		}
		pointer, bytes := object.doc.root, object.bytes
		refused := !json_record_pack(object, true)
		json_heap_budget = -1
		testing.expectf(t, refused, "script %d left a tree the record took", script)
		if refused {
			testing.expect(t, !object.encoded && object.doc.root == pointer)
			testing.expect_value(t, object.bytes, bytes)
			testing.expect_value(t, json_execute(object, .Get, {"$.name"}, 2, space.allocator).reply.text, `["user0000001"]`)
		}
		json_object_release(object)
		jsondoc.workspace_reset(&space)
	}
	testing.expect_value(t, json_counts.heap_allocs - start.heap_allocs, json_counts.heap_frees - start.heap_frees)
	testing.expect_value(t, json_counts.block_allocs - start.block_allocs, json_counts.block_frees - start.block_frees)
}

@(private = "file")
json_test_store :: proc(t: ^testing.T, space: ^jsondoc.Workspace, name, text: string) -> ^Json_Object {
	object := json_object_new()
	testing.expect_value(t, json_execute(object, .Set, {"$", text}, 2, space.allocator).reply.text, "OK")
	jsondoc.workspace_reset(space)
	entry, _ := db_upsert(transmute([]u8)name)
	json_object_attach(entry, object)
	return object
}

@(private = "file")
json_test_write :: proc(space: ^jsondoc.Workspace, object: ^Json_Object, op: jsondoc.Operation, args: ..string) {
	bytes, charge := object.bytes, json_object_content_memory(object)
	json_execute(object, op, args, 2, space.allocator)
	jsondoc.workspace_reset(space)
	json_pack_note(object)
	json_object_sync(db_cur, object, bytes, charge)
}

@(private = "file")
json_test_pass :: proc(seconds: int) {
	for _ in 0 ..< seconds {
		access_seconds_now += 1
		for _ in 0 ..< 64 {
			json_pack_cron()
		}
	}
}

@(test)
json_path_written_documents_are_packed_again_once_quiet :: proc(t: ^testing.T) {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	space: jsondoc.Workspace
	testing.expect(t, jsondoc.workspace_init(&space))
	defer jsondoc.workspace_destroy(&space)
	saved_now, saved_pack, saved_child := access_seconds_now, json_pack, pst.child_pid
	defer {
		json_heap_budget = -1
		access_seconds_now = saved_now
		json_pack = saved_pack
		pst.child_pid = saved_child
		db_cur = &dbs[0]
		db_flush_all()
	}
	json_pack = {}
	access_seconds_now = 8190
	object := json_test_store(t, &space, "doc", JSON_TEST_ROW)
	packed := object.bytes
	heap, used := db_cur.heap_bytes, db_used_memory
	testing.expect(t, object.encoded && !object.waiting)
	testing.expect_value(t, json_pack.wanted, 0)
	json_pack_cron()
	testing.expect(t, !json_pack.open)

	access_seconds_now = 8191
	json_test_write(&space, object, .Num_Incr, "$.num", "1")
	tree := object.bytes
	testing.expect(t, !object.encoded && object.waiting && tree > packed)
	testing.expect_value(t, json_pack.wanted, 1)
	testing.expect_value(t, db_cur.heap_bytes - heap, tree - packed)
	testing.expect_value(t, db_used_memory - used, tree - packed)
	json_test_pass(JSON_PACK_QUIET - 1)
	testing.expect(t, !object.encoded && object.waiting)
	testing.expect_value(t, object.bytes, tree)
	pst.child_pid = 1
	json_test_pass(2)
	testing.expect(t, !object.encoded && object.waiting)
	pst.child_pid = saved_child
	json_test_pass(1)
	testing.expect(t, object.encoded && !object.waiting)
	testing.expect_value(t, object.bytes, packed)
	testing.expect_value(t, db_cur.heap_bytes, heap)
	testing.expect_value(t, db_used_memory, used)
	testing.expect_value(t, json_execute(object, .Get, {"$.num"}, 2, space.allocator).reply.text, "[4212]")
	jsondoc.workspace_reset(&space)

	json_test_write(&space, object, .Arr_Append, "$.tags", `"k9"`)
	testing.expect(t, !object.encoded && object.waiting)
	json_test_pass(JSON_PACK_QUIET)
	testing.expect(t, object.encoded && !object.editing)
	testing.expect_value(t, db_cur.heap_bytes - heap, object.bytes - packed)
	testing.expect_value(t, db_used_memory - used, object.bytes - packed)
	testing.expect_value(t, json_execute(object, .Get, {"$.tags"}, 2, space.allocator).reply.text, `[["k2","k6","k9"]]`)
	jsondoc.workspace_reset(&space)

	json_test_write(&space, object, .Arr_Append, "$.tags", `"a tag of more than eight bytes"`)
	pointer, held := object.doc.root, object.bytes
	testing.expect(t, object.waiting)
	json_test_pass(JSON_PACK_QUIET + 4)
	testing.expect(t, !object.encoded && !object.waiting && object.doc.root == pointer)
	testing.expect_value(t, object.bytes, held)
	testing.expect_value(t, json_pack.wanted, 0)

	json_test_write(&space, object, .Arr_Pop, "$.tags")
	testing.expect(t, object.waiting)
	json_heap_budget = 0
	json_test_pass(JSON_PACK_QUIET)
	json_heap_budget = -1
	testing.expect(t, !object.encoded && !object.waiting)
	json_test_pass(JSON_PACK_QUIET)
	testing.expect(t, !object.encoded)
	json_test_write(&space, object, .Num_Incr, "$.num", "1")
	json_test_pass(JSON_PACK_QUIET)
	testing.expect(t, object.encoded)
	testing.expect_value(t, json_execute(object, .Get, {"$.tags"}, 2, space.allocator).reply.text, `[["k2","k6","k9"]]`)
	testing.expect_value(t, json_execute(object, .Get, {"$.num"}, 2, space.allocator).reply.text, "[4213]")
	jsondoc.workspace_reset(&space)

	other := json_test_store(t, &space, "gone", JSON_TEST_USER)
	json_test_write(&space, other, .Toggle, "$.active")
	testing.expect(t, other.waiting && json_pack.wanted != 0)
	found, _ := db_remove(transmute([]u8)string("gone"))
	testing.expect(t, found)
	json_test_pass(JSON_PACK_QUIET + 4)
	testing.expect_value(t, json_pack.wanted, 0)
	testing.expect(t, object.encoded)

	db_cur = &dbs[3]
	far := json_test_store(t, &space, "far", JSON_TEST_USER)
	apart, total := db_cur.heap_bytes, db_used_memory
	json_test_write(&space, far, .Toggle, "$.active")
	testing.expect(t, far.waiting && db_cur.heap_bytes > apart)
	db_cur = &dbs[0]
	json_test_pass(JSON_PACK_QUIET)
	testing.expect(t, far.encoded)
	testing.expect_value(t, dbs[3].heap_bytes, apart)
	testing.expect_value(t, db_used_memory, total)

	numbers := strings.builder_make(context.temp_allocator)
	strings.write_string(&numbers, `{"n":1,"v":[`)
	for i in 0 ..< 2200 {
		fmt.sbprintf(&numbers, "%s%d", "," if i > 0 else "", i % 100)
	}
	strings.write_string(&numbers, "]}")
	large := json_test_store(t, &space, "large", strings.to_string(numbers))
	testing.expect(t, !large.encoded && large.doc.root.charge > JSON_RECORD_CHARGE)
	json_test_pass(JSON_PACK_QUIET + 4)
	testing.expect_value(t, json_pack.wanted, 0)
	json_test_write(&space, large, .Num_Incr, "$.n", "1")
	testing.expect(t, !large.waiting)
	testing.expect_value(t, json_pack.wanted, 0)

	removed, _ := db_remove(transmute([]u8)string("large"))
	testing.expect(t, removed)
	removed, _ = db_remove(transmute([]u8)string("doc"))
	testing.expect(t, removed)
	db_cur = &dbs[3]
	removed, _ = db_remove(transmute([]u8)string("far"))
	testing.expect(t, removed)
	db_cur = &dbs[0]
}
