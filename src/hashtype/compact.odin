package hashtype

import "base:intrinsics"
import lp "../listpack"

COMPACT_SLOTS_MAX :: 64
COMPACT_CONTENT_DEFAULT :: 4096
COMPACT_CONTENT_CEILING :: 32768
COMPACT_ROW_HEADER :: 4
COMPACT_TRIM_BYTES :: 32

compact_content_limit: int = COMPACT_CONTENT_DEFAULT

Compact :: struct {
	used:    u32,
	content: u32,
	count:   u16,
	cap:     u16,
}

#assert(size_of(Compact) == 12 && align_of(Compact) == 4)
#assert(size_of(Compact) + 2 * COMPACT_SLOTS_MAX + COMPACT_CONTENT_CEILING <= 65535)
#assert(COMPACT_SLOTS_MAX * size_of(Slot) <= SLOTS_HEAP_LIMIT)

is_compact :: #force_inline proc "contextless" (h: Hash) -> bool {
	return h.encoding == .Hashtable && h.table == nil
}

compact_of :: #force_inline proc "contextless" (h: Hash) -> ^Compact {
	return cast(^Compact)h.lp
}

compact_slots :: #force_inline proc "contextless" (c: ^Compact) -> [^]u16 {
	return cast([^]u16)(uintptr(c) + size_of(Compact))
}

compact_row :: #force_inline proc "contextless" (c: ^Compact, at: int) -> [^]u8 {
	return cast([^]u8)(uintptr(c) + uintptr(at))
}

compact_flen :: #force_inline proc "contextless" (row: [^]u8) -> int {
	return int(row[0]) | (int(row[1]) << 8)
}

compact_vlen :: #force_inline proc "contextless" (row: [^]u8) -> int {
	return int(row[2]) | (int(row[3]) << 8)
}

compact_field :: #force_inline proc "contextless" (row: [^]u8) -> []u8 {
	return row[COMPACT_ROW_HEADER:COMPACT_ROW_HEADER + compact_flen(row)]
}

compact_value :: #force_inline proc "contextless" (row: [^]u8) -> []u8 {
	start := COMPACT_ROW_HEADER + compact_flen(row)
	return row[start:start + compact_vlen(row)]
}

compact_cost :: #force_inline proc "contextless" (flen, vlen: int) -> int {
	return lp.content_block(size_of(Blob) + flen + vlen)
}

compact_limit :: #force_inline proc "contextless" () -> int {
	return min(compact_content_limit, COMPACT_CONTENT_CEILING)
}

compact_admits :: #force_inline proc "contextless" (capacity, content: int) -> bool {
	return capacity <= COMPACT_SLOTS_MAX && content <= compact_limit()
}

table_compactable :: #force_inline proc "contextless" (t: ^Table) -> bool {
	return t.resize == nil && t.vol_len == 0 && compact_admits(t.cap, t.blob_content)
}

settle :: #force_inline proc "contextless" (h: Hash) {
	if h.encoding == .Hashtable && h.table != nil && table_compactable(h.table) {
		compact_deflate(h)
	}
}

compact_new :: proc "contextless" (capacity: int, room: int = 0) -> ^Compact {
	bytes := size_of(Compact) + 2 * capacity
	c := cast(^Compact)mem_alloc_uninitialized(bytes + room)
	resize_require(c != nil)
	c.used = u32(bytes)
	c.content = 0
	c.count = 0
	c.cap = u16(capacity)
	slots := compact_slots(c)
	for slot in 0 ..< capacity {
		slots[slot] = 0
	}
	return c
}

table_begin :: proc "contextless" (h: Hash, expected: int, room: int = 0) {
	capacity := cap_for(expected)
	if room >= 0 && compact_admits(capacity, room) {
		h.lp = cast([^]u8)compact_new(capacity, room)
		h.table = nil
	} else {
		h.lp = nil
		h.table = table_make(expected)
	}
}

compact_put :: proc "contextless" (row: [^]u8, field, value: []u8) {
	row[0] = u8(len(field))
	row[1] = u8(len(field) >> 8)
	row[2] = u8(len(value))
	row[3] = u8(len(value) >> 8)
	copy(row[COMPACT_ROW_HEADER:COMPACT_ROW_HEADER + len(field)], field)
	copy(row[COMPACT_ROW_HEADER + len(field):COMPACT_ROW_HEADER + len(field) + len(value)], value)
}

