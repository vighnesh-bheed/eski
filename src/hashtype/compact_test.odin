package hashtype

import ld "../ldfloat"
import rdb "../rdb"
import "core:fmt"
import "core:testing"

COMPACT_SEED :: #config(COMPACT_SEED, 0)

Twin :: struct {
	table:       Hash,
	compact:     Hash,
	table_reg:   Registry,
	compact_reg: Registry,
	limit:       int,
	now:         u64,
}

Twin_Slot :: struct {
	state:  int,
	field:  []u8,
	value:  []u8,
	hash:   u64,
	expire: u64,
}

Twin_Rng :: struct {
	state: u64,
}

twin_below :: proc(r: ^Twin_Rng, n: int) -> int {
	r.state ~= r.state << 13
	r.state ~= r.state >> 7
	r.state ~= r.state << 17
	return int(r.state % u64(n))
}

twin_fill :: proc(r: ^Twin_Rng, buf: []u8) {
	for i in 0 ..< len(buf) {
		buf[i] = u8(twin_below(r, 256))
	}
}

twin_text :: proc(r: ^Twin_Rng, buf: []u8) -> []u8 {
	widths := [16]int{0, 1, 2, 7, 7, 20, 20, 20, 33, 63, 64, 65, 65, 200, 700, 1500}
	n := min(widths[twin_below(r, len(widths))], len(buf))
	twin_fill(r, buf[:n])
	return buf[:n]
}

twin_number :: proc(r: ^Twin_Rng, buf: ^[21]u8) -> []u8 {
	return ordinary_key(twin_below(r, 2000000) - 1000000, buf)
}

twin_pick :: proc(r: ^Twin_Rng, h: Hash, buf: []u8) -> []u8 {
	held := length(h)
	if held == 0 {
		return buf[:0]
	}
	skip := twin_below(r, held)
	rows := iterator(h)
	for next(&rows) {
		if skip == 0 {
			n := copy(buf, current_field(&rows).str)
			return buf[:n]
		}
		skip -= 1
	}
	return buf[:0]
}

twin_make :: proc(presize: int) -> Twin {
	tw: Twin
	tw.limit = compact_content_limit
	tw.now = 1000
	compact_content_limit = -1
	tw.table = create()
	convert(tw.table, presize)
	compact_content_limit = tw.limit
	tw.compact = create()
	convert(tw.compact, presize)
	return tw
}

twin_destroy :: proc(tw: ^Twin) {
	destroy(tw.table)
	destroy(tw.compact)
	registry_destroy(&tw.table_reg)
	registry_destroy(&tw.compact_reg)
	compact_content_limit = tw.limit
	ordinary_cleanup()
}

twin_set :: proc(t: ^testing.T, tw: ^Twin, field, value: []u8, keep_ttl := false) {
	compact_content_limit = -1
	want := set(tw.table, field, value, keep_ttl)
	compact_content_limit = tw.limit
	got := set(tw.compact, field, value, keep_ttl)
	testing.expect_value(t, got, want)
}

twin_hset :: proc(t: ^testing.T, tw: ^Twin, args: [][]u8) {
	compact_content_limit = -1
	want := hset(tw.table, args)
	compact_content_limit = tw.limit
	got := hset(tw.compact, args)
	testing.expect_value(t, got, want)
}

twin_delete :: proc(t: ^testing.T, tw: ^Twin, field: []u8) {
	compact_content_limit = -1
	want := delete_field(tw.table, field)
	compact_content_limit = tw.limit
	got := delete_field(tw.compact, field)
	testing.expect_value(t, got, want)
}

twin_hsetnx :: proc(t: ^testing.T, tw: ^Twin, field, value: []u8) {
	compact_content_limit = -1
	want := hsetnx(tw.table, field, value, tw.now)
	compact_content_limit = tw.limit
	got := hsetnx(tw.compact, field, value, tw.now)
	testing.expect_value(t, got, want)
}

twin_incrby :: proc(t: ^testing.T, tw: ^Twin, field: []u8, by: i64) {
	compact_content_limit = -1
	want, want_err := incrby(tw.table, field, by, tw.now)
	compact_content_limit = tw.limit
	got, got_err := incrby(tw.compact, field, by, tw.now)
	testing.expect_value(t, got, want)
	testing.expect_value(t, got_err, want_err)
}

