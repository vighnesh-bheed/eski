package postings

import "base:runtime"
import "core:slice"
import "core:testing"
import "../roaring"

Rng :: struct {
	state: u64,
}

rng_next :: proc(r: ^Rng) -> u64 {
	r.state += 0x9E37_79B9_7F4A_7C15
	z := r.state
	z = (z ~ z >> 30) * 0xBF58_476D_1CE4_E5B9
	z = (z ~ z >> 27) * 0x94D0_49BB_1331_11EB
	return z ~ z >> 31
}

rng_below :: proc(r: ^Rng, n: int) -> int {
	return int(rng_next(r) % u64(n))
}

Shadow_Posting :: struct {
	doc:       u32,
	frequency: u32,
	fields:    Fields,
	counts:    [dynamic]u32,
	positions: [dynamic]u32,
}

Shadow :: struct {
	postings: [dynamic]Shadow_Posting,
}

shadow_destroy :: proc(s: ^Shadow) {
	for &p in s.postings {
		delete(p.counts)
		delete(p.positions)
	}
	delete(s.postings)
}

build_list :: proc(r: ^Rng, l: ^List, s: ^Shadow, n: int, layout: Layout, gap: int) {
	init(l, layout)
	doc := u32(0)
	field_bits := 32 * int(layout.field_words)
	for _ in 0 ..< n {
		doc += 1 + u32(rng_below(r, gap))
		sp := Shadow_Posting{doc = doc, frequency = u32(1 + rng_below(r, 300))}
		for sp.fields == 0 {
			for _ in 0 ..< 1 + rng_below(r, 3) {
				sp.fields |= Fields(1) << uint(rng_below(r, min(field_bits, 70)))
			}
		}
		if layout.positions {
			pos := u32(rng_below(r, 5))
			m := sp.fields
			for m != 0 {
				bit := m & (~m + 1)
				c := u32(rng_below(r, 4) + (1 if rng_below(r, 3) == 0 else 0))
				append(&sp.counts, c)
				for _ in 0 ..< c {
					pos += 1 + u32(rng_below(r, 1 << uint(rng_below(r, 17))))
					append(&sp.positions, pos)
				}
				m &~= bit
			}
		}
		p := Posting{doc = sp.doc, frequency = sp.frequency, fields = sp.fields, counts = sp.counts[:], positions = sp.positions[:]}
		e := append_posting(l, p)
		assert(e == .None)
		append(&s.postings, sp)
	}
}

expect_posting :: proc(t: ^testing.T, c: ^Cursor, sp: ^Shadow_Posting, layout: Layout) -> bool {
	if !testing.expect_value(t, c.doc, sp.doc) {
		return false
	}
	testing.expect_value(t, frequency(c), sp.frequency)
	testing.expect_value(t, fields_of(c), sp.fields)
	if !layout.positions {
		return true
	}
	all := make([dynamic]u32)
	defer delete(all)
	testing.expect(t, cursor_positions(c, ALL_FIELDS, &all))
	if !testing.expect_value(t, len(all), len(sp.positions)) {
		return false
	}
	for i in 0 ..< len(all) {
		if all[i] != sp.positions[i] {
			testing.expectf(t, false, "doc %d position %d is %d, want %d", sp.doc, i, all[i], sp.positions[i])
			return false
		}
	}
	counts := make([dynamic]u32)
	defer delete(counts)
	field_counts(c, &counts)
	testing.expect_value(t, len(counts), len(sp.counts))
	lowest := sp.fields & (~sp.fields + 1)
	some := make([dynamic]u32)
	defer delete(some)
	cursor_positions(c, lowest, &some)
	testing.expect_value(t, len(some), int(sp.counts[0]))
	for i in 0 ..< len(some) {
		testing.expect_value(t, some[i], sp.positions[i])
	}
	return true
}

layouts := [?]Layout{{field_words = 1, positions = true}, {field_words = 1, positions = false}, {field_words = 3, positions = true}}

@(test)
iteration_returns_every_posting :: proc(t: ^testing.T) {
	r := Rng{0x9057}
	for layout in layouts {
		for n in ([?]int{0, 1, 127, 128, 129, 300, 1000}) {
			l: List
			s: Shadow
			build_list(&r, &l, &s, n, layout, 1 + rng_below(&r, 50))
			testing.expect_value(t, length(&l), n)
			c: Cursor
			cursor_init(&c, &l, nil, 0)
			i := 0
			for d := next(&c); d != END; d = next(&c) {
				if !expect_posting(t, &c, &s.postings[i], layout) {
					break
				}
				i += 1
			}
			testing.expect_value(t, i, n)
			testing.expect_value(t, next(&c), END)
			cursor_destroy(&c)
			destroy(&l)
			shadow_destroy(&s)
		}
	}
}

