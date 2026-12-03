package postings

import "core:math/bits"
import "../roaring"
import sv "../svbyte"

BLOCK :: 128

FIELD_WORDS_MAX :: 4

DOC_LIMIT :: max(u32) - 1

DATA_SLACK :: 4

END :: max(u32)

Fields :: u128

ALL_FIELDS :: ~Fields(0)

Error :: enum u8 {
	None,
	Out_Of_Memory,
	Out_Of_Order,
	Invalid_Posting,
}

Layout :: struct {
	field_words: u8,
	positions:   bool,
}

Posting :: struct {
	doc:       u32,
	frequency: u32,
	fields:    Fields,
	counts:    []u32,
	positions: []u32,
}

Block :: struct {
	last:          u32,
	offset:        u32,
	size:          u32,
	frequency_at:  u32,
	field_at:      u32,
	count_at:      u32,
	position_at:   u32,
	field_values:  u32,
	positions:     u32,
	max_frequency: u32,
	max_score:     f32,
	count:         u16,
}

List :: struct {
	blocks:     [dynamic]Block,
	data:       [dynamic]u8,
	tail:       [dynamic]u32,
	tail_count: u32,
	length:     u32,
	last:       u32,
	layout:     Layout,
}

Removed_Proc :: #type proc(ctx: rawptr, doc: u32)

layout_make :: proc "contextless" (text_fields: int, positions: bool) -> Layout {
	words := clamp((text_fields + 31) / 32, 1, FIELD_WORDS_MAX)
	return Layout{field_words = u8(words), positions = positions}
}

init :: proc(l: ^List, layout: Layout, allocator := context.allocator) {
	l^ = List{layout = layout}
	if l.layout.field_words == 0 {
		l.layout.field_words = 1
	}
	l.blocks = make([dynamic]Block, 0, 0, allocator)
	l.data = make([dynamic]u8, 0, 0, allocator)
	l.tail = make([dynamic]u32, 0, 0, allocator)
}

destroy :: proc(l: ^List) {
	delete(l.blocks)
	delete(l.data)
	delete(l.tail)
	l^ = List{}
}

length :: #force_inline proc "contextless" (l: ^List) -> int {
	return int(l.length)
}

last_doc :: #force_inline proc "contextless" (l: ^List) -> u32 {
	return l.last
}

bytes_used :: proc "contextless" (l: ^List) -> int {
	return size_of(List) + cap(l.blocks) * size_of(Block) + cap(l.data) + cap(l.tail) * size_of(u32)
}

encoded_bytes :: proc "contextless" (l: ^List) -> int {
	return len(l.blocks) * size_of(Block) + len(l.data) + len(l.tail) * size_of(u32)
}

mask_fits :: proc "contextless" (fields: Fields, words: u8) -> bool {
	if words >= 4 {
		return true
	}
	return fields >> (32 * uint(words)) == 0
}

field_count :: #force_inline proc "contextless" (fields: Fields) -> int {
	return int(bits.count_ones(u64(fields))) + int(bits.count_ones(u64(fields >> 64)))
}

validate :: proc "contextless" (l: ^List, p: ^Posting) -> Error {
	if p.doc == 0 || p.doc > DOC_LIMIT {
		return .Invalid_Posting
	}
	if l.length > 0 && p.doc <= l.last {
		return .Out_Of_Order
	}
	if !mask_fits(p.fields, l.layout.field_words) {
		return .Invalid_Posting
	}
	if !l.layout.positions {
		if len(p.positions) != 0 || len(p.counts) != 0 {
			return .Invalid_Posting
		}
		return .None
	}
	if len(p.counts) != field_count(p.fields) {
		return .Invalid_Posting
	}
	total := 0
	for c in p.counts {
		total += int(c)
	}
	if total != len(p.positions) {
		return .Invalid_Posting
	}
	for i in 1 ..< len(p.positions) {
		if p.positions[i] <= p.positions[i - 1] {
			return .Invalid_Posting
		}
	}
	return .None
}

append_posting :: proc(l: ^List, p: Posting) -> Error {
	p := p
	validate(l, &p) or_return
	return append_validated(l, p)
}