twin_incrbyfloat :: proc(t: ^testing.T, tw: ^Twin, field: []u8, by: string) {
	increment, valid := ld.parse(ordinary_bytes(by))
	testing.expect(t, valid)
	want_buf, got_buf: [ld.MAX_LONG_DOUBLE_CHARS]u8
	compact_content_limit = -1
	want, want_err := incrbyfloat(tw.table, field, increment, want_buf[:], tw.now)
	compact_content_limit = tw.limit
	got, got_err := incrbyfloat(tw.compact, field, increment, got_buf[:], tw.now)
	testing.expect_value(t, got_err, want_err)
	testing.expect(t, bytes_equal(got, want))
}

twin_expire :: proc(t: ^testing.T, tw: ^Twin, field: []u8, deadline: u64) {
	want_tally, got_tally := expire_tally(), expire_tally()
	compact_content_limit = -1
	want := retime_field(tw.table, field, deadline, .None, tw.now, &want_tally)
	compact_content_limit = tw.limit
	got := retime_field(tw.compact, field, deadline, .None, tw.now, &got_tally)
	testing.expect_value(t, got, want)
	testing.expect(t, got_tally == want_tally)
}

twin_persist :: proc(t: ^testing.T, tw: ^Twin, field: []u8) {
	want_out, got_out: [dynamic]i64
	defer delete(want_out)
	defer delete(got_out)
	fields := [1][]u8{field}
	compact_content_limit = -1
	want := persist_fields(tw.table, fields[:], tw.now, &want_out)
	compact_content_limit = tw.limit
	got := persist_fields(tw.compact, fields[:], tw.now, &got_out)
	testing.expect_value(t, got, want)
	testing.expect_value(t, got_out[0], want_out[0])
}

twin_advance :: proc(t: ^testing.T, tw: ^Twin, by: u64) {
	tw.now += by
	compact_content_limit = -1
	want := expire_if_needed(tw.table, tw.now)
	compact_content_limit = tw.limit
	got := expire_if_needed(tw.compact, tw.now)
	testing.expect_value(t, got, want)
}

twin_tick :: proc(tw: ^Twin) {
	compact_content_limit = -1
	maintenance_bind(tw.table, &tw.table_reg)
	maintenance_step(&tw.table_reg, RESIZE_WRITE_SCANS, RESIZE_WRITE_MOVES)
	compact_content_limit = tw.limit
	maintenance_bind(tw.compact, &tw.compact_reg)
	maintenance_step(&tw.compact_reg, RESIZE_WRITE_SCANS, RESIZE_WRITE_MOVES)
}

twin_bank_cap :: proc(h: Hash, bank: int) -> int {
	if h.table == nil {
		return int(compact_of(h).cap) if bank == 0 else 0
	}
	_, capacity := table_bank(h.table, bank)
	return capacity
}

twin_slot :: proc(h: Hash, bank, index: int) -> Twin_Slot {
	if h.table == nil {
		c := compact_of(h)
		at := int(compact_slots(c)[index])
		if at == 0 {
			return Twin_Slot{expire = DEADLINE_UNSET}
		}
		row := compact_row(c, at)
		return Twin_Slot{1, compact_field(row), compact_value(row), hash_field(compact_field(row)), DEADLINE_UNSET}
	}
	slots, _ := table_bank(h.table, bank)
	b := slots[index].blob
	if b == nil {
		return Twin_Slot{expire = DEADLINE_UNSET}
	}
	if !blob_live(b) {
		return Twin_Slot{state = 2, expire = DEADLINE_UNSET}
	}
	return Twin_Slot{1, blob_field(b), blob_value(b), slots[index].hash, table_field_expire(h.table, b)}
}

twin_same_slots :: proc(t: ^testing.T, a, b: Hash) -> bool {
	for bank in 0 ..< 2 {
		capacity := twin_bank_cap(a, bank)
		if !testing.expect_value(t, twin_bank_cap(b, bank), capacity) {
			return false
		}
		for index in 0 ..< capacity {
			x, y := twin_slot(a, bank, index), twin_slot(b, bank, index)
			same := x.state == y.state && x.hash == y.hash && x.expire == y.expire && bytes_equal(x.field, y.field) && bytes_equal(x.value, y.value)
			if !testing.expect(t, same) {
				fmt.printfln("slot %d of bank %d differs", index, bank)
				return false
			}
		}
	}
	return true
}

