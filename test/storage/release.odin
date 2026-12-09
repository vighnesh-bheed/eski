package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

RELEASE_CAP :: 1 << 20
RELEASE_KEYS :: 24000
RELEASE_HEAP_EVERY :: 1000
RELEASE_TIMED_EVERY :: 7
RELEASE_DEADLINE :: i64(1) << 45

release_tail := "abcdefghijklmnopqrstuvwxyz"

release_key :: proc(buf: []u8, i: int) -> string {
	return fmt.bprintf(buf, "release-%d", i)
}

release_value :: proc(buf: []u8, i: int) -> string {
	if i % RELEASE_HEAP_EVERY == 0 {
		for j in 0 ..< 5000 {
			buf[j] = u8('a' + (i + j) % 26)
		}
		return string(buf[:5000])
	}
	return fmt.bprintf(buf, "value-%d-%s", i, release_tail[:i % 27])
}

release_mapped :: proc() -> int {
	return storage_table_mapped - storage_retired[.Table]
}

release_build :: proc() -> (digest: [20]u8) {
	kbuf: [32]u8
	vbuf: [5000]u8
	db_cur.t[0] = table_alloc(RELEASE_CAP)
	for i in 0 ..< RELEASE_KEYS {
		key := transmute([]u8)release_key(kbuf[:], i)
		value := transmute([]u8)release_value(vbuf[:], i)
		if i % RELEASE_TIMED_EVERY == 0 {
			e, _ := db_upsert_timed(key, RELEASE_DEADLINE)
			entry_assign(e, value)
			entry_set_expire(e, RELEASE_DEADLINE)
		} else {
			e, _ := db_upsert(key)
			entry_assign(e, value)
		}
	}
	put("release-extra", "x")
	removed, _ := db_remove(transmute([]u8)string("release-extra"))
	check(removed && db_cur.rehash_idx == 0 && db_cur.t[0].cap == RELEASE_CAP && db_cur.t[1].cap < RELEASE_CAP, "removing a key from a sparse table starts an incremental shrink")
	persist_dataset_digest(&digest)
	return
}

release_advance :: proc(target: i64) {
	kbuf: [32]u8
	for i := 0; db_cur.rehash_idx >= 0 && db_cur.rehash_idx < target; i += 1 {
		db_upsert(transmute([]u8)release_key(kbuf[:], i % RELEASE_KEYS))
	}
	check(db_cur.rehash_idx >= target && db_cur.rehash_idx < i64(db_cur.t[0].groups), "writes advance the migration without finishing it")
	for tries := 0; db_cur.rehash_freed < db_cur.rehash_idx && tries < 1000; tries += 1 {
		db_tick()
	}
	check(db_cur.rehash_freed == db_cur.rehash_idx, "maintenance releases up to the migration cursor")
}

release_protected :: proc(base: [^]u8, size: int) -> (bytes: int) {
	data, err := os.read_entire_file("/proc/self/maps", context.allocator)
	check(err == nil, "read the process mappings")
	defer delete(data)
	lo, hi := u64(uintptr(base)), u64(uintptr(base)) + u64(size)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		dash := strings.index_byte(line, '-')
		space := strings.index_byte(line, ' ')
		check(dash > 0 && space > dash && len(line) >= space + 5, "a mapping line has a range and permissions")
		start, sok := strconv.parse_u64_of_base(line[:dash], 16)
		end, eok := strconv.parse_u64_of_base(line[dash + 1:space], 16)
		check(sok && eok, "a mapping range parses")
		if line[space + 1:space + 5] != "---p" || end <= lo || start >= hi {
			continue
		}
		from, to := max(start, lo), min(end, hi)
		pages := make([]b8, (to - from) / TABLE_PAGE)
		defer delete(pages)
		check(linux.mincore(rawptr(uintptr(from)), uint(to - from), pages) == .NONE, "residency of a released range")
		for page in pages {
			check(u8(page) & 1 == 0, "a released page holds no memory")
		}
		bytes += int(to - from)
	}
	return
}