@(test)
advance_lands_on_the_first_document_not_below :: proc(t: ^testing.T) {
	r := Rng{0xADA}
	for layout in layouts {
		for _ in 0 ..< 12 {
			l: List
			s: Shadow
			n := rng_below(&r, 3000)
			build_list(&r, &l, &s, n, layout, 1 + rng_below(&r, 400))
			c: Cursor
			cursor_init(&c, &l, nil, 0)
			pos := 0
			target := u32(0)
			for {
				target += u32(rng_below(&r, 1 << uint(rng_below(&r, 14))))
				for pos < len(s.postings) && s.postings[pos].doc < target {
					pos += 1
				}
				d := advance(&c, target)
				if pos == len(s.postings) {
					testing.expect_value(t, d, END)
					break
				}
				if !testing.expect_value(t, d, s.postings[pos].doc) {
					break
				}
				if rng_below(&r, 4) == 0 {
					expect_posting(t, &c, &s.postings[pos], layout)
				}
				if rng_below(&r, 3) == 0 {
					d = next(&c)
					pos += 1
					if pos == len(s.postings) {
						testing.expect_value(t, d, END)
						break
					}
					testing.expect_value(t, d, s.postings[pos].doc)
					target = d
				}
			}
			cursor_destroy(&c)
			destroy(&l)
			shadow_destroy(&s)
		}
	}
}

@(test)
deleted_and_field_filters_skip_postings :: proc(t: ^testing.T) {
	r := Rng{0xDE1}
	layout := Layout{field_words = 1, positions = true}
	l: List
	s: Shadow
	build_list(&r, &l, &s, 2000, layout, 7)
	defer destroy(&l)
	defer shadow_destroy(&s)
	deleted: roaring.Bitmap
	roaring.init(&deleted)
	defer roaring.destroy(&deleted)
	for p in s.postings {
		if rng_below(&r, 4) == 0 {
			roaring.add(&deleted, p.doc)
		}
	}
	required := Fields(0b101)
	c: Cursor
	cursor_init(&c, &l, &deleted, required)
	defer cursor_destroy(&c)
	want := make([dynamic]u32)
	defer delete(want)
	for p in s.postings {
		if !roaring.contains(&deleted, p.doc) && p.fields & required != 0 {
			append(&want, p.doc)
		}
	}
	i := 0
	for d := next(&c); d != END; d = next(&c) {
		testing.expect_value(t, d, want[i])
		i += 1
	}
	testing.expect_value(t, i, len(want))
	c2: Cursor
	cursor_init(&c2, &l, &deleted, required)
	defer cursor_destroy(&c2)
	for w in want {
		testing.expect_value(t, advance(&c2, w), w)
	}
	Counter :: struct {
		n: int,
	}
	counter := Counter{}
	removed := proc(ctx: rawptr, doc: u32) {
		(^Counter)(ctx).n += 1
	}
	before := length(&l)
	dropped, err := collect(&l, &deleted, removed, &counter)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, dropped, roaring.cardinality(&deleted))
	testing.expect_value(t, counter.n, dropped)
	testing.expect_value(t, length(&l), before - dropped)
	c3: Cursor
	cursor_init(&c3, &l, nil, 0)
	defer cursor_destroy(&c3)
	k := 0
	for &p in s.postings {
		if roaring.contains(&deleted, p.doc) {
			continue
		}
		testing.expect_value(t, next(&c3), p.doc)
		if !expect_posting(t, &c3, &p, layout) {
			break
		}
		k += 1
	}
	testing.expect_value(t, next(&c3), END)
	testing.expect_value(t, k, before - dropped)
}