twin_same_walk :: proc(t: ^testing.T, a, b: Hash) -> bool {
	left, right := iterator(a), iterator(b)
	for {
		more := next(&left)
		if !testing.expect_value(t, next(&right), more) {
			return false
		}
		if !more {
			return true
		}
		lf, rf, lv, rv: [21]u8
		same := bytes_equal(value_bytes(current_field(&left), &lf), value_bytes(current_field(&right), &rf))
		same = same && bytes_equal(value_bytes(current_value(&left), &lv), value_bytes(current_value(&right), &rv))
		same = same && current_expire(&left) == current_expire(&right)
		if !testing.expect(t, same) {
			return false
		}
	}
}

twin_same_values :: proc(t: ^testing.T, a, b: []Value) -> bool {
	if !testing.expect_value(t, len(b), len(a)) {
		return false
	}
	for value, i in a {
		if !testing.expect(t, bytes_equal(value.str, b[i].str)) {
			return false
		}
	}
	return true
}

twin_same_scan :: proc(t: ^testing.T, a, b: Hash, opts: Scan_Options) -> bool {
	left, right := make([dynamic]Value), make([dynamic]Value)
	defer delete(left)
	defer delete(right)
	cursor := u64(0)
	for _ in 0 ..< 65536 {
		clear(&left)
		clear(&right)
		want := scan(a, cursor, opts, &left, 0)
		got := scan(b, cursor, opts, &right, 0)
		if !testing.expect_value(t, got, want) || !twin_same_values(t, left[:], right[:]) {
			return false
		}
		cursor = want
		if cursor == 0 {
			return true
		}
	}
	return testing.expect(t, false, "the scan ends")
}

twin_same_draws :: proc(t: ^testing.T, a, b: Hash, seed: u64) -> bool {
	saved := random_state
	defer random_state = saved
	lf, lv, rf, rv := make([dynamic]Value), make([dynamic]Value), make([dynamic]Value), make([dynamic]Value)
	defer delete(lf)
	defer delete(lv)
	defer delete(rf)
	defer delete(rv)
	total := length(a)
	wants := [7]int{1, 2, total / 2, total / 2 + 1, total - 1, total, total + 3}
	for want in wants {
		clear(&lf)
		clear(&lv)
		clear(&rf)
		clear(&rv)
		random_state = seed
		random_unique(a, want, true, &lf, &lv)
		after := random_state
		random_state = seed
		random_unique(b, want, true, &rf, &rv)
		if !testing.expect_value(t, random_state, after) || !twin_same_values(t, lf[:], rf[:]) || !twin_same_values(t, lv[:], rv[:]) {
			return false
		}
	}
	clear(&lf)
	clear(&lv)
	clear(&rf)
	clear(&rv)
	random_state = seed
	random_with_repeats(a, 9, true, &lf, &lv)
	repeated := random_state
	random_state = seed
	random_with_repeats(b, 9, true, &rf, &rv)
	if !testing.expect_value(t, random_state, repeated) || !twin_same_values(t, lf[:], rf[:]) || !twin_same_values(t, lv[:], rv[:]) {
		return false
	}
	random_state = seed
	one_field, one_value := random_element(a)
	single := random_state
	random_state = seed
	other_field, other_value := random_element(b)
	same := random_state == single && bytes_equal(one_field.str, other_field.str) && bytes_equal(one_value.str, other_value.str)
	return testing.expect(t, same)
}

twin_same_dump :: proc(t: ^testing.T, a, b: Hash) -> bool {
	left, right: rdb.Writer
	rdb.writer_init_mem(&left, false, false)
	defer rdb.writer_destroy(&left)
	rdb.writer_init_mem(&right, false, false)
	defer rdb.writer_destroy(&right)
	rdb_save(&left, a)
	rdb_save(&right, b)
	if !testing.expect_value(t, rdb_type(b), rdb_type(a)) {
		return false
	}
	return testing.expect(t, bytes_equal(rdb.writer_bytes(&left), rdb.writer_bytes(&right)))
}

