package ftindex

import "base:runtime"
import "core:slice"

MULTI_VECTOR_IDS_SHARE :: 4

Multi_Vector_Entry :: struct {
	doc:      u32,
	previous: u32,
}

Multi_Vector_Source :: struct {
	source: Vector_Source,
	entries: Id_Map(Multi_Vector_Entry),
	heads: Id_Map(u32),
	last: u32,
	allocator: runtime.Allocator,
}

multi_vector_factory :: proc(ctx: rawptr, field: ^Field, allocator: runtime.Allocator) -> (Vector_Source, Error) {
	source, err := default_factory(nil, field, allocator)
	if err != .None {
		return {}, err
	}
	m, mem_err := new(Multi_Vector_Source, allocator)
	if mem_err != nil {
		source.destroy(source.ctx)
		return {}, .Out_Of_Memory
	}
	m.source, m.allocator = source, allocator
	id_map_init(&m.entries, allocator)
	id_map_init(&m.heads, allocator)
	return {
		ctx = m,
		add = multi_vector_add,
		remove = multi_vector_remove,
		count = multi_vector_count,
		nearest = multi_vector_nearest,
		within = multi_vector_within,
		destroy = multi_vector_destroy,
	}, .None
}

multi_vector_add :: proc(ctx: rawptr, doc: u32, blob: []u8) -> Error {
	m := cast(^Multi_Vector_Source)ctx
	if m.last == max(u32) {
		return .Ids_Exhausted
	}
	id := m.last + 1
	if doc == 0 {
		return .Vector_Source
	}
	if !id_map_reserve(&m.entries) || !id_map_reserve(&m.heads) {
		return .Out_Of_Memory
	}
	if err := m.source.add(m.source.ctx, id, blob); err != .None {
		return err
	}
	m.last = id
	head, _ := id_map_get(&m.heads, doc)
	id_map_set(&m.entries, id, Multi_Vector_Entry{doc, head})
	id_map_set(&m.heads, doc, id)
	return .None
}

multi_vector_remove :: proc(ctx: rawptr, doc: u32) {
	m := cast(^Multi_Vector_Source)ctx
	head, _ := id_map_get(&m.heads, doc)
	for id := head; id != 0; {
		entry, _ := id_map_get(&m.entries, id)
		m.source.remove(m.source.ctx, id)
		id_map_remove(&m.entries, id)
		id = entry.previous
	}
	id_map_remove(&m.heads, doc)
}

multi_vector_count :: proc(ctx: rawptr) -> int {
	m := cast(^Multi_Vector_Source)ctx
	return m.entries.count
}

multi_vector_destroy :: proc(ctx: rawptr) {
	m := cast(^Multi_Vector_Source)ctx
	m.source.destroy(m.source.ctx)
	id_map_destroy(&m.entries)
	id_map_destroy(&m.heads)
	free(m, m.allocator)
}

Multi_Vector_Filter :: struct {
	source: ^Multi_Vector_Source,
	query: ^Vector_Query,
}

multi_vector_accept :: proc(ctx: rawptr, id: u32) -> bool {
	filter := cast(^Multi_Vector_Filter)ctx
	entry, _ := id_map_get(&filter.source.entries, id)
	return filter.query.accept(filter.query.accept_ctx, entry.doc)
}

multi_vector_narrow :: proc(m: ^Multi_Vector_Source, q: ^Vector_Query, inner: ^Vector_Query, filter: ^Multi_Vector_Filter) {
	vector_query_plan(q)
	inner^ = q^
	inner.ids, inner.restricted = nil, false
	if q.accept == nil {
		return
	}
	inner.accept, inner.accept_ctx, inner.accepted = multi_vector_accept, filter, -1
	if !q.restricted || len(q.ids) * MULTI_VECTOR_IDS_SHARE > m.heads.count {
		return
	}
	ids, err := make([dynamic]u32, 0, len(q.ids), context.temp_allocator)
	if err != nil {
		return
	}
	for doc in q.ids {
		head, _ := id_map_get(&m.heads, doc)
		for id := head; id != 0; {
			if _, e := append(&ids, id); e != nil {
				return
			}
			entry, _ := id_map_get(&m.entries, id)
			id = entry.previous
		}
	}
	slice.sort(ids[:])
	inner.ids, inner.restricted = ids[:], true
}

multi_vector_document_hits :: proc(m: ^Multi_Vector_Source, hits: []Vector_Hit, out: ^[dynamic]Vector_Hit, limit: int) -> Error {
	start := len(out)
	seen := make(map[u32]bool, context.temp_allocator)
	for hit in hits {
		entry, _ := id_map_get(&m.entries, hit.doc)
		id := entry.doc
		if id != 0 && id not_in seen {
			seen[id] = true
			if _, err := append(out, Vector_Hit{id, hit.distance}); err != nil {
				return .Out_Of_Memory
			}
		}
	}
	sort_hits(out[start:])
	resize(out, start + min(len(out) - start, limit))
	return .None
}

multi_vector_nearest :: proc(ctx: rawptr, q: ^Vector_Query, out: ^[dynamic]Vector_Hit) -> Error {
	m := cast(^Multi_Vector_Source)ctx
	want := min(q.k, m.heads.count)
	if q.accept != nil && q.accepted >= 0 {
		want = min(want, q.accepted)
	}
	if want <= 0 {
		return .None
	}
	query: Vector_Query
	filter := Multi_Vector_Filter{m, q}
	multi_vector_narrow(m, q, &query, &filter)
	start := len(out)
	hits := make([dynamic]Vector_Hit, context.temp_allocator)
	for count := want; ; count *= 2 {
		query.k = min(count, m.entries.count)
		clear(&hits)
		if err := m.source.nearest(m.source.ctx, &query, &hits); err != .None {
			return err
		}
		resize(out, start)
		if err := multi_vector_document_hits(m, hits[:], out, want); err != .None {
			return err
		}
		if len(out) - start >= want || len(hits) < query.k || query.k == m.entries.count {
			break
		}
	}
	return .None
}

multi_vector_within :: proc(ctx: rawptr, q: ^Vector_Query, out: ^[dynamic]Vector_Hit) -> Error {
	m := cast(^Multi_Vector_Source)ctx
	query: Vector_Query
	filter := Multi_Vector_Filter{m, q}
	multi_vector_narrow(m, q, &query, &filter)
	hits := make([dynamic]Vector_Hit, context.temp_allocator)
	if err := m.source.within(m.source.ctx, &query, &hits); err != .None {
		return err
	}
	return multi_vector_document_hits(m, hits[:], out, max(int))
}
