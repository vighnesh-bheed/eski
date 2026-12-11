package ftindex

import "base:runtime"
import "core:mem"
import "core:testing"
import "../vmath"

@(private = "file")
Capped :: struct {
	parent:  runtime.Allocator,
	limit:   int,
	refuse:  bool,
	largest: int,
}

@(private = "file")
capped_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	c := (^Capped)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if c.refuse || size > c.limit {
			return nil, .Out_Of_Memory
		}
		c.largest = max(c.largest, size)
	}
	return c.parent.procedure(c.parent.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
same_bits :: proc "contextless" (a, b: f32) -> bool {
	return transmute(u32)a == transmute(u32)b
}

@(private = "file")
segment_bytes :: proc "contextless" (s: ^Vector_Segments, slot: u32) -> []u8 {
	a, i := segments_at(s, slot)
	return vmath.arena_bytes(a, i)
}

@(test)
segments_match_a_single_arena :: proc(t: ^testing.T) {
	for metric in ([?]vmath.Metric{.L2, .IP, .Cosine}) {
		for elem in ([?]vmath.Elem{.F32, .F16, .Int8}) {
			s: Vector_Segments
			flat: vmath.Arena
			testing.expect(t, segments_init(&s, elem, metric, 24, context.allocator))
			testing.expect(t, vmath.arena_init(&flat, elem, metric, 24, context.allocator, 0, .Search) == nil)
			r := Rng{u64(metric) * 16 + u64(elem) + 1}
			slots := make([dynamic]u32, context.temp_allocator)
			flats := make([dynamic]u32, context.temp_allocator)
			first: [^]u8
			for round in 0 ..< 2 {
				for _ in 0 ..< 700 {
					blob := random_blob(&r, elem, 24, false)
					x, ok := segments_insert(&s, blob)
					y, err := vmath.arena_insert_blob(&flat, blob)
					testing.expect(t, ok && err == nil)
					append(&slots, x)
					append(&flats, y)
				}
				if round == 0 {
					first = raw_data(segment_bytes(&s, slots[0]))
					for i := len(slots) - 1; i >= 1; i -= 3 {
						segments_free(&s, slots[i])
						vmath.arena_free(&flat, flats[i])
						ordered_remove(&slots, i)
						ordered_remove(&flats, i)
					}
				}
			}
			testing.expect(t, raw_data(segment_bytes(&s, slots[0])) == first)
			testing.expect_value(t, s.live, len(slots))
			testing.expectf(t, s.capacity >= s.live && s.capacity - s.live <= max(SEGMENT_STEP, s.capacity / SEGMENT_GROWTH), "%d slots for %d vectors", s.capacity, s.live)
			buf, _ := vmath.query_alloc(&s.base, context.temp_allocator)
			q, encoded := vmath.query_encode_blob(&s.base, random_blob(&r, elem, 24, false), buf)
			testing.expect(t, encoded)
			got := make([]f32, len(slots), context.temp_allocator)
			want := make([]f32, len(slots), context.temp_allocator)
			segments_query_distances(&s, &q, slots[:], got)
			vmath.arena_query_distances(&flat, &q, flats[:], want)
			for i in 0 ..< len(slots) {
				testing.expectf(t, mem.compare(segment_bytes(&s, slots[i]), vmath.arena_bytes(&flat, flats[i])) == 0, "%v %v vector %d differs", elem, metric, i)
				testing.expectf(t, same_bits(got[i], want[i]) && same_bits(segments_query_distance(&s, q, slots[i]), want[i]), "%v %v batch %d: %v, %v", elem, metric, i, got[i], want[i])
				testing.expect(t, segments_query_score(&s, q, slots[i]) == vmath.arena_query_score(&flat, q, flats[i]))
				j := (i * 7 + 3) % len(slots)
				testing.expect(t, same_bits(segments_distance(&s, slots[i], slots[j]), vmath.arena_distance(&flat, flats[i], flats[j])))
			}
			segments_destroy(&s)
			vmath.arena_destroy(&flat)
			free_all(context.temp_allocator)
		}
	}
}

@(test)
hnsw_source_grows_without_a_block_the_size_of_its_vectors :: proc(t: ^testing.T) {
	budget := Capped{parent = context.allocator, limit = 1 << 19}
	field := Field{name = "v", source = "v", kind = .Vector, weight = 1, separator = ',', vector = {method = .Hnsw, elem = .F32, metric = .L2, dim = 256, m = 8, ef_construction = 32, ef_runtime = 32}}
	src, err := hnsw_source_make(&field, runtime.Allocator{capped_proc, &budget})
	testing.expect_value(t, err, Error.None)
	defer src.destroy(src.ctx)
	h := (^Hnsw_Source)(src.ctx)
	r := Rng{0x4192}
	for id in u32(1) ..= 2000 {
		if !testing.expect_value(t, src.add(src.ctx, id, random_blob(&r, .F32, 256, false)), Error.None) {
			return
		}
		if id % 500 == 0 {
			free_all(context.temp_allocator)
		}
	}
	testing.expect_value(t, src.count(src.ctx), 2000)
	held := h.vectors.capacity * (h.vectors.base.stride + 4)
	testing.expectf(t, held > 2 * budget.limit && budget.largest * 4 < held, "largest block %d for %d bytes of vectors", budget.largest, held)
	q := Vector_Query{blob = random_blob(&r, .F32, 256, false), k = 10, accepted = -1}
	hits := make([dynamic]Vector_Hit, context.temp_allocator)
	testing.expect_value(t, src.nearest(src.ctx, &q, &hits), Error.None)
	testing.expect_value(t, len(hits), 10)
	free_all(context.temp_allocator)
}

@(test)
segments_survive_a_failed_growth :: proc(t: ^testing.T) {
	budget := Capped{parent = context.allocator, limit = max(int)}
	allocator := runtime.Allocator{capped_proc, &budget}
	s: Vector_Segments
	testing.expect(t, segments_init(&s, .F32, .L2, 4, allocator))
	r := Rng{0x4193}
	blobs := make([dynamic][]u8, context.temp_allocator)
	slots := make([dynamic]u32, context.temp_allocator)
	for len(slots) < 100 || s.live < s.capacity {
		blob := random_blob(&r, .F32, 4, false)
		x, ok := segments_insert(&s, blob)
		testing.expect(t, ok)
		append(&blobs, blob)
		append(&slots, x)
	}
	held := s.capacity
	budget.refuse = true
	_, ok := segments_insert(&s, random_blob(&r, .F32, 4, false))
	budget.refuse = false
	testing.expect(t, !ok)
	testing.expect(t, s.capacity == held && s.live == len(slots))
	for x, i in slots {
		testing.expect(t, segments_live(&s, x) && mem.compare(segment_bytes(&s, x), blobs[i]) == 0)
	}
	x, added := segments_insert(&s, blobs[0])
	testing.expect(t, added && s.capacity > held && mem.compare(segment_bytes(&s, x), blobs[0]) == 0)
	segments_destroy(&s)

	field := Field{name = "v", source = "v", kind = .Vector, weight = 1, separator = ',', vector = {method = .Hnsw, elem = .F32, metric = .L2, dim = 4, m = 8, ef_construction = 32, ef_runtime = 32}}
	src, err := hnsw_source_make(&field, allocator)
	testing.expect_value(t, err, Error.None)
	defer src.destroy(src.ctx)
	h := (^Hnsw_Source)(src.ctx)
	n := u32(0)
	for n < 100 || h.vectors.live < h.vectors.capacity {
		n += 1
		testing.expect_value(t, src.add(src.ctx, n, random_blob(&r, .F32, 4, false)), Error.None)
	}
	budget.refuse = true
	failed := src.add(src.ctx, n + 1, random_blob(&r, .F32, 4, false))
	budget.refuse = false
	testing.expectf(t, failed == .Vector_Source || failed == .Out_Of_Memory, "add during refused growth: %v", failed)
	testing.expect_value(t, src.count(src.ctx), int(n))
	testing.expect_value(t, h.vectors.live, int(n))
	q := Vector_Query{blob = random_blob(&r, .F32, 4, false), k = 10, accepted = -1}
	hits := make([dynamic]Vector_Hit, context.temp_allocator)
	testing.expect_value(t, src.nearest(src.ctx, &q, &hits), Error.None)
	testing.expect_value(t, len(hits), 10)
	testing.expect_value(t, src.add(src.ctx, n + 1, random_blob(&r, .F32, 4, false)), Error.None)
	testing.expect_value(t, src.count(src.ctx), int(n) + 1)
	free_all(context.temp_allocator)
}

@(test)
segments_free_empty_blocks_with_room_elsewhere :: proc(t: ^testing.T) {
	s: Vector_Segments
	testing.expect(t, segments_init(&s, .F32, .L2, 4, context.allocator))
	defer segments_destroy(&s)
	r := Rng{0x4194}
	blobs := make([dynamic][]u8, context.temp_allocator)
	slots := make([dynamic]u32, context.temp_allocator)
	for _ in 0 ..< 1200 {
		blob := random_blob(&r, .F32, 4, false)
		x, ok := segments_insert(&s, blob)
		testing.expect(t, ok)
		append(&blobs, blob)
		append(&slots, x)
	}
	held, entries := s.capacity, len(s.segments)
	for x in slots[:600] {
		segments_free(&s, x)
	}
	testing.expectf(t, s.live == 600 && s.capacity <= held - 512, "%d slots held for %d vectors, %d before", s.capacity, s.live, held)
	for x, i in slots[600:] {
		testing.expect(t, segments_live(&s, x) && mem.compare(segment_bytes(&s, x), blobs[600 + i]) == 0)
	}
	for _ in 0 ..< 600 {
		_, ok := segments_insert(&s, random_blob(&r, .F32, 4, false))
		testing.expect(t, ok)
	}
	testing.expectf(t, s.live == 1200 && len(s.segments) == entries, "%d entries, %d before", len(s.segments), entries)
	for s.live < s.capacity {
		_, ok := segments_insert(&s, random_blob(&r, .F32, 4, false))
		testing.expect(t, ok)
	}
	full := s.capacity
	extra, ok := segments_insert(&s, random_blob(&r, .F32, 4, false))
	testing.expect(t, ok && s.capacity > full)
	grown := s.capacity
	segments_free(&s, extra)
	testing.expect_value(t, s.capacity, grown)
	free_all(context.temp_allocator)
}

@(test)
segments_never_issue_the_nil_slot :: proc(t: ^testing.T) {
	s: Vector_Segments
	testing.expect(t, segments_init(&s, .F32, .L2, 4, context.allocator))
	defer segments_destroy(&s)
	full := vmath.Arena{cap = 1, high = 1, free = vmath.NIL_SLOT}
	for _ in 0 ..< SEGMENTS_MAX - 1 {
		append(&s.segments, full)
	}
	s.capacity = SEGMENTS_MAX - 1
	blob := make([]u8, 16, context.temp_allocator)
	x, ok := segments_insert(&s, blob)
	testing.expect(t, ok && x == u32(SEGMENTS_MAX - 1) << SEGMENT_SHIFT && x != vmath.NIL_SLOT)
	for s.segments[SEGMENTS_MAX - 1].high < s.segments[SEGMENTS_MAX - 1].cap {
		x, ok = segments_insert(&s, blob)
		testing.expect(t, ok && x != vmath.NIL_SLOT && x >> SEGMENT_SHIFT == SEGMENTS_MAX - 1)
	}
	held := s.capacity
	_, ok = segments_insert(&s, blob)
	testing.expect(t, !ok)
	testing.expect(t, len(s.segments) == SEGMENTS_MAX && s.capacity == held)
	free_all(context.temp_allocator)
}