twin_sound :: proc(t: ^testing.T, h: Hash) -> bool {
	if h.table != nil {
		return true
	}
	c := compact_of(h)
	capacity := int(c.cap)
	first := size_of(Compact) + 2 * capacity
	rows, bytes, content := 0, first, 0
	slots := compact_slots(c)
	for slot in 0 ..< capacity {
		at := int(slots[slot])
		if at == 0 {
			continue
		}
		if !testing.expect(t, at >= first && at + COMPACT_ROW_HEADER <= int(c.used)) {
			return false
		}
		for other in 0 ..< slot {
			if !testing.expect(t, slots[other] != slots[slot]) {
				return false
			}
		}
		row := compact_row(c, at)
		rows += 1
		bytes += COMPACT_ROW_HEADER + compact_flen(row) + compact_vlen(row)
		content += compact_cost(compact_flen(row), compact_vlen(row))
	}
	sound := rows == int(c.count) && bytes == int(c.used) && content == int(c.content) && int(c.used) <= mem_usable_size(h.lp)
	sound = sound && capacity <= COMPACT_SLOTS_MAX && (capacity == 0 || capacity >= TABLE_FLOOR_SLOTS) && capacity & (capacity - 1) == 0
	return testing.expect(t, sound)
}

twin_same_objects :: proc(t: ^testing.T, a, b: Hash) -> bool {
	if !testing.expect_value(t, b.encoding, a.encoding) || !testing.expect_value(t, length(b), length(a)) {
		return false
	}
	if a.encoding != .Hashtable {
		return testing.expect(t, bytes_equal(listpack_bytes(a), listpack_bytes(b)))
	}
	if !testing.expect(t, a.table != nil) || !testing.expect_value(t, b.table == nil, table_compactable(a.table)) {
		return false
	}
	if !twin_sound(t, b) || !twin_same_slots(t, a, b) || !twin_same_walk(t, a, b) {
		return false
	}
	if b.table != nil {
		same := (a.table.resize == nil) == (b.table.resize == nil) && a.table.blob_content == b.table.blob_content
		same = same && a.table.vol_len == b.table.vol_len && a.table.count == b.table.count && a.table.cap == b.table.cap
		if same && a.table.resize != nil {
			same = a.table.resize.cursor == b.table.resize.cursor && a.table.resize.old_count == b.table.resize.old_count
		}
		if !testing.expect(t, same) {
			return false
		}
		testing.expect_value(t, compact_spared(b), 0)
	} else if !testing.expect(t, memory_usage(b) < memory_usage(a)) || !testing.expect(t, compact_spared(b) > 0) {
		return false
	}
	if !testing.expect_value(t, charge(b), charge(a)) || !testing.expect_value(t, content_memory(b), content_memory(a)) {
		return false
	}
	if !testing.expect_value(t, charge(b), content_memory(b)) || !testing.expect_value(t, maintenance_effort(b), maintenance_effort(a)) {
		return false
	}
	if !testing.expect_value(t, earliest_deadline(b), earliest_deadline(a)) || !testing.expect_value(t, fields_with_expire(b), fields_with_expire(a)) {
		return false
	}
	return testing.expect_value(t, dump_min_expire(b), dump_min_expire(a)) && twin_same_dump(t, a, b)
}

twin_same_reads :: proc(t: ^testing.T, a, b: Hash, pool: [][]u8, seed: u64) -> bool {
	for name in pool {
		want, want_expire, want_found := get_raw(a, name)
		got, got_expire, got_found := get_raw(b, name)
		same := got_found == want_found && got_expire == want_expire && bytes_equal(got.str, want.str)
		if !testing.expect(t, same) {
			return false
		}
	}
	for count in ([5]int{1, 2, 3, 10, 1000}) {
		if !twin_same_scan(t, a, b, Scan_Options{count = count}) {
			return false
		}
		if !twin_same_scan(t, a, b, Scan_Options{count = count, no_values = true}) {
			return false
		}
		if !twin_same_scan(t, a, b, Scan_Options{count = count, pattern = ordinary_bytes("f*1*"), use_pattern = true}) {
			return false
		}
	}
	return twin_same_draws(t, a, b, seed)
}

twin_round_trip :: proc(t: ^testing.T, tw: ^Twin) -> bool {
	if tw.compact.table != nil {
		return true
	}
	compact_inflate(tw.compact)
	same := twin_same_slots(t, tw.table, tw.compact)
	same = same && testing.expect_value(t, tw.compact.table.blob_content, tw.table.table.blob_content)
	same = same && testing.expect_value(t, tw.compact.table.count, tw.table.table.count)
	same = same && testing.expect(t, table_compactable(tw.compact.table) && tw.compact.lp == nil)
	settle(tw.compact)
	return same && testing.expect(t, tw.compact.table == nil) && twin_sound(t, tw.compact) && twin_same_slots(t, tw.table, tw.compact)
}