@(private = "file")
append_validated :: proc(l: ^List, p: Posting) -> Error {
	words := int(l.layout.field_words)
	need := 2 + words
	if l.layout.positions {
		need += len(p.counts) + len(p.positions)
	}
	start := len(l.tail)
	if start + need > cap(l.tail) {
		if err := reserve(&l.tail, max(2 * cap(l.tail), start + need, 64)); err != nil {
			return .Out_Of_Memory
		}
	}
	if err := resize(&l.tail, start + need); err != nil {
		return .Out_Of_Memory
	}
	t := l.tail[start:]
	t[0] = p.doc
	t[1] = p.frequency
	for w in 0 ..< words {
		t[2 + w] = u32(p.fields >> (32 * uint(w)))
	}
	if l.layout.positions {
		at := 2 + words
		copy(t[at:], p.counts)
		copy(t[at + len(p.counts):], p.positions)
	}
	previous_last := l.last
	l.tail_count += 1
	l.length += 1
	l.last = p.doc
	if l.tail_count == BLOCK {
		if e := flush(l); e != .None {
			resize(&l.tail, start)
			l.tail_count -= 1
			l.length -= 1
			l.last = previous_last
			return e
		}
	}
	return .None
}

record_length :: proc "contextless" (l: ^List, tail: []u32, at: int) -> int #no_bounds_check {
	words := int(l.layout.field_words)
	n := 2 + words
	if !l.layout.positions {
		return n
	}
	mask := tail_mask(tail, at, words)
	fields := field_count(mask)
	total := 0
	for i in 0 ..< fields {
		total += int(tail[at + n + i])
	}
	return n + fields + total
}

tail_mask :: #force_inline proc "contextless" (tail: []u32, at: int, words: int) -> Fields #no_bounds_check {
	m := Fields(0)
	for w in 0 ..< words {
		m |= Fields(tail[at + 2 + w]) << (32 * uint(w))
	}
	return m
}

@(private = "file")
block_output :: proc(l: ^List, n, field_values, positions: int) -> (out: []u8, err: Error) {
	words := int(l.layout.field_words)
	worst := sv.max_encoded(n) * (2 + words) + sv.max_encoded(field_values) + sv.max_encoded(positions)
	base := len(l.data)
	if base + worst > cap(l.data) {
		if reserve(&l.data, max(cap(l.data) + cap(l.data) / DATA_SLACK, base + worst)) != nil {
			return nil, .Out_Of_Memory
		}
	}
	if resize(&l.data, base + worst) != nil {
		return nil, .Out_Of_Memory
	}
	return l.data[base:], .None
}

@(private = "file")
commit_block :: proc(l: ^List, b: Block, base, size: int) -> Error {
	resize(&l.data, base + size)
	if _, err := append(&l.blocks, b); err != nil {
		resize(&l.data, base)
		return .Out_Of_Memory
	}
	release_tail(l)
	l.tail_count = 0
	trim_data(l)
	return .None
}

flush :: proc(l: ^List) -> Error #no_bounds_check {
	words := int(l.layout.field_words)
	n := int(l.tail_count)
	tail := l.tail[:]
	field_values, positions := 0, 0
	max_frequency := u32(0)
	starts: [BLOCK + 1]int = ---
	position_at: [BLOCK]int = ---
	starts[0] = 0
	for i in 0 ..< n {
		at := starts[i]
		max_frequency = max(max_frequency, tail[at + 1])
		from := at + 2 + words
		total := 0
		if l.layout.positions {
			fields := field_count(tail_mask(tail, at, words))
			field_values += fields
			for c in tail[from:from + fields] {
				total += int(c)
			}
			from += fields
			positions += total
			position_at[i] = from
		}
		starts[i + 1] = from + total
	}
	base := len(l.data)
	out := block_output(l, n, field_values, positions) or_return
	previous := u32(0)
	if len(l.blocks) > 0 {
		previous = l.blocks[len(l.blocks) - 1].last
	}
	b := Block{offset = u32(base), count = u16(n), max_frequency = max_frequency, field_values = u32(field_values), positions = u32(positions)}
	w: sv.Writer
	sv.writer_init(&w, out, n)
	for at in starts[:n] {
		sv.writer_put(&w, tail[at] - previous)
		previous = tail[at]
	}
	b.last = previous
	cursor := w.pos
	b.frequency_at = u32(cursor)
	sv.writer_init(&w, out[cursor:], n)
	for at in starts[:n] {
		sv.writer_put(&w, tail[at + 1])
	}
	cursor += w.pos
	b.field_at = u32(cursor)
	sv.writer_init(&w, out[cursor:], n * words)
	for at in starts[:n] {
		for k in 0 ..< words {
			sv.writer_put(&w, tail[at + 2 + k])
		}
	}
	cursor += w.pos
	b.count_at = u32(cursor)
	if l.layout.positions {
		sv.writer_init(&w, out[cursor:], field_values)
		for at, i in starts[:n] {
			for count in tail[at + 2 + words:position_at[i]] {
				sv.writer_put(&w, count)
			}
		}
		cursor += w.pos
	}
	b.position_at = u32(cursor)
	if l.layout.positions {
		sv.writer_init(&w, out[cursor:], positions)
		for at, i in position_at[:n] {
			prev := u32(0)
			for pos in tail[at:starts[i + 1]] {
				sv.writer_put(&w, pos - prev)
				prev = pos
			}
		}
		cursor += w.pos
	}
	b.size = u32(cursor)
	return commit_block(l, b, base, cursor)
}

