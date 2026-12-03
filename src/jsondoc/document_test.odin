package jsondoc

import "core:mem"
import "core:testing"

test_input :: proc(t: ^testing.T, doc: ^Document, workspace: ^Workspace, input: string) {
	value, err := parse(input, doc.allocator)
	testing.expect(t, err == {})
	if err == {} {
		replace_root(doc, value)
	}
	workspace_reset(workspace)
}

test_view :: proc(t: ^testing.T, doc: ^Document, a: mem.Allocator, expected: string) {
	actual, err := serialize(doc.root, {}, a)
	testing.expect_value(t, err, "")
	testing.expect_value(t, actual, expected)
	testing.expect_value(t, content_memory(doc.root), charge(doc.root))
}

@(test)
contract_section_5_partial_overflow :: proc(t: ^testing.T) {
	doc := init()
	defer destroy(&doc)
	workspace: Workspace
	testing.expect(t, workspace_init(&workspace))
	defer workspace_destroy(&workspace)
	a := workspace.allocator
	test_input(t, &doc, &workspace, "[1,2.5,9223372036854775807]")
	out := execute(&doc, .Num_Incr, {"$[*]", "1"}, 2, a)
	testing.expect_value(t, out.reply.text, "ERR numeric overflow")
	testing.expect(t, out.changed)
	test_view(t, &doc, a, "[2,3.5,9223372036854775807]")
}

@(test)
contract_section_11_clear_over_descendant_and_repeated_delete :: proc(t: ^testing.T) {
	doc := init()
	defer destroy(&doc)
	workspace: Workspace
	testing.expect(t, workspace_init(&workspace))
	defer workspace_destroy(&workspace)
	a := workspace.allocator
	test_input(t, &doc, &workspace, `{"a":{"a":[1]}}`)
	out := execute(&doc, .Clear, {"$..a"}, 2, a)
	testing.expect_value(t, out.reply.text, "ERR Path does not exist")
	testing.expect(t, out.changed)
	test_view(t, &doc, a, `{"a":{}}`)
	test_input(t, &doc, &workspace, `{"b":[1,2,3]}`)
	out = execute(&doc, .Del, {"$.b[0,0]"}, 2, a)
	testing.expect_value(t, out.reply.integer, i64(2))
	test_view(t, &doc, a, `{"b":[3]}`)
}

@(test)
contract_sections_8_and_12_negative_index_and_missing_merge :: proc(t: ^testing.T) {
	doc := init()
	defer destroy(&doc)
	workspace: Workspace
	testing.expect(t, workspace_init(&workspace))
	defer workspace_destroy(&workspace)
	a := workspace.allocator
	test_input(t, &doc, &workspace, "[1,2,3]")
	out := execute(&doc, .Set, {"$[-100]", "9"}, 2, a)
	testing.expect_value(t, out.reply.text, "OK")
	test_view(t, &doc, a, "[9,2,3]")
	destroy(&doc)
	out = execute(&doc, .Merge, {"$", `{"a":null}`}, 2, a)
	testing.expect_value(t, out.reply.text, "OK")
	test_view(t, &doc, a, `{"a":null}`)
}

@(test)
contract_sections_6_and_11_format_and_invalid_path :: proc(t: ^testing.T) {
	doc := init()
	defer destroy(&doc)
	workspace: Workspace
	testing.expect(t, workspace_init(&workspace))
	defer workspace_destroy(&workspace)
	a := workspace.allocator
	test_input(t, &doc, &workspace, `{"a":[1,2]}`)
	result := execute(&doc, .Get, {"$.a", "$["}, 3, a)
	testing.expect_value(t, result.reply.text, `{"$.a":[[1,2]]}`)
	result = execute(&doc, .Get, {"$.a", "FORMAT", "EXPAND"}, 2, a)
	testing.expect_value(t, result.reply.text, "[[1,2]]")
	result = execute(&doc, .Get, {"FORMAT", "EXPAND", "$.a"}, 2, a)
	testing.expect_value(t, result.reply.text, "ERR FORMAT argument is not supported on RESP2")
	result = execute(&doc, .Arr_Pop, {"$.a", "FORMAT", "EXPAND"}, 3, a)
	testing.expect_value(t, result.reply.items[0].text, "2")
	test_view(t, &doc, a, `{"a":[1]}`)
}

