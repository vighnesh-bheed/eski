package main

import "base:runtime"
import "core:testing"
import dt "doctable"
import fi "ftindex"

@(private = "file")
search_ids_partition :: proc(name: string) -> ^Search_Partition {
	index := search_find(name, search_scope())
	if index == nil {
		return nil
	}
	return index.partitions[search_scope()]
}

@(private = "file")
search_ids_cleanup :: proc(c: ^Conn) {
	set_test_call(c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "ids"})
	set_test_call(c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "jids"})
	db_flush_all()
	stats_reset()
}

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

@(test)
search_document_ids_renumber_when_exhausted :: proc(t: ^testing.T) {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 65536}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer runtime.heap_free(c.wbuf)
	defer search_ids_cleanup(&c)
	testing.expect_value(t, set_test_call(&c, cmd_ft_create, []string{"FT.CREATE", "ids", "PREFIX", "1", "d:", "SCHEMA", "t", "TEXT", "n", "NUMERIC"}), "+OK\r\n")
	set_test_call(&c, cmd_hset, []string{"HSET", "d:1", "t", "hello", "n", "1"})
	set_test_call(&c, cmd_hset, []string{"HSET", "d:2", "t", "world", "n", "2"})
	part := search_ids_partition("ids")
	testing.expect(t, part != nil)
	if part == nil {
		return
	}
	part.data.docs.last_id = dt.ID_LIMIT
	testing.expect_value(t, search_part_max_id(part), i64(dt.ID_LIMIT))
	testing.expect_value(t, set_test_call(&c, cmd_hset, []string{"HSET", "d:1", "t", "again", "n", "3"}), ":0\r\n")
	part = search_ids_partition("ids")
	testing.expect_value(t, dt.count(&part.data.docs), 2)
	testing.expect_value(t, dt.max_id(&part.data.docs), u32(3))
	testing.expect_value(t, search_part_max_id(part), i64(dt.ID_LIMIT) + 1)
	testing.expect_value(t, part.data.errors.failures, 0)
	id, found := dt.lookup(&part.data.docs, "d:1")
	testing.expect(t, found && id == 3)
	_, found = dt.lookup(&part.data.docs, "d:2")
	testing.expect(t, found)
	set_test_call(&c, cmd_hset, []string{"HSET", "d:3", "t", "third", "n", "4"})
	part = search_ids_partition("ids")
	testing.expect_value(t, dt.count(&part.data.docs), 3)
	testing.expect_value(t, search_part_max_id(part), i64(dt.ID_LIMIT) + 2)
}

@(test)
search_json_vector_ids_renumber_when_exhausted :: proc(t: ^testing.T) {
	if len(dbs) == 0 {
		db_init()
	}
	db_cur = &dbs[0]
	db_flush_all()
	c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 65536}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer runtime.heap_free(c.wbuf)
	defer search_ids_cleanup(&c)
	testing.expect_value(t, set_test_call(&c, cmd_ft_create, []string{"FT.CREATE", "jids", "ON", "JSON", "PREFIX", "1", "j:", "SCHEMA", "$.v", "AS", "v", "VECTOR", "FLAT", "6", "TYPE", "FLOAT32", "DIM", "2", "DISTANCE_METRIC", "L2"}), "+OK\r\n")
	testing.expect_value(t, set_test_call(&c, cmd_json, []string{"JSON.SET", "j:1", "$", "{\"v\":[1,2]}"}), "+OK\r\n")
	part := search_ids_partition("jids")
	testing.expect(t, part != nil)
	if part == nil {
		return
	}
	multi := (^fi.Multi_Vector_Source)(part.data.slots[0].vector.ctx)
	multi.last = max(u32)
	testing.expect_value(t, set_test_call(&c, cmd_json, []string{"JSON.SET", "j:2", "$", "{\"v\":[3,4]}"}), "+OK\r\n")
	part = search_ids_partition("jids")
	multi = (^fi.Multi_Vector_Source)(part.data.slots[0].vector.ctx)
	testing.expect(t, multi.last < 8)
	testing.expect_value(t, dt.count(&part.data.docs), 2)
	testing.expect_value(t, part.data.slots[0].vector.count(part.data.slots[0].vector.ctx), 2)
	testing.expect_value(t, part.data.errors.failures, 0)
}