twin_same_copies :: proc(t: ^testing.T, tw: ^Twin) -> bool {
	compact_content_limit = -1
	want, _ := duplicate(tw.table)
	compact_content_limit = tw.limit
	got, _ := duplicate(tw.compact)
	same := twin_same_objects(t, want, got)
	destroy(want)
	destroy(got)
	if !same {
		return false
	}
	saved: rdb.Writer
	rdb.writer_init_mem(&saved, false, false)
	defer rdb.writer_destroy(&saved)
	rdb_save(&saved, tw.compact)
	kind := int(rdb_type(tw.compact))
	left, right: rdb.Reader
	rdb.reader_init_mem(&left, rdb.writer_bytes(&saved), false)
	defer rdb.reader_destroy(&left)
	rdb.reader_init_mem(&right, rdb.writer_bytes(&saved), false)
	defer rdb.reader_destroy(&right)
	compact_content_limit = -1
	loaded := rdb_load(&left, kind, true)
	compact_content_limit = tw.limit
	reloaded := rdb_load(&right, kind, true)
	defer destroy(loaded)
	defer destroy(reloaded)
	if length(tw.compact) == 0 {
		return testing.expect(t, loaded == nil && reloaded == nil)
	}
	if !testing.expect(t, loaded != nil && reloaded != nil) {
		return false
	}
	return twin_same_objects(t, loaded, reloaded)
}

twin_check :: proc(t: ^testing.T, tw: ^Twin, pool: [][]u8, seed: u64, deep: bool) -> bool {
	if !testing.expect(t, tw.table.encoding == .Hashtable && tw.table.table != nil) {
		return false
	}
	if !twin_same_objects(t, tw.table, tw.compact) {
		return false
	}
	if !deep {
		return true
	}
	return twin_same_reads(t, tw.table, tw.compact, pool, seed) && twin_round_trip(t, tw) && twin_same_copies(t, tw)
}

@(test)
compact_twins_agree_through_a_seeded_stream :: proc(t: ^testing.T) {
	seed := u64(COMPACT_SEED)
	if seed == 0 {
		seed = 0x9E3779B97F4A7C15
	}
	fmt.printfln("compact twins seed %d (rerun with -define:COMPACT_SEED=%d)", seed, seed)
	r := Twin_Rng{seed}
	names: [96][8]u8
	long_name: [300]u8
	pool: [100][]u8
	for i in 0 ..< len(long_name) {
		long_name[i] = u8('a' + i % 26)
	}
	pool[0] = ordinary_bytes("")
	pool[1] = ordinary_bytes("a\x00b")
	pool[2] = ordinary_bytes("\x00")
	pool[3] = long_name[:]
	for i in 0 ..< len(names) {
		fmt.bprintf(names[i][:], "f%05d", i)
		pool[4 + i] = names[i][:6]
	}
	mixes := [3][20]int {
		{0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 4, 5, 6, 7, 8, 9, 9},
		{0, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 6, 8, 9},
		{0, 0, 0, 0, 0, 1, 2, 2, 2, 2, 2, 3, 3, 4, 5, 6, 7, 8, 9, 9},
	}
	phases := [4]int{2, 0, 1, 2}
	tw := twin_make(0)
	defer twin_destroy(&tw)
	vbuf: [2048]u8
	number: [21]u8
	victim: [300]u8
	saw_compact, saw_table, saw_resize, saw_vol, saw_empty := false, false, false, false, false
	for step in 0 ..< 4000 {
		phase := phases[(step / 250) % len(phases)]
		reach := 28 if phase == 2 else len(pool)
		field := pool[twin_below(&r, reach)]
		switch mixes[phase][twin_below(&r, 20)] {
		case 0:
			twin_set(t, &tw, field, twin_text(&r, vbuf[:]))
		case 1:
			held, _, found := get_raw(tw.compact, field)
			if found {
				n := len(held.str)
				twin_fill(&r, vbuf[:n])
				twin_set(t, &tw, field, vbuf[:n], twin_below(&r, 2) == 0)
			}
		case 2:
			if phase == 1 && length(tw.compact) > 0 {
				field = twin_pick(&r, tw.compact, victim[:])
			}
			twin_delete(t, &tw, field)
		case 3:
			if twin_below(&r, 2) == 0 {
				twin_set(t, &tw, field, twin_number(&r, &number))
			}
			twin_incrby(t, &tw, field, i64(twin_below(&r, 4000) - 2000))
		case 4:
			if twin_below(&r, 2) == 0 {
				twin_set(t, &tw, field, twin_number(&r, &number))
			}
			twin_incrbyfloat(t, &tw, field, "0.25")
		case 5:
			twin_hsetnx(t, &tw, field, twin_text(&r, vbuf[:]))
		case 6:
			twin_expire(t, &tw, field, tw.now + u64(1 + twin_below(&r, 40)))
		case 7:
			twin_persist(t, &tw, field)
		case 8:
			twin_advance(t, &tw, u64(twin_below(&r, 25)))
		case 9:
			twin_tick(&tw)
		}
		if tw.compact.table == nil {
			saw_compact = true
			saw_empty ||= compact_of(tw.compact).cap == 0
		} else {
			saw_table = true
			saw_resize ||= tw.compact.table.resize != nil
			saw_vol ||= tw.compact.table.vol_len > 0
		}
		if !twin_check(t, &tw, pool[:], seed + u64(step), tw.compact.table == nil || step % 8 == 0) {
			fmt.printfln("compact twins differ at step %d", step)
			return
		}
	}
	testing.expect(t, saw_compact && saw_table && saw_resize && saw_vol && saw_empty, "the stream reaches the compact form, the table form, a resize, a deadline and an emptied table")
}