release_exact :: proc(d: ^Db) {
	freed := db_rehash_freed_bytes(d)
	check(d.rehash_idx >= 0 && freed > 0 && freed == table_released_bytes(&d.t[0], d.rehash_freed), "a migrating source has released whole blocks")
	held := d.t[0].size + d.t[1].size + d.next.size - freed
	check(storage_table_allocated() == held && release_mapped() == held, "table counters drop by exactly the released bytes")
	overhead := mem_overhead()
	check(mem_db_overhead(d) == held && overhead.lut == held && overhead.rehashing == d.t[0].size - freed, "memory figures report the unreleased bytes")
	check(release_protected(d.t[0].region, d.t[0].size) == freed, "the released blocks are the only inaccessible pages of the source mapping")
}

release_read :: proc(digest: [20]u8) {
	kbuf: [32]u8
	vbuf: [5000]u8
	for i in 0 ..< RELEASE_KEYS {
		e := db_find(transmute([]u8)release_key(kbuf[:], i))
		check(e != nil && string(e.val) == release_value(vbuf[:], i), "every key keeps its value beside released pages")
	}
	seen := make([]bool, RELEASE_KEYS)
	defer delete(seen)
	cursor: u64 = 0
	for {
		cursor = db_scan(cursor, 1000, nil, false)
		for name in key_scratch {
			index, ok := strconv.parse_int(strings.trim_prefix(name, "release-"))
			check(ok && index >= 0 && index < RELEASE_KEYS, "SCAN returns only stored keys")
			seen[index] = true
		}
		if cursor == 0 {
			break
		}
	}
	for found in seen {
		check(found, "a complete SCAN returns every key")
	}
	db_keys(nil, true)
	check(len(key_scratch) == RELEASE_KEYS, "KEYS returns every key")
	for _ in 0 ..< 200 {
		name, ok := db_random_key()
		check(ok && strings.has_prefix(name, "release-"), "RANDOMKEY draws a stored key")
	}
	picks: [16]Evict_Sample
	check(db_evict_sample(db_cur, picks[:], false, .Lru) > 0 && db_evict_sample(db_cur, picks[:], true, .Ttl) > 0, "eviction samples only live slots")
	got: [20]u8
	persist_dataset_digest(&got)
	check(got == digest, "the dataset digest is unchanged")
}

release_fork :: proc(digest: [20]u8) {
	pid, err := linux.fork()
	check(err == .NONE, "fork beside released pages")
	if pid == 0 {
		release_read(digest)
		db_flush_all(false)
		settle()
		linux.exit_group(0)
	}
	status: u32
	_, werr := linux.waitpid(pid, &status, {}, nil)
	check(werr == .NONE && status == 0, "a forked snapshot reads and releases a migrating source")
}

rehash_release :: proc() {
	saved, now := cfg.activerehashing, srv.now_ms
	cfg.activerehashing = false
	defer cfg.activerehashing, srv.now_ms = saved, now
	digest := release_build()
	half := i64(db_cur.t[0].groups / 2)
	release_advance(half)
	release_exact(db_cur)
	release_read(digest)
	release_fork(digest)
	release_exact(db_cur)
	db_swap(0, 1)
	db_cur = &dbs[1]
	check(dbs[0].rehash_idx < 0 && dbs[0].rehash_freed == 0, "SWAPDB carries the release state with its database")
	release_advance(half + half / 2)
	release_exact(db_cur)
	db_swap(0, 1)
	db_cur = &dbs[0]
	release_exact(db_cur)
	release_read(digest)
	srv.now_ms = RELEASE_DEADLINE + 1
	check(db_quota_expire(db_cur, srv.now_ms) && db_size() == RELEASE_KEYS - (RELEASE_KEYS + RELEASE_TIMED_EVERY - 1) / RELEASE_TIMED_EVERY, "expiry erases timed keys from both tables")
	srv.now_ms = now
	release_exact(db_cur)
	cfg.activerehashing = true
	settle()
	check(db_cur.rehash_idx < 0 && db_cur.rehash_freed == 0 && db_rehash_freed_bytes(db_cur) == 0, "the swap returns the released bytes")
	audit(spill_slack())
	storage_clear()
	for lazy in ([]bool{false, true}) {
		cfg.activerehashing = false
		release_build()
		release_advance(half)
		release_exact(db_cur)
		db_flush_in(db_cur, lazy)
		check(db_cur.rehash_freed == 0, "a flush returns the released bytes")
		audit()
		storage_clear()
	}
	fmt.printf("PASS storage rehash release checks=%d\n", checks)
}
