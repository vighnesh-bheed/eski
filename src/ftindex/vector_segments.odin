package ftindex

import "base:runtime"
import "../vmath"

SEGMENT_SHIFT :: 16

SEGMENT_SLOTS :: 1 << SEGMENT_SHIFT

SEGMENT_MASK :: u32(SEGMENT_SLOTS - 1)

SEGMENTS_MAX :: SEGMENT_SLOTS - 1

SEGMENT_FIRST :: 4

SEGMENT_STEP :: 64

SEGMENT_GROWTH :: 8

#assert(u32(SEGMENTS_MAX - 1) << SEGMENT_SHIFT | SEGMENT_MASK < vmath.NIL_SLOT)
#assert(SEGMENT_SLOTS <= vmath.SLOT_LIMIT)

Vector_Segments :: struct {
	base:      vmath.Arena,
	segments:  [dynamic]vmath.Arena,
	capacity:  int,
	live:      int,
	open:      int,
	allocator: runtime.Allocator,
}

segment_size :: proc "contextless" (held: int) -> int {
	return min(max(held / SEGMENT_GROWTH, min(max(held, SEGMENT_FIRST), SEGMENT_STEP)), SEGMENT_SLOTS)
}

segments_init :: proc(s: ^Vector_Segments, elem: vmath.Elem, metric: vmath.Metric, dim: int, allocator: runtime.Allocator) -> bool {
	s^ = {allocator = allocator}
	if vmath.arena_init(&s.base, elem, metric, dim, allocator, 0, .Search) != nil {
		return false
	}
	s.segments = make([dynamic]vmath.Arena, allocator)
	return true
}

segments_destroy :: proc(s: ^Vector_Segments) {
	for &a in s.segments {
		vmath.arena_destroy(&a)
	}
	delete(s.segments)
	vmath.arena_destroy(&s.base)
	s.segments = nil
	s.capacity, s.live, s.open = 0, 0, 0
}

segments_at :: #force_inline proc "contextless" (s: ^Vector_Segments, slot: u32) -> (^vmath.Arena, u32) {
	return &s.segments[slot >> SEGMENT_SHIFT], slot & SEGMENT_MASK
}

segments_live :: proc "contextless" (s: ^Vector_Segments, slot: u32) -> bool {
	if int(slot >> SEGMENT_SHIFT) >= len(s.segments) {
		return false
	}
	a, i := segments_at(s, slot)
	return vmath.arena_is_live(a, i)
}

@(private = "file")
segments_add :: proc(s: ^Vector_Segments) -> bool {
	k := len(s.segments)
	for a, i in s.segments {
		if a.cap == 0 {
			k = i
			break
		}
	}
	if k >= SEGMENTS_MAX {
		return false
	}
	size := segment_size(s.capacity)
	seg: vmath.Arena
	if vmath.arena_init(&seg, s.base.elem, s.base.metric, s.base.dim, s.allocator, size, .Search) != nil {
		return false
	}
	if k == len(s.segments) {
		if _, err := append(&s.segments, seg); err != nil {
			vmath.arena_destroy(&seg)
			return false
		}
	} else {
		s.segments[k] = seg
	}
	s.capacity += size
	s.open = min(s.open, k)
	return true
}

segments_insert :: proc(s: ^Vector_Segments, blob: []u8) -> (slot: u32, ok: bool) {
	if len(blob) != s.base.stride {
		return vmath.NIL_SLOT, false
	}
	for {
		for s.open < len(s.segments) && s.segments[s.open].free == vmath.NIL_SLOT && s.segments[s.open].high == s.segments[s.open].cap {
			s.open += 1
		}
		if s.open < len(s.segments) {
			break
		}
		if !segments_add(s) {
			return vmath.NIL_SLOT, false
		}
	}
	i, err := vmath.arena_insert_blob(&s.segments[s.open], blob)
	if err != nil {
		return vmath.NIL_SLOT, false
	}
	s.live += 1
	return u32(s.open) << SEGMENT_SHIFT | i, true
}

segments_free :: proc(s: ^Vector_Segments, slot: u32) {
	k := int(slot >> SEGMENT_SHIFT)
	if k >= len(s.segments) {
		return
	}
	a := &s.segments[k]
	if vmath.arena_free(a, slot & SEGMENT_MASK) != .None {
		return
	}
	s.live -= 1
	s.open = min(s.open, k)
	if a.live == 0 && s.capacity - int(a.cap) - s.live >= int(a.cap) {
		s.capacity -= int(a.cap)
		vmath.arena_destroy(a)
	}
}

segments_query :: #force_inline proc "contextless" (s: ^Vector_Segments, slot: u32) -> vmath.Query {
	a, i := segments_at(s, slot)
	return vmath.Query{data = raw_data(vmath.arena_bytes(a, i)), aux = vmath.arena_aux(a, i)}
}

segments_distance :: proc "contextless" (s: ^Vector_Segments, x, y: u32) -> f32 {
	a := segments_query(s, x)
	b := segments_query(s, y)
	return s.base.distance(a.data, a.aux, b.data, b.aux, s.base.dim)
}

segments_query_distance :: proc "contextless" (s: ^Vector_Segments, q: vmath.Query, slot: u32) -> f32 {
	b := segments_query(s, slot)
	return s.base.distance(q.data, q.aux, b.data, b.aux, s.base.dim)
}

segments_query_score :: proc "contextless" (s: ^Vector_Segments, q: vmath.Query, slot: u32) -> f64 {
	if s.base.score == nil {
		return f64(segments_query_distance(s, q, slot))
	}
	b := segments_query(s, slot)
	return s.base.score(q.data, q.aux, b.data, b.aux, s.base.dim)
}

segments_query_distances :: proc "contextless" (s: ^Vector_Segments, q: ^vmath.Query, slots: []u32, out: []f32) {
	n := min(len(slots), len(out))
	ahead := vmath.prefetch_ahead(&s.base)
	for i in 0 ..< min(n, ahead) {
		a, x := segments_at(s, slots[i])
		vmath.arena_prefetch(a, x)
	}
	for i in 0 ..< n {
		if i + ahead < n {
			a, x := segments_at(s, slots[i + ahead])
			vmath.arena_prefetch(a, x)
		}
		out[i] = segments_query_distance(s, q^, slots[i])
	}
}