@(test)
appends_reject_invalid_postings :: proc(t: ^testing.T) {
	l: List
	init(&l, Layout{field_words = 1, positions = true})
	defer destroy(&l)
	testing.expect_value(t, append_posting(&l, Posting{doc = 0, frequency = 1, fields = 1, counts = {1}, positions = {1}}), Error.Invalid_Posting)
	testing.expect_value(t, append_posting(&l, Posting{doc = 5, frequency = 1, fields = 1, counts = {1}, positions = {1}}), Error.None)
	testing.expect_value(t, append_posting(&l, Posting{doc = 5, frequency = 1, fields = 1, counts = {1}, positions = {1}}), Error.Out_Of_Order)
	testing.expect_value(t, append_posting(&l, Posting{doc = 6, frequency = 1, fields = 1, counts = {2}, positions = {3, 3}}), Error.Invalid_Posting)
	testing.expect_value(t, append_posting(&l, Posting{doc = 6, frequency = 1, fields = 3, counts = {1}, positions = {3}}), Error.Invalid_Posting)
	testing.expect_value(t, append_posting(&l, Posting{doc = 6, frequency = 1, fields = 1 << 40, counts = {1}, positions = {3}}), Error.Invalid_Posting)
	testing.expect_value(t, append_posting(&l, Posting{doc = max(u32), frequency = 1, fields = 1, counts = {1}, positions = {3}}), Error.Invalid_Posting)
	testing.expect_value(t, append_posting(&l, Posting{doc = 6, frequency = 2, fields = 3, counts = {1, 1}, positions = {3, 9}}), Error.None)
	testing.expect_value(t, length(&l), 2)
	plain: List
	init(&plain, Layout{field_words = 1})
	defer destroy(&plain)
	testing.expect_value(t, append_posting(&plain, Posting{doc = 1, frequency = 1, fields = 1, counts = {1}, positions = {1}}), Error.Invalid_Posting)
	testing.expect_value(t, append_posting(&plain, Posting{doc = 1, frequency = 1, fields = 1}), Error.None)
	c: Cursor
	cursor_init(&c, &plain, nil, 0)
	defer cursor_destroy(&c)
	next(&c)
	out := make([dynamic]u32)
	defer delete(out)
	testing.expect(t, !cursor_positions(&c, ALL_FIELDS, &out))
	testing.expect_value(t, layout_make(40, true).field_words, 2)
	testing.expect_value(t, layout_make(0, false).field_words, 1)
	testing.expect_value(t, layout_make(500, false).field_words, 4)
}

@(test)
cursors_handle_empty_lists_and_extreme_ids :: proc(t: ^testing.T) {
	l: List
	init(&l, Layout{field_words = 1})
	defer destroy(&l)
	c: Cursor
	cursor_init(&c, &l, nil, 0)
	testing.expect_value(t, next(&c), END)
	testing.expect_value(t, advance(&c, 5), END)
	cursor_destroy(&c)
	for d in ([?]u32{1, 2, DOC_LIMIT - 1, DOC_LIMIT}) {
		testing.expect_value(t, append_posting(&l, Posting{doc = d, frequency = 1, fields = 1}), Error.None)
	}
	cursor_init(&c, &l, nil, 0)
	defer cursor_destroy(&c)
	testing.expect_value(t, advance(&c, DOC_LIMIT - 1), DOC_LIMIT - 1)
	testing.expect_value(t, next(&c), DOC_LIMIT)
	testing.expect_value(t, next(&c), END)
	testing.expect_value(t, advance(&c, 3), END)
	big: List
	init(&big, Layout{field_words = 1})
	defer destroy(&big)
	for i in 0 ..< 3 * BLOCK {
		append_posting(&big, Posting{doc = u32(10 * i + 1), frequency = u32(i), fields = 1})
	}
	testing.expect_value(t, len(big.blocks), 3)
	testing.expect_value(t, big.blocks[1].max_frequency, u32(2 * BLOCK - 1))
	testing.expect_value(t, big.blocks[0].max_score, f32(0))
	b: Cursor
	cursor_init(&b, &big, nil, 0)
	defer cursor_destroy(&b)
	testing.expect_value(t, advance(&b, u32(10 * (2 * BLOCK) + 2)), u32(10 * (2 * BLOCK + 1) + 1))
	testing.expect_value(t, frequency(&b), u32(2 * BLOCK + 1))
	testing.expect_value(t, advance(&b, u32(10 * (3 * BLOCK))), END)
}

@(test)
a_flush_releases_the_tail_and_bounds_the_slack :: proc(t: ^testing.T) {
	l: List
	init(&l, layout_make(1, true))
	defer destroy(&l)
	for doc in 1 ..= 20 * BLOCK {
		positions := [?]u32{1, 5, 9}
		counts := [?]u32{3}
		testing.expect_value(t, append_posting(&l, Posting{doc = u32(doc), frequency = 3, fields = 1, counts = counts[:], positions = positions[:]}), Error.None)
		if doc % BLOCK == 0 {
			testing.expect_value(t, cap(l.tail), 0)
			testing.expect(t, cap(l.data) - len(l.data) <= len(l.data) / DATA_SLACK)
		}
	}
	testing.expect_value(t, length(&l), 20 * BLOCK)
	testing.expect_value(t, len(l.blocks), 20)
}

