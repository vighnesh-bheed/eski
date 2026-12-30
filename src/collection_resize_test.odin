package main

import "core:fmt"
import "core:testing"
import st "settype"
import zt "zsettype"

RESIZE_TEST_FULL :: 3072

@(private = "file")
resize_test_fill :: proc(c: ^Conn, first, last: int) {
	for i in first ..= last {
		member := fmt.tprintf("m%d", i)
		set_test_call(c, cmd_hset, []string{"HSET", "resize-hash", member, "v"})
		set_test_call(c, cmd_sadd, []string{"SADD", "resize-set", member})
		set_test_call(c, cmd_zadd, []string{"ZADD", "resize-zset", fmt.tprintf("%d", i), member})
	}
}

@(private = "file")
resize_test_moving :: proc(t: ^testing.T, want: bool, loc := #caller_location) {
	hash_view, set_view, zset_view: Object_View
	h := hash_of(db_find(set_test_bytes("resize-hash")), &hash_view)
	s := set_test_find("resize-set", &set_view)
	_, z, _ := zset_lookup(set_test_bytes("resize-zset"), true, &zset_view)
	testing.expect_value(t, h.table.resize != nil, want, loc = loc)
	testing.expect_value(t, s.table.resize != nil, want, loc = loc)
	testing.expect_value(t, z.sl.resize != nil, want, loc = loc)
}

@(private = "file")
resize_test_ticks :: proc(count: int) {
	for _ in 0 ..< count {
		hash_resize_tick()
		set_resize_tick()
		zset_resize_tick()
	}
}

@(test)
collection_resizes_follow_only_their_own_writes_with_labels_on :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	c := hash_test_setup()
	defer {
		hash_test_cleanup(&c)
		set_test_cleanup()
		for i := 0; i < 1024 && zt.maintenance_pending(); i += 1 {
			zt.maintenance_release()
		}
	}
	saved := labels_on
	defer {
		labels_on = saved
		collections_resize_by_writes(saved)
	}
	labels_on = false
	collections_resize_by_writes(false)
	resize_test_fill(&c, 1, RESIZE_TEST_FULL + 1)
	resize_test_moving(t, true)
	testing.expect(t, collections_upkeep_due())
	labels_on = true
	resize_test_ticks(4096)
	labels_on = false
	resize_test_moving(t, true)
	collections_resize_by_writes(true)
	resize_test_fill(&c, RESIZE_TEST_FULL + 2, RESIZE_TEST_FULL + 1 + RESIZE_TEST_FULL / (st.RESIZE_WRITE_MOVES * COLLECTION_WRITE_SCALE))
	resize_test_moving(t, false)
	db_flush_all()
	collections_resize_by_writes(false)
	resize_test_fill(&c, 1, RESIZE_TEST_FULL + 1)
	resize_test_moving(t, true)
	for i := 0; i < 4096 && collections_upkeep_due(); i += 1 {
		resize_test_ticks(1)
	}
	resize_test_moving(t, false)
	testing.expect_value(t, hash_test_length("resize-hash"), RESIZE_TEST_FULL + 1)
}
