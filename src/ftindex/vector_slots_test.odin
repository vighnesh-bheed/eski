package ftindex

import "base:runtime"
import "core:mem"
import "core:testing"
import "../hnsw"
import "../vmath"

@(private = "file")
Limited :: struct {
	parent:  runtime.Allocator,
	left:    int,
	refused: int,
}

@(private = "file")
limited_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	l := (^Limited)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if l.left == 0 {
			l.refused += 1
			if l.refused > 10_000 {
				panic("an allocation was retried without end after it failed")
			}
			return nil, .Out_Of_Memory
		}
		l.left -= 1
	}
	return l.parent.procedure(l.parent.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
slots_field :: proc() -> Field {
	return Field{name = "v", source = "v", kind = .Vector, weight = 1, separator = ',', vector = {method = .Hnsw, elem = .F32, metric = .L2, dim = 4, m = 8, ef_construction = 32, ef_runtime = 32}}
}

@(private = "file")
map_consistent :: proc(t: ^testing.T, m: ^Id_Map($V)) -> bool {
	n := len(m.entries)
	if n == 0 {
		return testing.expect_value(t, m.count, 0)
	}
	if !testing.expectf(t, n >= ID_MAP_MIN && n & (n - 1) == 0 && m.count * 4 <= n * 3, "%d entries for %d keys", n, m.count) {
		return false
	}
	live := 0
	for e in m.entries {
		if e.key == 0 {
			continue
		}
		live += 1
		v, found := id_map_get(m, e.key)
		if !testing.expectf(t, found && v == e.value, "key %d cannot be found", e.key) {
			return false
		}
	}
	return testing.expectf(t, live == m.count, "%d keys stored, %d counted", live, m.count)
}

@(private = "file")
graph_consistent :: proc(t: ^testing.T, h: ^Hnsw_Source) -> bool {
	live := 0
	for doc, slot in h.slot_doc {
		if !hnsw.is_live(&h.graph, u32(slot)) {
			continue
		}
		live += 1
		a := h.slot_arena[slot]
		if !testing.expectf(t, a != vmath.NIL_SLOT && vmath.arena_is_live(&h.arena, a), "graph slot %d is live without a vector", slot) {
			return false
		}
		if doc != 0 {
			back, found := id_map_get(&h.docs, doc)
			if !testing.expectf(t, found && back == u32(slot), "slot %d holds document %d", slot, doc) {
				return false
			}
		}
	}
	return testing.expectf(t, live == h.docs.count + h.stranded && int(h.arena.live) == live, "graph %d, documents %d, stranded %d, arena %d", live, h.docs.count, h.stranded, h.arena.live) && map_consistent(t, &h.docs)
}

@(test)
id_map_agrees_with_a_reference :: proc(t: ^testing.T) {
	m: Id_Map(u32)
	id_map_init(&m, context.allocator)
	defer id_map_destroy(&m)
	ref := make(map[u32]u32, context.allocator)
	defer delete(ref)
	testing.expect(t, !id_map_set(&m, 5, 1))
	testing.expect(t, id_map_reserve(&m))
	testing.expect(t, !id_map_set(&m, 0, 1))
	_, found := id_map_get(&m, 0)
	testing.expect(t, !found)
	r := Rng{0x1d}
	for round in 0 ..< 3 {
		for step in 0 ..< 20000 {
			key := u32(1 + rng_below(&r, 3000)) if round != 1 else u32(1 + rng_next(&r) % u64(max(u32) - 1))
			if rng_below(&r, 3) != 0 {
				value := u32(rng_next(&r))
				if !testing.expect(t, id_map_reserve(&m) && id_map_set(&m, key, value)) {
					return
				}
				ref[key] = value
			} else {
				id_map_remove(&m, key)
				delete_key(&ref, key)
			}
			if step % 997 == 0 && !map_consistent(t, &m) {
				return
			}
		}
		testing.expect_value(t, m.count, len(ref))
		for key, value in ref {
			v, ok := id_map_get(&m, key)
			testing.expectf(t, ok && v == value, "key %d", key)
		}
		for key in ref {
			id_map_remove(&m, key)
			if m.count % 499 == 0 && !map_consistent(t, &m) {
				return
			}
		}
		clear(&ref)
		testing.expect(t, m.count == 0 && m.entries == nil)
	}
	for key in u32(1) ..= 12 {
		testing.expect(t, id_map_reserve(&m) && id_map_set(&m, key, key))
	}
	testing.expect_value(t, len(m.entries), ID_MAP_MIN)
	testing.expect(t, !id_map_set(&m, 13, 13))
	testing.expect(t, id_map_set(&m, 12, 7))
	testing.expect_value(t, m.count, 12)
}

@(test)
hnsw_source_slot_table_follows_churn :: proc(t: ^testing.T) {
	field := slots_field()
	src, err := hnsw_source_make(&field, context.allocator)
	testing.expect_value(t, err, Error.None)
	defer src.destroy(src.ctx)
	h := (^Hnsw_Source)(src.ctx)
	r := Rng{0x419}
	live := make(map[u32]bool, context.allocator)
	defer delete(live)
	current: [300]u32
	next := u32(1)
	testing.expect_value(t, src.add(src.ctx, 0, random_blob(&r, .F32, 4, false)), Error.Vector_Source)
	for round in 0 ..< 6000 {
		d := rng_below(&r, len(current))
		if current[d] != 0 {
			src.remove(src.ctx, current[d])
			delete_key(&live, current[d])
			current[d] = 0
		}
		if rng_below(&r, 4) != 0 {
			next += u32(1 + rng_below(&r, 2000)) if round % 7 == 0 else 1
			if !testing.expect_value(t, src.add(src.ctx, next, random_blob(&r, .F32, 4, false)), Error.None) {
				return
			}
			current[d] = next
			live[next] = true
		}
		if round % 1000 == 999 {
			graph_consistent(t, h)
			free_all(context.temp_allocator)
		}
	}
	testing.expect_value(t, src.count(src.ctx), len(live))
	for id in live {
		slot, found := id_map_get(&h.docs, id)
		testing.expectf(t, found && int(slot) < len(h.slot_doc) && h.slot_doc[slot] == id, "document %d maps to slot %d", id, slot)
	}
	graph_consistent(t, h)
	for id in current {
		if id != 0 {
			src.remove(src.ctx, id)
		}
	}
	testing.expect_value(t, src.count(src.ctx), 0)
	testing.expect(t, h.docs.entries == nil)
	free_all(context.temp_allocator)
}

@(test)
multi_vector_source_tables_follow_documents :: proc(t: ^testing.T) {
	field := slots_field()
	src, err := multi_vector_factory(nil, &field, context.allocator)
	testing.expect_value(t, err, Error.None)
	defer src.destroy(src.ctx)
	m := (^Multi_Vector_Source)(src.ctx)
	h := (^Hnsw_Source)(m.source.ctx)
	r := Rng{0x4190}
	docs := [?]u32{1, 1, 1, 2, 2, 1500}
	for doc in docs {
		testing.expect_value(t, src.add(src.ctx, doc, random_blob(&r, .F32, 4, false)), Error.None)
	}
	testing.expect_value(t, src.add(src.ctx, 0, random_blob(&r, .F32, 4, false)), Error.Vector_Source)
	testing.expect_value(t, src.count(src.ctx), 6)
	testing.expect_value(t, m.heads.count, 3)
	testing.expect_value(t, h.docs.count, 6)
	head, found := id_map_get(&m.heads, 1)
	testing.expect(t, found && head == 3)
	chain: [dynamic]u32
	defer delete(chain)
	for id := head; id != 0; {
		entry, _ := id_map_get(&m.entries, id)
		testing.expect_value(t, entry.doc, 1)
		append(&chain, id)
		id = entry.previous
	}
	testing.expect(t, len(chain) == 3 && chain[0] == 3 && chain[1] == 2 && chain[2] == 1)
	q := Vector_Query{blob = random_blob(&r, .F32, 4, false), k = 10, accepted = -1}
	hits := make([dynamic]Vector_Hit, context.temp_allocator)
	testing.expect_value(t, src.nearest(src.ctx, &q, &hits), Error.None)
	testing.expect_value(t, len(hits), 3)
	src.remove(src.ctx, 1)
	src.remove(src.ctx, 7)
	testing.expect_value(t, src.count(src.ctx), 3)
	testing.expect_value(t, m.heads.count, 2)
	for id in u32(1) ..= 3 {
		_, found = id_map_get(&m.entries, id)
		testing.expect(t, !found)
	}
	map_consistent(t, &m.entries)
	map_consistent(t, &m.heads)
	src.remove(src.ctx, 2)
	src.remove(src.ctx, 1500)
	testing.expect_value(t, src.count(src.ctx), 0)
	testing.expect(t, m.entries.entries == nil && m.heads.entries == nil && h.docs.entries == nil)
	free_all(context.temp_allocator)
}

@(test)
vector_sources_survive_allocation_failure :: proc(t: ^testing.T) {
	for multi in ([?]bool{false, true}) {
		for limit in 0 ..< 48 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			lim := Limited{parent = mem.tracking_allocator(&track), left = max(int)}
			allocator := runtime.Allocator{limited_proc, &lim}
			field := slots_field()
			src: Vector_Source
			err: Error
			if multi {
				src, err = multi_vector_factory(nil, &field, allocator)
			} else {
				src, err = hnsw_source_make(&field, allocator)
			}
			testing.expect_value(t, err, Error.None)
			h := (^Hnsw_Source)((^Multi_Vector_Source)(src.ctx).source.ctx if multi else src.ctx)
			r := Rng{u64(limit) + 1}
			n := 0
			for n < 20 || len(h.slot_doc) < cap(h.slot_doc) {
				n += 1
				testing.expect_value(t, src.add(src.ctx, u32(n), random_blob(&r, .F32, 4, false)), Error.None)
			}
			lim.left = limit
			fresh := u32(5000 + limit)
			added := src.add(src.ctx, fresh, random_blob(&r, .F32, 4, false))
			lim.left = max(int)
			if added == .None {
				testing.expect_value(t, src.count(src.ctx), n + 1)
				src.remove(src.ctx, fresh)
			} else {
				testing.expectf(t, added == .Out_Of_Memory || added == .Vector_Source, "limit %d multi %v: %v", limit, multi, added)
			}
			testing.expect_value(t, src.count(src.ctx), n)
			testing.expect(t, len(h.slot_doc) == len(h.slot_arena))
			graph_consistent(t, h)
			if multi {
				m := (^Multi_Vector_Source)(src.ctx)
				map_consistent(t, &m.entries)
				map_consistent(t, &m.heads)
			}
			q := Vector_Query{blob = random_blob(&r, .F32, 4, false), k = 30, accepted = -1}
			hits := make([dynamic]Vector_Hit, context.temp_allocator)
			testing.expect_value(t, src.nearest(src.ctx, &q, &hits), Error.None)
			testing.expect_value(t, len(hits), min(n, 30))
			src.destroy(src.ctx)
			testing.expectf(t, len(track.allocation_map) == 0, "limit %d multi %v leaves %d blocks", limit, multi, len(track.allocation_map))
			mem.tracking_allocator_destroy(&track)
			free_all(context.temp_allocator)
		}
	}
}