compact_fit :: proc "contextless" (h: Hash, bytes: int) -> ^Compact {
	c := cast(^Compact)mem_realloc(h.lp, bytes)
	resize_require(c != nil)
	h.lp = cast([^]u8)c
	return c
}

compact_size :: proc "contextless" (h: Hash, bytes: int) -> ^Compact {
	room := mem_usable_size(h.lp)
	if bytes > room || room - bytes >= COMPACT_TRIM_BYTES {
		return compact_fit(h, bytes)
	}
	return compact_of(h)
}

compact_trim :: proc "contextless" (h: Hash) {
	if h.encoding == .Hashtable && h.table == nil && h.lp != nil {
		compact_size(h, int(compact_of(h).used))
	}
}

compact_holds :: #force_inline proc "contextless" (h: Hash, text: []u8) -> bool {
	if len(text) == 0 {
		return false
	}
	at := uintptr(raw_data(text))
	start := uintptr(h.lp)
	return at >= start && at < start + uintptr(compact_of(h).used)
}

compact_find :: proc "contextless" (c: ^Compact, field: []u8, hash: u64) -> int {
	capacity := int(c.cap)
	if capacity == 0 {
		return -1
	}
	slots := compact_slots(c)
	mask := capacity - 1
	slot := int(hash & u64(mask))
	for _ in 0 ..< capacity {
		at := int(slots[slot])
		if at == 0 {
			return -1
		}
		if bytes_equal(compact_field(compact_row(c, at)), field) {
			return slot
		}
		slot = (slot + 1) & mask
	}
	return -1
}

compact_lookup :: #force_inline proc(h: Hash, field: []u8) -> (value: []u8, found: bool) {
	c := compact_of(h)
	slot := compact_find(c, field, hash_field(field))
	if slot < 0 {
		return nil, false
	}
	return compact_value(compact_row(c, int(compact_slots(c)[slot]))), true
}

compact_place :: proc "contextless" (c: ^Compact, hash: u64, at: int) {
	slots := compact_slots(c)
	mask := int(c.cap) - 1
	slot := int(hash & u64(mask))
	for slots[slot] != 0 {
		slot = (slot + 1) & mask
	}
	slots[slot] = u16(at)
}

compact_append :: proc "contextless" (h: Hash, field, value: []u8, hash: u64) {
	c := compact_of(h)
	at := int(c.used)
	span := COMPACT_ROW_HEADER + len(field) + len(value)
	if at + span > mem_usable_size(h.lp) {
		c = compact_fit(h, at + span)
	}
	compact_put(compact_row(c, at), field, value)
	c.used = u32(at + span)
	c.content += u32(compact_cost(len(field), len(value)))
	c.count += 1
	compact_place(c, hash, at)
}

compact_grow :: proc(h: Hash, field, value: []u8, hash: u64) {
	old := compact_of(h)
	old_cap := int(old.cap)
	capacity := TABLE_FLOOR_SLOTS if old_cap == 0 else old_cap * 2
	shift := 2 * (capacity - old_cap)
	first := size_of(Compact) + 2 * old_cap
	held := int(old.used) - first
	at := int(old.used) + shift
	span := COMPACT_ROW_HEADER + len(field) + len(value)
	c := cast(^Compact)mem_alloc_uninitialized(at + span)
	resize_require(c != nil)
	c.used = u32(at + span)
	c.content = old.content + u32(compact_cost(len(field), len(value)))
	c.count = old.count + 1
	c.cap = u16(capacity)
	slots := compact_slots(c)
	for slot in 0 ..< capacity {
		slots[slot] = 0
	}
	if held > 0 {
		intrinsics.mem_copy_non_overlapping(compact_row(c, first + shift), compact_row(old, first), held)
	}
	compact_put(compact_row(c, at), field, value)
	compact_place(c, hash, at)
	earlier := compact_slots(old)
	for slot in 0 ..< old_cap {
		if earlier[slot] != 0 {
			moved := int(earlier[slot]) + shift
			compact_place(c, hash_field(compact_field(compact_row(c, moved))), moved)
		}
	}
	mem_free(old)
	h.lp = cast([^]u8)c
}

