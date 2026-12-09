package main

import "base:runtime"
import "core:fmt"
import "core:testing"

@(private = "file")
release_test_drain :: proc() {
	for tries := 0; graveyard_len > 0 && tries < 4096; tries += 1 {
		db_tick()
	}
}

@(private = "file")
release_test_layout :: proc(tab: ^Table, groups: i64) -> (bytes: int) {
	ctrl := (tab.cap + 63) &~ 63
	starts := [3]int{ctrl, ctrl + tab.cap * size_of(Slot_Meta), ctrl + tab.cap * (size_of(Slot_Meta) + size_of(Key_Handle))}
	strides := [3]int{GROUP_SLOTS * size_of(Slot_Meta), GROUP_SLOTS * size_of(Key_Handle), GROUP_SLOTS * size_of(Val_Handle)}
	for start, k in starts {
		first := uintptr(tab.region) + uintptr(start)
		lo := (first + TABLE_RELEASE_GRAIN - 1) &~ uintptr(TABLE_RELEASE_GRAIN - 1)
		hi := (first + uintptr(strides[k] * int(groups))) &~ uintptr(TABLE_RELEASE_GRAIN - 1)
		if hi > lo {
			bytes += int(hi - lo)
		}
	}
	return
}

@(test)
table_release_takes_whole_blocks_of_migrated_slot_arrays :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	if len(dbs) == 0 {
		db_init()
	}
	for cap in ([]int{655_424, 983_136, 1 << 20}) {
		base := storage_table_allocated()
		tab := table_alloc(cap)
		ctrl := (cap + 63) &~ 63
		last := 0
		all := i64(tab.groups)
		for groups in ([]i64{0, 1, all / 8, all / 4, all / 3, all / 2, all - 1, all}) {
			got := table_released_bytes(&tab, groups)
			testing.expect_value(t, got, release_test_layout(&tab, groups))
			testing.expect(t, got >= last && got % TABLE_RELEASE_GRAIN == 0 && got <= tab.size - ctrl)
			last = got
		}
		half := all / 2
		first := table_release_groups(&tab, 0, half / 3)
		rest := table_release_groups(&tab, half / 3, half)
		testing.expect_value(t, first + rest, table_released_bytes(&tab, half))
		testing.expect_value(t, table_release_groups(&tab, half, half), 0)
		readable := true
		for i in 0 ..< cap {
			readable = readable && tab.ctrl[i] == CTRL_EMPTY
		}
		for i in int(half) * GROUP_SLOTS ..< cap {
			tab.slots[i].meta.stamp = 7
			tab.slots[i].key.bits = u64(i)
			tab.slots[i].val.bits = u64(i)
			readable = readable && tab.slots[i].meta.stamp == 7 && tab.slots[i].key.bits == u64(i) && tab.slots[i].val.bits == u64(i)
		}
		testing.expect(t, readable, "control bytes and unmigrated slots stay usable")
		size := tab.size
		testing.expect_value(t, storage_table_allocated() - base, size)
		table_detach(&tab)
		testing.expect_value(t, storage_table_allocated(), base)
		release_test_drain()
	}
}

@(test)
table_release_leaves_owner_partitions_whole :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	saved := owner_compact
	defer owner_compact = saved
	owner_compact = true
	e := compact_test_entry()
	d := compact_test_part(t, e, 0)
	rehashed, flushed := false, false
	for i := 0; !flushed && i < 20_000; i += 1 {
		owner_touch(d)
		compact_test_put(d, fmt.tprintf("owner-release-%d", i), "value")
		owner_settle()
		if d.rehash_idx < 0 || d.t[0].warm_at != TABLE_COLD_WARM {
			continue
		}
		testing.expect_value(t, db_rehash_freed_bytes(d), 0)
		for _ in 0 ..< 4 {
			db_tick()
		}
		testing.expect_value(t, db_rehash_freed_bytes(d), 0)
		if !rehashed {
			rehashed = true
			continue
		}
		if d.t[0].cap > 2 * TABLE_HEAP_MAX_CAP {
			owner_touch(d)
			db_flush_in(d, false)
			testing.expect(t, db_size_of(d) == 0 && d.rehash_idx < 0 && db_rehash_freed_bytes(d) == 0)
			owner_settle()
			flushed = true
		}
	}
	testing.expect(t, rehashed && flushed)
	compact_test_drop_spaces(e)
	free(e, runtime.heap_allocator())
	release_test_drain()
}