@(test)
hnsw_source_keeps_a_vector_whose_removal_failed :: proc(t: ^testing.T) {
	lim := Limited{parent = context.allocator, left = max(int)}
	field := slots_field()
	src, err := hnsw_source_make(&field, runtime.Allocator{limited_proc, &lim})
	testing.expect_value(t, err, Error.None)
	defer src.destroy(src.ctx)
	h := (^Hnsw_Source)(src.ctx)
	r := Rng{0x4191}
	for id in u32(1) ..= 20 {
		testing.expect_value(t, src.add(src.ctx, id, random_blob(&r, .F32, 4, false)), Error.None)
	}
	lim.left = 0
	src.remove(src.ctx, 5)
	lim.left = max(int)
	testing.expect_value(t, src.count(src.ctx), 19)
	testing.expect_value(t, h.stranded, 1)
	if !graph_consistent(t, h) {
		return
	}
	q := Vector_Query{blob = random_blob(&r, .F32, 4, false), k = 30, accepted = -1}
	hits := make([dynamic]Vector_Hit, context.temp_allocator)
	testing.expect_value(t, src.nearest(src.ctx, &q, &hits), Error.None)
	testing.expect_value(t, len(hits), 19)
	for hit in hits {
		testing.expect(t, hit.doc != 5)
	}
	src.remove(src.ctx, 6)
	testing.expect_value(t, h.stranded, 0)
	testing.expect_value(t, src.count(src.ctx), 18)
	graph_consistent(t, h)
	free_all(context.temp_allocator)
}