compact_insert :: proc(h: Hash, field, value: []u8, hash: u64) {
	c := compact_of(h)
	capacity := int(c.cap)
	grows := capacity == 0 || int(c.count) >= capacity - capacity / 4
	content := int(c.content) + compact_cost(len(field), len(value))
	if content > compact_limit() || (grows && capacity > TABLE_FLOOR_SLOTS) {
		compact_inflate(h)
		table_insert_absent(h.table, field, value, hash)
		return
	}
	if grows {
		compact_grow(h, field, value, hash)
	} else {
		compact_append(h, field, value, hash)
	}
}

compact_add_new :: proc(h: Hash, field, value: []u8) -> bool {
	hash := hash_field(field)
	if compact_find(compact_of(h), field, hash) >= 0 {
		return false
	}
	compact_insert(h, field, value, hash)
	return true
}

compact_revalue :: proc "contextless" (h: Hash, slot: int, value: []u8, content: int) {
	c := compact_of(h)
	at := int(compact_slots(c)[slot])
	row := compact_row(c, at)
	flen := compact_flen(row)
	tail := at + COMPACT_ROW_HEADER + flen + compact_vlen(row)
	rest := int(c.used) - tail
	delta := COMPACT_ROW_HEADER + flen + len(value) - (tail - at)
	used := int(c.used) + delta
	if delta > 0 {
		c = compact_size(h, used)
		row = compact_row(c, at)
	}
	if rest > 0 {
		intrinsics.mem_copy(compact_row(c, tail + delta), compact_row(c, tail), rest)
	}
	row[2] = u8(len(value))
	row[3] = u8(len(value) >> 8)
	copy(row[COMPACT_ROW_HEADER + flen:COMPACT_ROW_HEADER + flen + len(value)], value)
	slots := compact_slots(c)
	for other in 0 ..< int(c.cap) {
		if int(slots[other]) > at {
			slots[other] = u16(int(slots[other]) + delta)
		}
	}
	c.used = u32(used)
	c.content = u32(content)
	if delta < 0 {
		compact_size(h, used)
	}
}

compact_set :: proc(h: Hash, field, value: []u8, keep_ttl: bool) -> (updated: bool) {
	if compact_holds(h, field) || compact_holds(h, value) {
		storage := mem_alloc(max(len(field) + len(value), 1))
		resize_require(storage != nil)
		defer mem_free(storage)
		own_field := storage[:len(field)]
		own_value := storage[len(field):len(field) + len(value)]
		copy(own_field, field)
		copy(own_value, value)
		return compact_set(h, own_field, own_value, keep_ttl)
	}
	c := compact_of(h)
	hash := hash_field(field)
	slot := compact_find(c, field, hash)
	if slot < 0 {
		compact_insert(h, field, value, hash)
		return false
	}
	row := compact_row(c, int(compact_slots(c)[slot]))
	flen, vlen := compact_flen(row), compact_vlen(row)
	if vlen == len(value) {
		copy(compact_value(row), value)
		return true
	}
	content := int(c.content) - compact_cost(flen, vlen) + compact_cost(flen, len(value))
	if content > compact_limit() {
		compact_inflate(h)
		return table_set(h.table, field, value, keep_ttl)
	}
	compact_revalue(h, slot, value, content)
	return true
}

compact_remove :: proc(h: Hash, slot: int) {
	c := compact_of(h)
	if c.count == 1 {
		c.used = size_of(Compact)
		c.content = 0
		c.count = 0
		c.cap = 0
		compact_fit(h, size_of(Compact))
		return
	}
	slots := compact_slots(c)
	capacity := int(c.cap)
	mask := capacity - 1
	at := int(slots[slot])
	row := compact_row(c, at)
	flen, vlen := compact_flen(row), compact_vlen(row)
	span := COMPACT_ROW_HEADER + flen + vlen
	rest := int(c.used) - (at + span)
	if rest > 0 {
		intrinsics.mem_copy(row, compact_row(c, at + span), rest)
	}
	for other in 0 ..< capacity {
		if int(slots[other]) > at {
			slots[other] = u16(int(slots[other]) - span)
		}
	}
	c.used -= u32(span)
	c.content -= u32(compact_cost(flen, vlen))
	c.count -= 1
	hole := slot
	probe := (hole + 1) & mask
	for slots[probe] != 0 {
		home := int(hash_field(compact_field(compact_row(c, int(slots[probe])))) & u64(mask))
		if ((probe - home) & mask) >= ((hole - home) & mask) {
			slots[hole] = slots[probe]
			hole = probe
		}
		probe = (probe + 1) & mask
	}
	slots[hole] = 0
	compact_size(h, int(c.used))
}