@(test)
compact_edge_fields_and_values :: proc(t: ^testing.T) {
	tw := twin_make(0)
	defer twin_destroy(&tw)
	zeros: [65]u8
	sixty_four: [64]u8
	sixty_five: [65]u8
	for i in 0 ..< len(sixty_five) {
		sixty_five[i] = u8('a' + i % 26)
	}
	copy(sixty_four[:], sixty_five[:64])
	pool := [6][]u8{ordinary_bytes(""), ordinary_bytes("empty"), ordinary_bytes("v64"), ordinary_bytes("v65"), zeros[:3], ordinary_bytes("absent")}
	twin_set(t, &tw, pool[0], ordinary_bytes(""))
	testing.expect(t, twin_check(t, &tw, pool[:], 1, true))
	twin_set(t, &tw, pool[1], ordinary_bytes(""))
	testing.expect(t, twin_check(t, &tw, pool[:], 2, true))
	twin_set(t, &tw, pool[2], sixty_four[:])
	testing.expect(t, twin_check(t, &tw, pool[:], 3, true))
	twin_set(t, &tw, pool[3], sixty_five[:])
	testing.expect(t, twin_check(t, &tw, pool[:], 4, true))
	twin_set(t, &tw, pool[4], zeros[:])
	testing.expect(t, twin_check(t, &tw, pool[:], 5, true))
	testing.expect(t, tw.compact.table == nil)
	twin_set(t, &tw, pool[0], zeros[:1])
	twin_set(t, &tw, pool[4], ordinary_bytes(""))
	testing.expect(t, twin_check(t, &tw, pool[:], 6, true))
	held, deadline, found := get_raw(tw.compact, pool[0])
	testing.expect(t, found && deadline == DEADLINE_UNSET && len(held.str) == 1 && held.str[0] == 0)
	for name, i in pool {
		twin_delete(t, &tw, name)
		testing.expect(t, twin_check(t, &tw, pool[:], u64(7 + i), true))
	}
	testing.expect_value(t, length(tw.compact), 0)
	testing.expect(t, tw.compact.table == nil && compact_of(tw.compact).cap == 0)
	testing.expect_value(t, int(compact_of(tw.compact).used), size_of(Compact))
	twin_set(t, &tw, pool[3], sixty_five[:])
	testing.expect(t, twin_check(t, &tw, pool[:], 20, true))
	testing.expect(t, tw.compact.table == nil && compact_of(tw.compact).cap == TABLE_FLOOR_SLOTS)
}