release_tail :: proc(l: ^List) {
	allocator := l.tail.allocator
	delete(l.tail)
	l.tail = make([dynamic]u32, 0, 0, allocator)
}

trim_data :: proc(l: ^List) {
	used := len(l.data)
	if cap(l.data) - used > used / DATA_SLACK {
		shrink(&l.data, used + used / (2 * DATA_SLACK))
	}
}

trim :: proc(l: ^List) {
	shrink(&l.data)
	shrink(&l.blocks)
	if len(l.tail) == 0 {
		release_tail(l)
	} else {
		shrink(&l.tail)
	}
}

collect :: proc(l: ^List, deleted: ^roaring.Bitmap, removed: Removed_Proc = nil, removed_ctx: rawptr = nil, scratch := context.allocator) -> (dropped: int, err: Error) {
	fresh: List
	init(&fresh, l.layout, l.blocks.allocator)
	_, _, dropped, _, _, err = copy_live(l, &fresh, deleted, 0, max(int), scratch)
	if err != .None || dropped == 0 {
		destroy(&fresh)
		return 0, err
	}
	if removed != nil {
		c: Cursor
		cursor_init(&c, l, nil, 0, scratch)
		defer cursor_destroy(&c)
		for doc := next(&c); doc != END; doc = next(&c) {
			if roaring.contains(deleted, doc) {
				removed(removed_ctx, doc)
			}
		}
	}
	destroy(l)
	l^ = fresh
	trim(l)
	return dropped, .None
}

@(private = "file")
append_current :: proc(fresh: ^List, c: ^Cursor) -> (fields: Fields, err: Error) {
	p := Posting{doc = c.doc, frequency = frequency(c)}
	if c.list.layout.positions {
		ok: bool
		p.fields, p.counts, p.positions, ok = current(c)
		if !ok {
			return 0, .Out_Of_Memory
		}
	} else {
		if !ensure_fields(c) {
			return 0, .Out_Of_Memory
		}
		p.fields = mask_at(c, c.index)
	}
	if fresh.layout != c.list.layout || p.doc <= fresh.last {
		validate(fresh, &p) or_return
	}
	append_validated(fresh, p) or_return
	return p.fields, .None
}

@(private = "file")
append_row :: proc(fresh: ^List, c: ^Cursor) -> (fields: Fields, err: Error) #no_bounds_check {
	l := c.list
	if c.block >= len(l.blocks) || !l.layout.positions || fresh.layout != l.layout || c.doc <= fresh.last {
		return append_current(fresh, c)
	}
	ensure_frequencies(c)
	if !ensure_positions(c) {
		return 0, .Out_Of_Memory
	}
	i := c.index
	words := int(l.layout.field_words)
	count_from, count_to := int(c.count_start[i]), int(c.count_start[i + 1])
	position_from, position_to := int(c.position_start[i]), int(c.position_start[i + 1])
	need := 2 + words + (count_to - count_from) + (position_to - position_from)
	start := len(fresh.tail)
	if start + need > cap(fresh.tail) {
		if reserve(&fresh.tail, max(2 * cap(fresh.tail), start + need, 64)) != nil {
			return 0, .Out_Of_Memory
		}
	}
	if non_zero_resize(&fresh.tail, start + need) != nil {
		return 0, .Out_Of_Memory
	}
	t := fresh.tail[start:]
	t[0] = c.doc
	t[1] = c.frequencies[i]
	for w in 0 ..< words {
		t[2 + w] = c.masks[i * words + w]
	}
	at := 2 + words
	copy(t[at:], c.counts[count_from:count_to])
	copy(t[at + count_to - count_from:], c.positions[position_from:position_to])
	previous_last := fresh.last
	fresh.tail_count += 1
	fresh.length += 1
	fresh.last = c.doc
	if fresh.tail_count == BLOCK {
		if e := flush(fresh); e != .None {
			resize(&fresh.tail, start)
			fresh.tail_count -= 1
			fresh.length -= 1
			fresh.last = previous_last
			return 0, e
		}
	}
	return mask_at(c, i), .None
}