@(test)
budgeted_collection_matches_independent_rows_at_each_stop :: proc(t: ^testing.T) {
	r := Rng{0x9057_1192}
	for layout in layouts {
		source, fresh, oracle: List
		s: Shadow
		build_list(&r, &source, &s, 5 * BLOCK + 11, layout, 253)
		defer destroy(&source)
		defer shadow_destroy(&s)
		init(&fresh, layout)
		defer destroy(&fresh)
		init(&oracle, layout)
		defer destroy(&oracle)
		deleted: roaring.Bitmap
		roaring.init(&deleted)
		defer roaring.destroy(&deleted)
		for row, i in s.postings {
			if (i >= BLOCK && i < 2 * BLOCK) || i == 3 * BLOCK + 1 || i == 5 * BLOCK {
				roaring.add(&deleted, row.doc)
			}
		}
		budgets := [?]int{0, BLOCK, BLOCK, BLOCK, 13, BLOCK + 3, 1}
		at, turn := 0, 0
		last := u32(0)
		for at < len(s.postings) {
			budget := budgets[turn % len(budgets)]
			end := min(at + budget, len(s.postings))
			dropped := 0
			fields := Fields(0)
			for &row in s.postings[at:end] {
				if roaring.contains(&deleted, row.doc) {
					dropped += 1
				} else {
					p := Posting{row.doc, row.frequency, row.fields, row.counts[:], row.positions[:]}
					testing.expect_value(t, append_posting(&oracle, p), Error.None)
					fields |= row.fields
				}
			}
			resume, visits, skips, mask, done, err := copy_live(&source, &fresh, &deleted, last, budget)
			testing.expect_value(t, err, Error.None)
			testing.expect_value(t, done, end == len(s.postings))
			testing.expect_value(t, visits, end - at)
			testing.expect_value(t, skips, dropped)
			testing.expect_value(t, mask, fields)
			if end > at {
				testing.expect_value(t, resume, s.postings[end - 1].doc)
			} else {
				testing.expect_value(t, resume, last)
			}
			testing.expect_value(t, fresh.last, oracle.last)
			testing.expect_value(t, fresh.length, oracle.length)
			testing.expect_value(t, fresh.tail_count, oracle.tail_count)
			testing.expect_value(t, bytes_used(&fresh), bytes_used(&oracle))
			testing.expectf(t, slice.equal(fresh.blocks[:], oracle.blocks[:]), "block headers at visit %d", end)
			testing.expectf(t, slice.equal(fresh.data[:], oracle.data[:]), "compressed streams at visit %d", end)
			testing.expectf(t, slice.equal(fresh.tail[:], oracle.tail[:]), "tail records at visit %d", end)
			last, at, turn = resume, end, turn + 1
		}
		cursor: Cursor
		cursor_init(&cursor, &fresh, nil, 0)
		defer cursor_destroy(&cursor)
		for &row in s.postings {
			if !roaring.contains(&deleted, row.doc) {
				next(&cursor)
				expect_posting(t, &cursor, &row, layout)
			}
		}
		testing.expect_value(t, next(&cursor), END)
	}
}

