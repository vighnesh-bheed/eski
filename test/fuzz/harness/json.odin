package fuzz_harness

import "core:bytes"
import jd "../../../src/jsondoc"
import vf "../../../src/vfilter"

PATH_DOCUMENT :: `{"a":{"b":[1,2.5,"x",true,null,{"c":-3}],"d":"text"},"e":[[],{}],"f":{"g":{"h":[{"i":1},{"i":2}]}},"n":12345678901234567890,"s":"é\n"}`

FILTER_ATTRIBUTES :: `{"year":1980,"rating":4.5,"genre":"drama","tags":["a","b"],"seen":true,"name":"x y","nothing":null}`

split_line :: proc(data: []u8) -> (head, tail: []u8) {
	at := bytes.index_byte(data, '\n')
	if at < 0 {
		return data, nil
	}
	return data[:at], data[at + 1:]
}

fuzz_json :: proc(data: []u8) -> bool {
	text := string(data)
	value, err := jd.parse(text)
	if value == nil {
		expect(len(err.message) > 0, "refused JSON text has no message")
		expect(len(jd.format_parse_error(err, true)) > 0, "refused JSON text formats to no error")
		return true
	}
	expect(err.message == "", "accepted JSON text also carries an error")
	first, failure := jd.serialize(value)
	expect(failure == "", "accepted JSON text does not print")
	again, err2 := jd.parse(first)
	expect(again != nil && err2.message == "", "printed JSON text does not parse back")
	second, failure2 := jd.serialize(again)
	expect(failure2 == "" && first == second, "printed JSON text prints differently after parsing back")
	pretty, failure3 := jd.serialize(value, {indent = "  ", newline = "\n", space = " "})
	expect(failure3 == "", "accepted JSON text does not print with indentation")
	third, err3 := jd.parse(pretty)
	expect(third != nil && err3.message == "", "indented JSON text does not parse back")
	fourth, _ := jd.serialize(third)
	expect(fourth == first, "indented JSON text parses back to another value")
	return true
}

fuzz_json_path :: proc(data: []u8) -> bool {
	head, tail := split_line(data)
	root, _ := jd.parse(string(tail))
	if root == nil {
		root, _ = jd.parse(PATH_DOCUMENT)
	}
	expect(root != nil, "the fixed document does not parse")
	path, err := jd.compile_path(string(head))
	if err != {} {
		expect(len(jd.path_error_text(err)) > 0, "a refused path has no error text")
		return true
	}
	result, failure := jd.select_path(root, path)
	if failure != "" {
		return true
	}
	expect(len(result.matches) <= jd.MAX_ITEMS, "a path selected more than the item limit")
	for match in result.matches {
		expect(match.value != nil, "a path selected a missing value")
		printed, problem := jd.serialize(match.value)
		expect(problem == "" && len(printed) > 0, "a selected value does not print")
	}
	return true
}

fuzz_vector_filter :: proc(data: []u8) -> bool {
	head, tail := split_line(data)
	program, near, err := vf.compile(string(head))
	if err != .None {
		expect(len(near) <= len(head), "a refused filter points past its text")
		return true
	}
	defer vf.program_destroy(&program)
	fixed, problem := vf.attribute_make(FILTER_ATTRIBUTES)
	expect(problem == nil, "the fixed attributes do not build")
	defer vf.attribute_destroy(&fixed)
	first := vf.evaluate(&program, &fixed)
	expect(first == vf.evaluate(&program, &fixed), "a filter answers differently on the same attributes")
	if tail != nil {
		attribute, trouble := vf.attribute_make(string(tail))
		if trouble == nil {
			_ = vf.evaluate(&program, &attribute)
			vf.attribute_destroy(&attribute)
		}
	}
	return true
}
