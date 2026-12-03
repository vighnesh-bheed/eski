package main

import "base:runtime"
import "core:fmt"
import "core:testing"

VECTOR_DEADLINE_CHUNK :: 256

@(test)
flat_scan_reads_the_clock_once_per_chunk :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	sizes := [?]int{600, 4200}
	reads: [2]int
	for n, at in sizes {
		if len(dbs) == 0 {
			db_init()
		}
		db_cur = &dbs[0]
		db_flush_all()
		c := Conn{fd = -1, db = db_cur, resp = 2, wcap = 1 << 20}
		c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
		testing.expect_value(t, set_test_call(&c, cmd_ft_create, []string{"FT.CREATE", "vdl", "PREFIX", "1", "vdl:", "SCHEMA", "v", "VECTOR", "FLAT", "6", "TYPE", "FLOAT32", "DIM", "4", "DISTANCE_METRIC", "L2"}), "+OK\r\n")
		vec: [4]f32
		for i in 0 ..< n {
			vec = {f32(i % 97) / 97, f32(i % 31) / 31, f32(i % 7), f32(i) / f32(n)}
			set_test_call(&c, cmd_hset, []string{"HSET", fmt.tprintf("vdl:%d", i), "v", string(([^]u8)(&vec)[:16])})
		}
		probe := [4]f32{0.5, 0.5, 3, 0.5}
		search_work = {}
		reply := set_test_call(&c, cmd_ft_search, []string{"FT.SEARCH", "vdl", "*=>[KNN 3 @v $q AS d]", "PARAMS", "2", "q", string(([^]u8)(&probe)[:16]), "SORTBY", "d", "RETURN", "1", "d", "DIALECT", "2"})
		testing.expectf(t, len(reply) > 4 && reply[:4] == "*7\r\n", "%d vectors: the search answered %q", n, reply[:min(len(reply), 80)])
		reads[at] = search_work[.Clock_Reads]
		set_test_call(&c, cmd_ft_dropindex, []string{"FT.DROPINDEX", "vdl"})
		db_flush_all()
		stats_reset()
		runtime.heap_free(c.wbuf)
		search_work = {}
	}
	testing.expectf(t, reads[0] >= sizes[0] / VECTOR_DEADLINE_CHUNK && reads[1] >= sizes[1] / VECTOR_DEADLINE_CHUNK, "%d clock reads for %d vectors, %d for %d", reads[0], sizes[0], reads[1], sizes[1])
	testing.expectf(t, reads[1] - reads[0] >= (sizes[1] - sizes[0]) / VECTOR_DEADLINE_CHUNK - 1, "%d more clock reads for %d more vectors", reads[1] - reads[0], sizes[1] - sizes[0])
	testing.expectf(t, reads[1] <= sizes[1] / VECTOR_DEADLINE_CHUNK + 16, "%d clock reads for %d vectors", reads[1], sizes[1])
}
