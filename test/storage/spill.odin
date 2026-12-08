package main

import "base:intrinsics"
import "core:fmt"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

spill_ceiling :: proc(db: ^Db) {
	data, err := virtual.reserve(SLAB_RESERVE)
	check(err == nil && linux.madvise(raw_data(data), SLAB_RESERVE, .NOHUGEPAGE) == .NONE, "reserve a slab whose next run is its last")
	start := SLAB_RESERVE - SLAB_RUN
	intrinsics.atomic_add_explicit(&storage_slab_virtual, SLAB_RESERVE, .Relaxed)
	intrinsics.atomic_add_explicit(&storage_slab_writable, start, .Relaxed)
	db.slab = Slab{base = raw_data(data), top = start, committed = start}
}

spill_bytes :: proc(buf: []u8, n: int, seed: int) -> string {
	for i in 0 ..< n {
		buf[i] = u8('a' + (i * 7 + seed) % 26)
	}
	return string(buf[:n])
}

spill_forms :: proc(key: string) -> (key_form, val_form: u8) {
	e := db_find_notouch(transmute([]u8)key)
	check(e != nil, "the key is present")
	return e.kp.small.tag.key_form, e.kp.small.tag.val_form
}

spill_text :: proc(key: string) -> string {
	e := db_find_notouch(transmute([]u8)key)
	check(e != nil && entry_type(e) == .String, "the key holds a string")
	return string(e.val)
}

spill_counts :: proc(db: ^Db, live, objs, bytes: int) -> bool {
	return db.slab.live == live && db.heap_objs == objs && db.heap_bytes == bytes
}

spill_slack :: proc() -> int {
	slack := 0
	for &d in dbs {
		for &t in d.t {
			for i in 0 ..< t.cap {
				if t.ctrl[i] & 0x80 == 0 {
					continue
				}
				kp := &t.slots[i].key
				if kp.small.tag.key_form == FORM_HEAP {
					extra := DEADLINE_BYTES if kp.heap.timed != 0 else 0
					slack += heap_chunk_bytes(rawptr(kp.heap.addr - uintptr(extra))) - (^int)(kp.heap.addr)^ - 8 - extra
				}
				if kp.small.tag.val_form == FORM_HEAP {
					bs := (^Big_Str)(t.slots[i].val.ref.addr)
					slack += heap_chunk_bytes(bs) - BIG_STR_BYTES + heap_chunk_bytes(bs.data) - int(bs.cap)
				}
			}
		}
	}
	return slack
}

spill_payload :: proc(reply: []u8) -> string {
	text := string(reply)
	line := strings.index(text, "\r\n")
	check(len(text) > 0 && text[0] == '$' && line > 0, "DUMP answers a bulk string")
	n, ok := strconv.parse_int(text[1:line])
	check(ok && n == len(text) - line - 4, "the DUMP reply declares its exact length")
	return text[line + 2:][:n]
}