compact_delete :: proc(h: Hash, field: []u8) -> bool {
	c := compact_of(h)
	slot := compact_find(c, field, hash_field(field))
	if slot < 0 {
		return false
	}
	left := int(c.count) - 1
	if left > 0 && int(c.cap) > TABLE_FLOOR_SLOTS && left * TABLE_SPARSE_RATIO < int(c.cap) {
		compact_inflate(h)
		table_remove(h.table, &h.table.slots[slot])
		return true
	}
	compact_remove(h, slot)
	return true
}

compact_inflate :: proc(h: Hash) {
	c := compact_of(h)
	t := cast(^Table)mem_alloc(size_of(Table))
	resize_require(t != nil)
	capacity := int(c.cap)
	if capacity > 0 {
		t.slots = slots_alloc(capacity)
		t.cap = capacity
		slots := compact_slots(c)
		for slot in 0 ..< capacity {
			if slots[slot] == 0 {
				continue
			}
			row := compact_row(c, int(slots[slot]))
			field := compact_field(row)
			t.slots[slot] = Slot{hash = hash_field(field), blob = blob_new(t, field, compact_value(row))}
			t.count += 1
		}
	}
	mem_free(c)
	h.lp = nil
	h.table = t
}

compact_deflate :: proc "contextless" (h: Hash) {
	t := h.table
	capacity := t.cap
	first := size_of(Compact) + 2 * capacity
	bytes := first
	for slot in 0 ..< capacity {
		if b := t.slots[slot].blob; blob_live(b) {
			bytes += COMPACT_ROW_HEADER + int(b.flen) + int(b.vlen)
		}
	}
	c := cast(^Compact)mem_alloc_uninitialized(bytes)
	resize_require(c != nil)
	c.used = u32(bytes)
	c.content = u32(t.blob_content)
	c.count = u16(t.count)
	c.cap = u16(capacity)
	slots := compact_slots(c)
	at := first
	for slot in 0 ..< capacity {
		b := t.slots[slot].blob
		if !blob_live(b) {
			slots[slot] = 0
			continue
		}
		slots[slot] = u16(at)
		compact_put(compact_row(c, at), blob_field(b), blob_value(b))
		at += COMPACT_ROW_HEADER + int(b.flen) + int(b.vlen)
	}
	table_free(t)
	h.table = nil
	h.lp = cast([^]u8)c
}

compact_content :: proc "contextless" (h: Hash) -> int {
	c := compact_of(h)
	slots := compact_slots(c)
	n := 0
	for slot in 0 ..< int(c.cap) {
		if slots[slot] != 0 {
			row := compact_row(c, int(slots[slot]))
			n += compact_cost(compact_flen(row), compact_vlen(row))
		}
	}
	return n
}

compact_shape :: proc "contextless" (h: Hash) -> (size, used: int) {
	c := compact_of(h)
	return int(c.cap), int(c.count)
}

compact_homes :: proc(h: Hash, counts: []int) {
	c := compact_of(h)
	capacity := int(c.cap)
	if capacity == 0 || len(counts) < capacity {
		return
	}
	slots := compact_slots(c)
	for slot in 0 ..< capacity {
		if slots[slot] != 0 {
			counts[hash_field(compact_field(compact_row(c, int(slots[slot])))) & u64(capacity - 1)] += 1
		}
	}
}

compact_spared :: proc "contextless" (h: Hash) -> int {
	if h == nil || !is_compact(h) || h.lp == nil {
		return 0
	}
	c := compact_of(h)
	whole := lp.content_block(size_of(Table)) + int(c.content)
	if c.cap > 0 {
		whole += lp.content_block(int(c.cap) * size_of(Slot))
	}
	return max(whole - mem_usable_size(h.lp), 0)
}

