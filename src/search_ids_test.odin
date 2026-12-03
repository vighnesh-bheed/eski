package main

import "base:runtime"
import "core:testing"
import fi "ftindex"

@(test)
search_definition_buildable_matches_the_partition_build :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for m in ([?]string{"1", "2", "32767", "32768", "99999999"}) {
		argv := []string{"FT.CREATE", "x", "SCHEMA", "v", "VECTOR", "HNSW", "8", "TYPE", "FLOAT32", "DIM", "2", "DISTANCE_METRIC", "L2", "M", m}
		args := make([][]u8, len(argv), context.temp_allocator)
		for arg, i in argv {
			args[i] = set_test_bytes(arg)
		}
		spec, err := search_create_parse(args)
		testing.expect_value(t, err, "")
		testing.expect(t, search_definition_buildable(spec.definition, false))
		testing.expect(t, search_definition_buildable(spec.definition, true))
		broken := spec.definition
		fields := make([]fi.Field, len(broken.fields), context.temp_allocator)
		copy(fields, broken.fields)
		fields[0].vector.dim = 0
		broken.fields = fields
		testing.expect(t, !search_definition_buildable(broken, false))
	}
}