@(test)
a_kept_cursor_copies_what_a_fresh_cursor_copies_at_each_stop :: proc(t: ^testing.T) {
	r := Rng{0x9057_C0E5}
	for layout in layouts {
		source, fresh, oracle: List
		s: Shadow
		build_list(&r, &source, &s, 6 * BLOCK + 40, layout, 7)
		defer destroy(&source)
		defer shadow_destroy(&s)
		init(&fresh, layout)
		defer destroy(&fresh)
		init(&oracle, layout)
		defer destroy(&oracle)
		deleted: roaring.Bitmap
		roaring.init(&deleted)
		defer roaring.destroy(&deleted)
		for row, i in s.postings {
			if (i >= 2 * BLOCK && i < 3 * BLOCK) || (i >= 4 * BLOCK && (i % 5 == 1 || i % 13 == 0)) {
				roaring.add(&deleted, row.doc)
			}
		}
		kept: Cursor
		cursor_init(&kept, &source, nil, 0)
		defer cursor_destroy(&kept)
		budgets := [?]int{192, 7, 192, BLOCK, 1, 192, 300, 192, 131}
		last, oracle_last := u32(0), u32(0)
		turn := 0
		for {
			budget := budgets[turn % len(budgets)]
			resume, visits, skips, mask, done, err := copy_live(&source, &fresh, &deleted, last, budget, context.allocator, &kept)
			oracle_resume, oracle_visits, oracle_skips, oracle_mask, oracle_done, oracle_err := copy_live(&source, &oracle, &deleted, oracle_last, budget)
			testing.expect_value(t, err, oracle_err)
			testing.expect_value(t, resume, oracle_resume)
			testing.expect_value(t, visits, oracle_visits)
			testing.expect_value(t, skips, oracle_skips)
			testing.expect_value(t, mask, oracle_mask)
			testing.expect_value(t, done, oracle_done)
			testing.expect_value(t, fresh.last, oracle.last)
			testing.expect_value(t, fresh.length, oracle.length)
			testing.expect_value(t, fresh.tail_count, oracle.tail_count)
			testing.expect_value(t, bytes_used(&fresh), bytes_used(&oracle))
			testing.expectf(t, slice.equal(fresh.blocks[:], oracle.blocks[:]), "block headers at turn %d", turn)
			testing.expectf(t, slice.equal(fresh.data[:], oracle.data[:]), "compressed streams at turn %d", turn)
			testing.expectf(t, slice.equal(fresh.tail[:], oracle.tail[:]), "tail records at turn %d", turn)
			last, oracle_last = resume, oracle_resume
			turn += 1
			if done || turn > 400 {
				break
			}
			if turn % 4 == 2 {
				doc := source.last
				for k in 0 ..< BLOCK / 2 + 3 {
					doc += 1 + u32(k % 3)
					counts := [?]u32{1}
					positions := [?]u32{u32(1 + k % 5)}
					p := Posting{doc = doc, frequency = u32(1 + k % 4), fields = 1}
					if layout.positions {
						p.counts, p.positions = counts[:], positions[:]
					}
					testing.expect_value(t, append_posting(&source, p), Error.None)
					if k % 6 == 0 {
						roaring.add(&deleted, doc)
					}
				}
			}
		}
		testing.expect(t, turn <= 400)
	}
}

Fail_Once :: struct {
	left: int,
}

