package vsettype

import "base:intrinsics"
import "base:runtime"
import lbl "../label"

GOLDEN_GAMMA :: u64(0x9E3779B97F4A7C15)
STREAM_BASE :: u64(0xBB67AE8584CAA73B)

vset_uid_next: u64
random_state: u64 = 0x6A09E667F3BCC909
STREAM_CHUNK :: 256
stream_chunks: [(lbl.LABEL_LIMIT + STREAM_CHUNK) / STREAM_CHUNK][^]u64

next_uid :: proc "contextless" () -> u64 {
	return intrinsics.atomic_add_explicit(&vset_uid_next, 1, .Relaxed)
}

stream_seed :: #force_inline proc "contextless" (id: lbl.Id) -> u64 {
	return mix64(STREAM_BASE + u64(id) * GOLDEN_GAMMA) | 1
}

label_stream :: proc(id: lbl.Id) -> ^u64 {
	c := int(id) / STREAM_CHUNK
	if c >= len(stream_chunks) {
		return nil
	}
	if stream_chunks[c] == nil {
		p := runtime.heap_alloc(STREAM_CHUNK * size_of(u64), false)
		if p == nil {
			return nil
		}
		chunk := ([^]u64)(p)
		for i in 0 ..< STREAM_CHUNK {
			chunk[i] = stream_seed(lbl.Id(c * STREAM_CHUNK + i))
		}
		stream_chunks[c] = chunk
	}
	return &stream_chunks[c][int(id) % STREAM_CHUNK]
}

stream_next :: #force_inline proc "contextless" (state: ^u64) -> u64 {
	state^ += GOLDEN_GAMMA
	return mix64(state^)
}

stream_below :: proc "contextless" (state: ^u64, n: u64) -> u64 {
	if n <= 1 {
		return 0
	}
	floor := (u64(0) - n) % n
	for {
		v := stream_next(state)
		if v >= floor {
			return v % n
		}
	}
}


mix64 :: #force_inline proc "contextless" (v: u64) -> u64 {
	z := v
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

rand64 :: proc "contextless" () -> u64 {
	return mix64(intrinsics.atomic_add_explicit(&random_state, GOLDEN_GAMMA, .Relaxed) + GOLDEN_GAMMA)
}

rand_below :: proc "contextless" (n: u64) -> u64 {
	if n <= 1 {
		return 0
	}
	floor := (u64(0) - n) % n
	for {
		v := rand64()
		if v >= floor {
			return v % n
		}
	}
}

random_member :: proc "contextless" (s: Vset) -> (slot: u32, ok: bool) {
	if s == nil || s.count == 0 {
		return NIL_SLOT, false
	}
	return s.order[rand_below(u64(s.count))], true
}

repeat_total :: #force_inline proc "contextless" (count: i64) -> u64 {
	if count >= 0 {
		return 0
	}
	return u64(~count) + 1
}

shuffle_slots :: proc "contextless" (slots: []u32) {
	for i := len(slots) - 1; i > 0; i -= 1 {
		j := int(rand_below(u64(i + 1)))
		slots[i], slots[j] = slots[j], slots[i]
	}
}

Pick_Set :: struct {
	keys: []u32,
	mask: u32,
}

pick_insert :: proc "contextless" (p: ^Pick_Set, v: u32) -> bool {
	h := (v * 0x9E3779B1) & p.mask
	for {
		k := p.keys[h]
		if k == max(u32) {
			p.keys[h] = v
			return true
		}
		if k == v {
			return false
		}
		h = (h + 1) & p.mask
	}
}