@(private = "file")
copy_block :: proc(fresh: ^List, c: ^Cursor) -> (fields: Fields, err: Error) {
	if !ensure_fields(c) {
		return 0, .Out_Of_Memory
	}
	for i in 0 ..< c.count {
		fields |= mask_at(c, i)
	}
	b := c.list.blocks[c.block]
	base := len(fresh.data)
	out := block_output(fresh, c.count, int(b.field_values), int(b.positions)) or_return
	copy(out, c.list.data[int(b.offset):int(b.offset) + int(b.size)])
	b.offset = u32(base)
	b.max_score = 0
	commit_block(fresh, b, base, int(b.size)) or_return
	fresh.length += u32(c.count)
	fresh.last = b.last
	return fields, .None
}

@(private = "file")
resumable :: proc "contextless" (c: ^Cursor, l: ^List, after: u32) -> bool #no_bounds_check {
	if c.list != l || c.block < 0 || c.block >= len(l.blocks) || c.index < 0 || c.index >= c.count {
		return false
	}
	b := &l.blocks[c.block]
	return int(b.count) == c.count && c.docs[c.count - 1] == b.last && c.docs[c.index] == after
}

copy_live :: proc(l, fresh: ^List, deleted: ^roaring.Bitmap, after: u32, budget: int, scratch := context.allocator, kept: ^Cursor = nil) -> (last: u32, visited: int, dropped: int, fields: Fields, done: bool, err: Error) {
	last = after
	if after >= l.last {
		return last, 0, 0, 0, true, .None
	}
	if budget <= 0 {
		return last, 0, 0, 0, false, .None
	}
	local: Cursor = ---
	c := kept
	if c == nil {
		c = &local
		cursor_init(c, l, nil, 0, scratch)
	} else if !resumable(c, l, after) {
		cursor_rewind(c, l)
	}
	defer if c == &local {
		cursor_destroy(c)
	}
	it: roaring.Iterator
	roaring.iterator_init(&it, deleted)
	dead, any_dead := roaring.advance(&it, after + 1)
	for doc := advance(c, after + 1); doc != END; doc = next(c) {
		if any_dead && dead < doc {
			dead, any_dead = roaring.advance(&it, doc)
		}
		copied := 1
		if any_dead && dead == doc {
			dropped += 1
			dead, any_dead = roaring.next(&it)
		} else {
			bulk := c.index == 0 && c.block < len(l.blocks) && c.count == BLOCK && c.count <= budget - visited &&
			        fresh.tail_count == 0 && fresh.layout == l.layout &&
			        (!any_dead || dead > c.docs[c.count - 1])
			if bulk {
				base := l.blocks[c.block - 1].last if c.block > 0 else 0
				bulk = fresh.last == base && u64(len(l.data)) <= u64(max(u32))
			}
			mask: Fields
			if bulk {
				mask, err = copy_block(fresh, c)
				copied = c.count
				c.index = c.count - 1
				doc = c.docs[c.index]
			} else {
				mask, err = append_row(fresh, c)
			}
			if err != .None {
				cursor_rewind(c, l)
				return last, visited, dropped, fields, false, err
			}
			fields |= mask
		}
		visited += copied
		last = doc
		if visited == budget {
			return last, visited, dropped, fields, last == l.last, .None
		}
	}
	return last, visited, dropped, fields, true, .None
}