fail_once_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Fail_Once)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left > 0 {
			f.left -= 1
			return nil, .Out_Of_Memory
		}
	}
	heap := runtime.heap_allocator()
	return heap.procedure(heap.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
a_failed_copy_resumes_with_the_same_kept_cursor :: proc(t: ^testing.T) {
	r := Rng{0x9057_F012}
	layout := layout_make(4, true)
	source, fresh, oracle: List
	s: Shadow
	build_list(&r, &source, &s, 2 * BLOCK + 1, layout, 3)
	defer destroy(&source)
	defer shadow_destroy(&s)
	init(&fresh, layout)
	defer destroy(&fresh)
	init(&oracle, layout)
	defer destroy(&oracle)
	deleted: roaring.Bitmap
	roaring.init(&deleted)
	defer roaring.destroy(&deleted)
	for i in 0 ..< BLOCK {
		roaring.add(&deleted, s.postings[i].doc)
	}
	for &row in s.postings[BLOCK:] {
		testing.expect_value(t, append_posting(&oracle, Posting{row.doc, row.frequency, row.fields, row.counts[:], row.positions[:]}), Error.None)
	}
	once := Fail_Once{left = 1}
	kept: Cursor
	cursor_init(&kept, &source, nil, 0, runtime.Allocator{fail_once_proc, &once})
	defer cursor_destroy(&kept)
	last, visited, dropped, fields, done, err := copy_live(&source, &fresh, &deleted, 0, max(int), context.allocator, &kept)
	testing.expect_value(t, err, Error.Out_Of_Memory)
	testing.expect(t, !done)
	testing.expect_value(t, once.left, 0)
	testing.expect_value(t, last, s.postings[BLOCK - 1].doc)
	testing.expect_value(t, visited, BLOCK)
	testing.expect_value(t, dropped, BLOCK)
	testing.expect_value(t, fields, Fields(0))
	testing.expect_value(t, fresh.length, u32(0))
	testing.expect_value(t, kept.block, -1)
	testing.expect(t, kept.list == &source)
	_, resumed, dropped_more, _, finished, retry_error := copy_live(&source, &fresh, &deleted, last, max(int), context.allocator, &kept)
	testing.expect_value(t, retry_error, Error.None)
	testing.expect(t, finished)
	testing.expect_value(t, resumed, BLOCK + 1)
	testing.expect_value(t, dropped_more, 0)
	testing.expect_value(t, fresh.length, oracle.length)
	testing.expect_value(t, fresh.last, oracle.last)
	testing.expect_value(t, fresh.tail_count, oracle.tail_count)
	testing.expect_value(t, bytes_used(&fresh), bytes_used(&oracle))
	testing.expect(t, slice.equal(fresh.blocks[:], oracle.blocks[:]))
	testing.expect(t, slice.equal(fresh.data[:], oracle.data[:]))
	testing.expect(t, slice.equal(fresh.tail[:], oracle.tail[:]))
}

@(test)
a_failed_copy_retries_at_the_first_uncommitted_row :: proc(t: ^testing.T) {
	r := Rng{0x9057_F011}
	layout := layout_make(4, true)
	source, fresh: List
	s: Shadow
	build_list(&r, &source, &s, 2 * BLOCK + 1, layout, 3)
	defer destroy(&source)
	defer shadow_destroy(&s)
	init(&fresh, layout)
	defer destroy(&fresh)
	deleted: roaring.Bitmap
	roaring.init(&deleted)
	defer roaring.destroy(&deleted)
	for i in 0 ..< BLOCK {
		roaring.add(&deleted, s.postings[i].doc)
	}
	last, visited, dropped, fields, done, err := copy_live(&source, &fresh, &deleted, 0, max(int), runtime.nil_allocator())
	testing.expect_value(t, err, Error.Out_Of_Memory)
	testing.expect(t, !done)
	testing.expect_value(t, last, s.postings[BLOCK - 1].doc)
	testing.expect_value(t, visited, BLOCK)
	testing.expect_value(t, dropped, BLOCK)
	testing.expect_value(t, fields, Fields(0))
	testing.expect_value(t, fresh.length, u32(0))
	_, resumed, dropped_more, _, finished, retry_error := copy_live(&source, &fresh, &deleted, last, max(int))
	testing.expect_value(t, retry_error, Error.None)
	testing.expect(t, finished)
	testing.expect_value(t, resumed, BLOCK + 1)
	testing.expect_value(t, dropped_more, 0)
	testing.expect_value(t, fresh.length, u32(BLOCK + 1))
}

@(test)
a_paused_copy_resumes_after_the_source_tail_has_become_a_block :: proc(t: ^testing.T) {
	layout := layout_make(1, false)
	source, fresh: List
	init(&source, layout)
	defer destroy(&source)
	init(&fresh, layout)
	defer destroy(&fresh)
	deleted: roaring.Bitmap
	roaring.init(&deleted)
	defer roaring.destroy(&deleted)
	for i in 1 ..< BLOCK {
		testing.expect_value(t, append_posting(&source, Posting{doc = u32(i), frequency = u32(i), fields = 1}), Error.None)
	}
	last, visits, _, _, done, e := copy_live(&source, &fresh, &deleted, 0, BLOCK / 2)
	testing.expect_value(t, e, Error.None)
	testing.expect(t, !done)
	testing.expect_value(t, visits, BLOCK / 2)
	for i in BLOCK ..= BLOCK + 3 {
		testing.expect_value(t, append_posting(&source, Posting{doc = u32(i), frequency = u32(i), fields = 1}), Error.None)
	}
	roaring.add(&deleted, u32(BLOCK - 1))
	roaring.add(&deleted, u32(BLOCK + 2))
	_, more, skipped, mask, final, retry_error := copy_live(&source, &fresh, &deleted, last, max(int))
	testing.expect_value(t, retry_error, Error.None)
	testing.expect(t, final)
	testing.expect_value(t, more, BLOCK / 2 + 3)
	testing.expect_value(t, skipped, 2)
	testing.expect_value(t, mask, Fields(1))
	c: Cursor
	cursor_init(&c, &fresh, nil, 0)
	defer cursor_destroy(&c)
	for i in 1 ..= BLOCK + 3 {
		if i != BLOCK - 1 && i != BLOCK + 2 {
			testing.expect_value(t, next(&c), u32(i))
			testing.expect_value(t, frequency(&c), u32(i))
		}
	}
	testing.expect_value(t, next(&c), END)
}