spill_values :: proc() {
	db := db_cur
	spill_ceiling(db)
	buf: [512]u8
	name: [32]u8
	cells := SLAB_RUN / 64
	put("a", spill_bytes(buf[:], 64, 0))
	kf, vf := spill_forms("a")
	check(kf == FORM_INLINE + 1 && vf == FORM_SLAB && db.slab.top == SLAB_RESERVE && spill_counts(db, 64, 0, 0), "the first value takes the last run below the ceiling")
	put("spilled-key-01", spill_bytes(buf[:], 100, 1))
	kf, vf = spill_forms("spilled-key-01")
	check(kf == FORM_HEAP && vf == FORM_HEAP, "a new key and a new value that find no slab space take their heap forms")
	check(spill_counts(db, 64, 2, 14 + 8 + 100 + BIG_STR_BYTES) && db_used_memory == 64 + db.heap_bytes, "spilled bytes are charged to the same database as heap bytes")
	e := db_find(transmute([]u8)string("spilled-key-01"))
	check(string(e.val) == spill_bytes(buf[:], 100, 1) && e.cap == 100 && entry_encoding(e) == "raw", "a spilled value reads back with its length, room and encoding")
	put("spilled-key-02", "twenty bytes of text")
	put("spilled-key-03", "1234567890123")
	check(entry_encoding(db_find(transmute([]u8)string("spilled-key-02"))) == "embstr" && entry_encoding(db_find(transmute([]u8)string("spilled-key-03"))) == "int", "spilled values keep the encodings of slab values")
	_, vf = spill_forms("spilled-key-03")
	check(vf == FORM_HEAP && spill_counts(db, 64, 6, 22 + 116 + 22 + 36 + 22 + 29), "every spilled key and value is counted once")
	put("b", "tiny")
	kf, vf = spill_forms("b")
	check(kf == FORM_INLINE + 1 && vf == FORM_INLINE + 4 && db.heap_objs == 6, "inline keys and values need no space at the ceiling")
	for i in 1 ..< cells {
		put(fmt.bprintf(name[:], "k%04d", i), spill_bytes(buf[:], 64, i))
	}
	check(db.slab.live == SLAB_RUN && db.heap_objs == 6, "values of the run's size class fill the last run")
	put("kfull", spill_bytes(buf[:], 64, 5000))
	_, vf = spill_forms("kfull")
	check(vf == FORM_HEAP && spill_counts(db, SLAB_RUN, 7, 247 + 64 + BIG_STR_BYTES), "a value of the filled size class spills too")
	put("kfull", spill_bytes(buf[:], 64, 5001))
	_, vf = spill_forms("kfull")
	check(vf == FORM_HEAP && spill_counts(db, SLAB_RUN, 7, 247 + 80) && spill_text("kfull") == spill_bytes(buf[:], 64, 5001), "a spilled value is rewritten in its heap form while the slab stays full")
	db_remove(transmute([]u8)string("k0001"))
	put("kfull", spill_bytes(buf[:], 64, 5002))
	_, vf = spill_forms("kfull")
	check(vf == FORM_SLAB && spill_counts(db, SLAB_RUN, 6, 247) && spill_text("kfull") == spill_bytes(buf[:], 64, 5002), "a rewritten spilled value returns to the slab when a cell is free")
	audit(spill_slack())

	storage_command(cmd_append, "APPEND", "k0002", "x")
	e = db_find(transmute([]u8)string("k0002"))
	check(e.kp.small.tag.val_form == FORM_HEAP && len(e.val) == 65 && e.cap == 128 && string(e.val[:64]) == spill_bytes(buf[:], 64, 2) && e.val[64] == 'x', "an append that outgrows its slab cell at the ceiling moves the value to the heap intact")
	check(spill_counts(db, SLAB_RUN - 64, 7, 247 + 128 + BIG_STR_BYTES), "the outgrown cell is returned and the heap block charged")
	storage_command(cmd_append, "APPEND", "spilled-key-01", "0123456789")
	e = db_find(transmute([]u8)string("spilled-key-01"))
	check(e.kp.small.tag.val_form == FORM_HEAP && len(e.val) == 110 && e.cap == 200 && string(e.val[:100]) == spill_bytes(buf[:], 100, 1) && string(e.val[100:]) == "0123456789", "an append to a spilled value grows its heap block")
	check(spill_counts(db, SLAB_RUN - 64, 7, 247 + 144 + 100), "the grown block is charged by its new room")
	storage_command(cmd_setrange, "SETRANGE", "k0003", "100", "tail")
	e = db_find(transmute([]u8)string("k0003"))
	padded := true
	for b in e.val[64:100] {
		padded = padded && b == 0
	}
	check(e.kp.small.tag.val_form == FORM_HEAP && len(e.val) == 104 && padded && string(e.val[:64]) == spill_bytes(buf[:], 64, 3) && string(e.val[100:]) == "tail", "a range write past the slab cell at the ceiling moves the value to the heap intact")
	check(spill_counts(db, SLAB_RUN - 128, 8, 491 + 104 + BIG_STR_BYTES), "the range write frees its cell and charges the heap block")
	storage_command(cmd_append, "APPEND", "spilled-key-02", "!")
	check(spill_text("spilled-key-02") == "twenty bytes of text!" && entry_encoding(db_find(transmute([]u8)string("spilled-key-02"))) == "raw", "an appended spilled value turns raw like a slab value")
	audit(spill_slack())

	long_name: [60]u8
	long := spill_bytes(long_name[:], 60, 11)
	put(long, "tiny")
	kf, _ = spill_forms(long)
	check(kf == FORM_SLAB, "a key of the run's size class takes a freed cell")
	heap_before := db.heap_bytes
	due := srv.now_ms + 60000
	entry_set_expire(db_find(transmute([]u8)long), due)
	e = db_find(transmute([]u8)long)
	check(e.kp.small.tag.key_form == FORM_HEAP && key_timed(e.kp^) && e.expire_at == due && db.expires == 1 && string(e.val) == "tiny", "a deadline whose key cell finds no slab space is kept beside a heap key")
	check(db.heap_bytes == heap_before + 60 + 8 + DEADLINE_BYTES, "the timed heap key is charged its bytes, length word and deadline")
	entry_set_expire(db_find(transmute([]u8)long), 0)
	kf, _ = spill_forms(long)
	check(kf == FORM_SLAB && db.expires == 0 && db.heap_bytes == heap_before, "a cleared deadline returns the key to its slab cell")
	entry_set_expire(db_find(transmute([]u8)string("a")), due)
	e = db_find(transmute([]u8)string("a"))
	check(e.kp.small.tag.key_form == FORM_HEAP && e.expire_at == due && string(e.val) == spill_bytes(buf[:], 64, 0) && db.heap_bytes == heap_before + 1 + 8 + DEADLINE_BYTES, "a short key with a deadline spills its timed cell and is still found")
	entry_set_expire(db_find(transmute([]u8)string("spilled-key-03")), 1)
	check(db_find(transmute([]u8)string("spilled-key-03")) == nil && db.expires == 1 && db.heap_bytes == heap_before + 17 - 22 - 29, "an expired spilled key releases its key and value exactly")
	audit(spill_slack())

	storage_command(cmd_rename, "RENAME", "k0004", "renamed-long-key-04")
	kf, vf = spill_forms("renamed-long-key-04")
	check(kf == FORM_HEAP && vf == FORM_SLAB && spill_text("renamed-long-key-04") == spill_bytes(buf[:], 64, 4), "a rename to a longer name at the ceiling spills the key and keeps the value's cell")
	storage_command(cmd_copy, "COPY", "spilled-key-01", "copied-long-key-05")
	kf, vf = spill_forms("copied-long-key-05")
	check(kf == FORM_HEAP && vf == FORM_HEAP && spill_text("copied-long-key-05") == spill_text("spilled-key-01"), "a copy at the ceiling spills the new key and value")
	dumped := storage_capture(cmd_dump, 2, "DUMP", "spilled-key-02")
	defer mem_free(raw_data(dumped))
	storage_command(cmd_restore, "RESTORE", "restored-key-06", "0", spill_payload(dumped))
	kf, vf = spill_forms("restored-key-06")
	check(kf == FORM_HEAP && vf == FORM_HEAP && spill_text("restored-key-06") == "twenty bytes of text!", "a restored payload at the ceiling spills and reads back")
	audit(spill_slack())

	target := &dbs[1]
	spill_ceiling(target)
	db_cur = target
	put("z", spill_bytes(buf[:], 200, 9))
	db_cur = db
	source_live := db.slab.live
	check(db_move(db, target, transmute([]u8)string("k0005")), "MOVE into a database whose slab is full succeeds")
	db_cur = target
	_, vf = spill_forms("k0005")
	check(vf == FORM_HEAP && spill_text("k0005") == spill_bytes(buf[:], 64, 5) && spill_counts(target, slab_size_of(200), 1, 64 + BIG_STR_BYTES), "a moved slab value spills in the destination and is charged there")
	db_cur = db
	check(db.slab.live == source_live - 64 && db_find(transmute([]u8)string("k0005")) == nil, "the moved value leaves the source slab")
	audit(spill_slack())

	for i in 6 ..< cells {
		check(spill_text(fmt.bprintf(name[:], "k%04d", i)) == spill_bytes(buf[:], 64, i), "values stored before the ceiling stay in place and readable")
	}
	entry_set_expire(db_find(transmute([]u8)string("copied-long-key-05")), due)
	entry_set_expire(db_find(transmute([]u8)string("restored-key-06")), due)
	old_policy := maxmemory_policy
	old_timer := evict_timer
	maxmemory_policy = .Volatile_Ttl
	evict_timer = false
	evicted := stat_evicted_keys
	objs := db.heap_objs
	maxmemory_bytes = u64(mem_used() - 64)
	result := perform_evictions()
	over, _ := memory_state_over()
	maxmemory_bytes = 0
	maxmemory_policy = old_policy
	evict_timer = old_timer
	check(result == .Ok && !over && stat_evicted_keys > evicted && db.heap_objs < objs, "spilled keys are evicted under maxmemory and give their bytes back")
	audit(spill_slack())

	for db_size_of(db) > 0 || db_size_of(target) > 0 {
		d := db if db_size_of(db) > 0 else target
		db_cur = d
		key, ok := db_random_key()
		check(ok, "a database with keys offers one")
		n := len(key)
		intrinsics.mem_copy_non_overlapping(&buf[0], raw_data(key), n)
		found, _ := db_remove(buf[:n])
		check(found, "the offered key is removed")
	}
	db_cur = db
	check(spill_counts(db, 0, 0, 0) && spill_counts(target, 0, 0, 0) && db_used_memory == 0, "deleting every key returns every slab and heap byte")
	storage_clear()
	put("spilled-key-02", "twenty bytes of text!")
	_, vf = spill_forms("spilled-key-02")
	plain := storage_capture(cmd_dump, 2, "DUMP", "spilled-key-02")
	defer mem_free(raw_data(plain))
	check(vf == FORM_SLAB && string(plain) == string(dumped), "DUMP of a spilled value equals DUMP of the same value in a slab cell")
	storage_clear()
}