@(test)
index_field_values :: proc(t: ^testing.T) {
	doc := init()
	defer destroy(&doc)
	workspace: Workspace
	testing.expect(t, workspace_init(&workspace))
	defer workspace_destroy(&workspace)
	a := workspace.allocator
	test_input(t, &doc, &workspace, `{"g":"-1,2","t":["one","two"],"text":"phrase","n":[12,8.5],"invalid":[1,"x"],"v":[[1,2],[8,9]]}`)
	path, err := compile_path("$.v[*]", a)
	testing.expect(t, err == {})
	vectors := extract_field(doc.root, path, .Vector, a, 2)
	testing.expect_value(t, len(vectors.values), 2)
	testing.expect(t, !vectors.invalid && vectors.error == "")
	if len(vectors.values) == 2 {
		array := as_array(vectors.values[1])
		f, ok := number(array.items[0])
		testing.expect(t, ok && f == 8)
	}
	vectors = extract_field(doc.root, path, .Vector, a, 4)
	testing.expect(t, vectors.invalid)
	path, err = compile_path("$.t", a)
	tags := extract_field(doc.root, path, .Tag, a)
	testing.expect_value(t, len(tags.values), 2)
	path, err = compile_path("$.n[*]", a)
	nums := extract_field(doc.root, path, .Numeric, a)
	testing.expect_value(t, len(nums.values), 2)
	path, err = compile_path("$.invalid", a)
	testing.expect(t, extract_field(doc.root, path, .Numeric, a).invalid)
	path, err = compile_path("$.g", a)
	testing.expect_value(t, len(extract_field(doc.root, path, .Geo, a).values), 1)
	path, err = compile_path("$.text", a)
	testing.expect_value(t, len(extract_field(doc.root, path, .Text, a).values), 1)
	path, err = compile_path("$.missing", a)
	testing.expect_value(t, len(extract_field(doc.root, path, .Numeric, a).values), 0)
}

Fault_Allocator :: struct {
	backing: mem.Allocator,
	remaining: int,
}

fault_alloc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	fault := (^Fault_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			if fault.remaining == 0 {
				return nil, .Out_Of_Memory
			}
			fault.remaining -= 1
		}
	}
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
allocations_fail_with_consistent_content :: proc(t: ^testing.T) {
	fault := Fault_Allocator{backing = context.allocator}
	allocator := mem.Allocator{procedure = fault_alloc, data = &fault}
	workspace: Workspace
	testing.expect(t, workspace_init(&workspace))
	defer workspace_destroy(&workspace)
	a := workspace.allocator
	for budget in 0 ..< 72 {
		fault.remaining = budget
		v, err := parse(`{"a":1,"b":[2,"x\t"],"c":3,"d":4,"e":5,"f":6,"g":7,"h":8,"i":9,"j":10,"k":11,"l":12,"m":13,"n":14,"o":15,"p":16,"q":17,"r":18,"s":19}`, allocator)
		if err != {} {
			testing.expect_value(t, err.message, OUT_OF_MEMORY)
			testing.expect(t, v == nil)
		} else {
			testing.expect_value(t, content_memory(v), charge(v))
		}
		release(v, allocator)

		fault.remaining = 100
		doc := init(allocator)
		test_input(t, &doc, &workspace, `{"a":[1],"b":[2],"c":{"x":3}}`)
		fault.remaining = budget
		out := execute(&doc, .Arr_Append, {"$..*", `{"n":[1,"p"]}`, "4"}, 2, a)
		testing.expect(t, out.reply.kind != .Error || out.reply.text == OUT_OF_MEMORY)
		testing.expect_value(t, content_memory(doc.root), charge(doc.root))
		destroy(&doc)

		if budget < 12 {
			edits := [?][3]string {
				{"$.s", `"a string that is longer than the first one"`, ""},
				{"$.s", `"short"`, ""},
				{"$.a", `"text over an array, more than eight bytes"`, ""},
				{"$.new", `{"k":["a string of some length",2,3]}`, ""},
				{"$", `{"whole":["another document",{"x":1}]}`, ""},
				{"$.s", `" appended tail of some length"`, "append"},
			}
			for edit in edits {
				fault.remaining = 100
				doc = init(allocator)
				test_input(t, &doc, &workspace, `{"a":[1,"a string of some length"],"s":"a string of some length","n":7}`)
				before, _ := serialize(doc.root, {}, a)
				fault.remaining = budget
				if edit[2] == "append" {
					out = execute(&doc, .Str_Append, {edit[0], edit[1]}, 2, a)
				} else {
					out = execute(&doc, .Set, {edit[0], edit[1]}, 2, a)
				}
				testing.expect(t, out.reply.kind != .Error || out.reply.text == OUT_OF_MEMORY)
				testing.expect_value(t, content_memory(doc.root), charge(doc.root))
				if out.reply.kind == .Error && !out.changed {
					after, _ := serialize(doc.root, {}, a)
					testing.expect_value(t, after, before)
				}
				destroy(&doc)
				workspace_reset(&workspace)
			}
		}
	}
}