@(test)
compact_admits_up_to_the_content_limit_and_no_further :: proc(t: ^testing.T) {
	limit := compact_limit()
	widest := 0
	for compact_cost(1, widest + 1) <= limit {
		widest += 1
	}
	testing.expect(t, widest > 255 && compact_cost(1, widest) <= limit && compact_cost(1, widest + 1) > limit)
	text := make([]u8, widest + 2)
	defer delete(text)
	for i in 0 ..< len(text) {
		text[i] = u8('a' + i % 23)
	}
	pool := [5][]u8{ordinary_bytes("k"), text[:widest + 1], text[:widest + 2], text[:255], text[:256]}
	{
		tw := twin_make(0)
		defer twin_destroy(&tw)
		twin_set(t, &tw, pool[0], text[:widest])
		testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 1, true))
		twin_set(t, &tw, pool[0], text[:widest + 1])
		testing.expect(t, tw.compact.table != nil && twin_check(t, &tw, pool[:], 2, true))
		twin_set(t, &tw, pool[0], text[1:widest + 1])
		testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 3, true))
		twin_set(t, &tw, pool[3], ordinary_bytes(""))
		testing.expect(t, tw.compact.table != nil && twin_check(t, &tw, pool[:], 4, true))
		twin_delete(t, &tw, pool[0])
		testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 5, true))
		twin_set(t, &tw, pool[4], text[:300])
		testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 6, true))
	}
	{
		tw := twin_make(0)
		defer twin_destroy(&tw)
		twin_set(t, &tw, pool[1], ordinary_bytes(""))
		testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 7, true))
		twin_delete(t, &tw, pool[1])
		twin_set(t, &tw, pool[2], ordinary_bytes(""))
		testing.expect(t, tw.compact.table != nil && twin_check(t, &tw, pool[:], 8, true))
		twin_delete(t, &tw, pool[2])
		testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 9, true))
	}
}

@(test)
compact_growth_passes_through_the_table_form_and_returns :: proc(t: ^testing.T) {
	tw := twin_make(1)
	defer twin_destroy(&tw)
	names: [60][8]u8
	pool: [60][]u8
	for i in 0 ..< len(names) {
		fmt.bprintf(names[i][:], "g%05d", i)
		pool[i] = names[i][:6]
	}
	leaves, returns := 0, 0
	was_compact := true
	for name, i in pool {
		twin_set(t, &tw, name, ordinary_bytes("a value that is long enough to count"))
		if !testing.expect(t, twin_check(t, &tw, pool[:], u64(i) + 1, true)) {
			return
		}
		is_compact_now := tw.compact.table == nil
		if was_compact && !is_compact_now {
			leaves += 1
		} else if !was_compact && is_compact_now {
			returns += 1
		}
		was_compact = is_compact_now
	}
	testing.expect_value(t, leaves, 4)
	testing.expect_value(t, returns, 3)
	testing.expect(t, tw.compact.table != nil && tw.compact.table.cap > COMPACT_SLOTS_MAX)
	for i := len(pool) - 1; i >= 0; i -= 1 {
		twin_delete(t, &tw, pool[i])
		if i % 3 == 0 {
			twin_tick(&tw)
		}
		if !testing.expect(t, twin_check(t, &tw, pool[:], u64(100 + i), true)) {
			return
		}
	}
	testing.expect(t, tw.compact.table == nil && length(tw.compact) == 0)
}

@(test)
compact_deadlines_leave_the_form_and_their_end_returns_to_it :: proc(t: ^testing.T) {
	tw := twin_make(3)
	defer twin_destroy(&tw)
	pool := [4][]u8{ordinary_bytes("a"), ordinary_bytes("b"), ordinary_bytes("c"), ordinary_bytes("missing")}
	for name in pool[:3] {
		twin_set(t, &tw, name, ordinary_bytes("value"))
	}
	testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 1, true))
	twin_persist(t, &tw, pool[0])
	twin_expire(t, &tw, pool[3], tw.now + 50)
	testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 2, true))
	twin_expire(t, &tw, pool[0], tw.now + 50)
	testing.expect(t, tw.compact.table != nil && twin_check(t, &tw, pool[:], 3, true))
	twin_persist(t, &tw, pool[0])
	testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 4, true))
	twin_expire(t, &tw, pool[1], tw.now + 50)
	twin_set(t, &tw, pool[1], ordinary_bytes("kept"), true)
	testing.expect(t, tw.compact.table != nil && twin_check(t, &tw, pool[:], 5, true))
	twin_set(t, &tw, pool[1], ordinary_bytes("cleared"))
	testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 6, true))
	twin_expire(t, &tw, pool[2], tw.now + 5)
	twin_expire(t, &tw, pool[0], tw.now + 7)
	testing.expect(t, tw.compact.table != nil && twin_check(t, &tw, pool[:], 7, true))
	twin_advance(t, &tw, 6)
	testing.expect(t, tw.compact.table != nil && twin_check(t, &tw, pool[:], 8, true))
	twin_advance(t, &tw, 6)
	testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 9, true))
	testing.expect_value(t, length(tw.compact), 1)
	twin_expire(t, &tw, pool[1], tw.now)
	testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 10, true))
	testing.expect_value(t, length(tw.compact), 0)
}