compact_random_slot :: proc "contextless" (c: ^Compact) -> int {
	if c.count == 0 {
		return -1
	}
	total := int(c.cap)
	slots := compact_slots(c)
	for _ in 0 ..< 32 {
		slot := int(rand_below(u64(total)))
		if slots[slot] != 0 {
			return slot
		}
	}
	rank := int(rand_below(u64(c.count)))
	for slot in 0 ..< total {
		if slots[slot] != 0 {
			if rank == 0 {
				return slot
			}
			rank -= 1
		}
	}
	return -1
}

compact_put_pick :: #force_inline proc(c: ^Compact, at: int, fields: ^[dynamic]Value, values: ^[dynamic]Value, keep_value: bool) {
	row := compact_row(c, at)
	put_pick(fields, values, keep_value, Value{str = compact_field(row)}, Value{str = compact_value(row)})
}

compact_random_element :: proc(h: Hash) -> (field: Value, value: Value) {
	c := compact_of(h)
	slot := compact_random_slot(c)
	if slot < 0 {
		return
	}
	row := compact_row(c, int(compact_slots(c)[slot]))
	return Value{str = compact_field(row)}, Value{str = compact_value(row)}
}

compact_repeats :: proc(h: Hash, count: int, with_values: bool, fields: ^[dynamic]Value, values: ^[dynamic]Value) {
	c := compact_of(h)
	slots := compact_slots(c)
	for _ in 0 ..< count {
		slot := compact_random_slot(c)
		if slot < 0 {
			return
		}
		compact_put_pick(c, int(slots[slot]), fields, values, with_values)
	}
}

compact_distinct_draws :: proc(h: Hash, want: int, with_values: bool, fields: ^[dynamic]Value, values: ^[dynamic]Value) {
	c := compact_of(h)
	slots := compact_slots(c)
	taken: u64
	drawn := 0
	for drawn < want {
		slot := compact_random_slot(c)
		if slot < 0 {
			return
		}
		bit := u64(1) << uint(slot)
		if taken & bit != 0 {
			continue
		}
		taken |= bit
		drawn += 1
		compact_put_pick(c, int(slots[slot]), fields, values, with_values)
	}
}

compact_shuffled_prefix :: proc(h: Hash, want: int, with_values: bool, fields: ^[dynamic]Value, values: ^[dynamic]Value) {
	c := compact_of(h)
	slots := compact_slots(c)
	pool: [COMPACT_SLOTS_MAX]u16
	held := 0
	for slot in 0 ..< int(c.cap) {
		if slots[slot] != 0 {
			pool[held] = slots[slot]
			held += 1
		}
	}
	for front in 0 ..< min(want, held) {
		swap := front + int(rand_below(u64(held - front)))
		pool[front], pool[swap] = pool[swap], pool[front]
		compact_put_pick(c, int(pool[front]), fields, values, with_values)
	}
}

compact_scan_step :: proc(c: ^Compact, opts: ^Scan_Options, out: ^[dynamic]Value, visited: ^int, cursor: u64) -> u64 {
	if c.count == 0 {
		return 0
	}
	capacity := int(c.cap)
	mask := capacity - 1
	home := int(cursor & u64(mask))
	slots := compact_slots(c)
	slot := home
	for _ in 0 ..< capacity {
		at := int(slots[slot])
		if at == 0 {
			break
		}
		row := compact_row(c, at)
		field := compact_field(row)
		if int(hash_field(field) & u64(mask)) == home {
			visited^ += 1
			if scan_wanted(opts, field) {
				append(out, Value{str = field})
				if !opts.no_values {
					append(out, Value{str = compact_value(row)})
				}
			}
		}
		slot = (slot + 1) & mask
	}
	return cursor_after(cursor, capacity)
}

compact_scan :: proc(h: Hash, cursor: u64, opts: Scan_Options, out: ^[dynamic]Value) -> u64 {
	c := compact_of(h)
	wanted := opts
	goal := max(opts.count, 1)
	steps_left, overflow := intrinsics.overflow_mul(goal, SCAN_STEPS_PER_COUNT)
	if overflow {
		steps_left = max(int)
	}
	visited := 0
	position := cursor
	for {
		position = compact_scan_step(c, &wanted, out, &visited, position)
		steps_left -= 1
		if position == 0 || visited >= goal || steps_left == 0 {
			return position
		}
	}
}