@(test)
compact_borrowed_inputs_survive_a_moving_block :: proc(t: ^testing.T) {
	for table in ([2]bool{false, true}) {
		old_compact := compact_content_limit
		defer compact_content_limit = old_compact
		if table {
			compact_content_limit = -1
		}
		h := create()
		defer ordinary_cleanup()
		defer destroy(h)
		convert(h)
		testing.expect_value(t, h.table != nil, table)
		key := ordinary_bytes("binary\x00key")
		set(h, key, ordinary_bytes("field\x00value"))
		set(h, ordinary_bytes("other"), ordinary_bytes("a neighbour that has to move"))
		borrowed, _, _ := get_raw(h, key)
		testing.expect(t, set(h, key, borrowed.str[1:]))
		after, _, found := get_raw(h, key)
		testing.expect(t, found && value_eq(after, ordinary_bytes("ield\x00value")))
		borrowed, _, _ = get_raw(h, key)
		testing.expect(t, !set(h, borrowed.str, key))
		named, _, present := get_raw(h, ordinary_bytes("ield\x00value"))
		testing.expect(t, present && value_eq(named, key))
		neighbour, _, _ := get_raw(h, ordinary_bytes("other"))
		testing.expect(t, set(h, key, neighbour.str))
		grown, _, _ := get_raw(h, key)
		testing.expect(t, value_eq(grown, ordinary_bytes("a neighbour that has to move")))
		borrowed, _, _ = get_raw(h, ordinary_bytes("ield\x00value"))
		testing.expect(t, delete_field(h, borrowed.str))
		testing.expect_value(t, length(h), 2)
		testing.expect_value(t, h.table != nil, table)
		testing.expect_value(t, charge(h), content_memory(h))
	}
}

@(test)
compact_one_command_builds_the_block_once :: proc(t: ^testing.T) {
	tw := twin_make(0)
	defer twin_destroy(&tw)
	reset(tw.table)
	reset(tw.compact)
	body: [75]u8
	vector: [64]u8
	for i in 0 ..< len(body) {
		body[i] = u8('a' + i % 26)
	}
	args := [10][]u8 {
		ordinary_bytes("title"), ordinary_bytes("amber basil cedar"), ordinary_bytes("body"), body[:], ordinary_bytes("tag"), ordinary_bytes("t7"),
		ordinary_bytes("num"), ordinary_bytes("12345"), ordinary_bytes("vec"), vector[:],
	}
	twin_hset(t, &tw, args[:])
	pool := [6][]u8{args[0], args[2], args[4], args[6], args[8], ordinary_bytes("absent")}
	if !testing.expect(t, tw.compact.table == nil) {
		return
	}
	built := compact_of(tw.compact)
	testing.expect_value(t, int(built.cap), 8)
	testing.expect_value(t, int(built.count), 5)
	testing.expect(t, mem_usable_size(tw.compact.lp) - int(built.used) < 2 * COMPACT_TRIM_BYTES)
	testing.expect(t, memory_usage(tw.compact) + 100 < memory_usage(tw.table))
	testing.expect(t, twin_check(t, &tw, pool[:], 1, true))
	counts: [8]int
	compact_homes(tw.compact, counts[:])
	size, used := compact_shape(tw.compact)
	homed := 0
	for n in counts {
		homed += n
	}
	testing.expect(t, size == 8 && used == 5 && homed == 5)
	testing.expect_value(t, compact_spared(nil), 0)
	repeated := [6][]u8{args[0], args[3], args[0], args[1], args[0], ordinary_bytes("")}
	twin_hset(t, &tw, repeated[:])
	testing.expect(t, tw.compact.table == nil && twin_check(t, &tw, pool[:], 2, true))
}
