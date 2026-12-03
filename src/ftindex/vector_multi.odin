package ftindex

import "base:runtime"

MULTI_VECTOR_IDS_SHARE :: 4

Multi_Vector_Source :: struct {
	source: Vector_Source,
	documents: map[u32]u32,
	heads: map[u32]u32,
	previous: map[u32]u32,
	last: u32,
	allocator: runtime.Allocator,
}

multi_vector_add :: proc(ctx: rawptr, doc: u32, blob: []u8) -> Error {
	m := cast(^Multi_Vector_Source)ctx
	if m.last == max(u32) {
		return .Ids_Exhausted
	}
	id := m.last + 1
	if err := m.source.add(m.source.ctx, id, blob); err != .None {
		return err
	}
	m.last = id
	m.documents[id] = doc
	m.previous[id] = m.heads[doc]
	m.heads[doc] = id
	return .None
}

multi_vector_remove :: proc(ctx: rawptr, doc: u32) {
	m := cast(^Multi_Vector_Source)ctx
	for id := m.heads[doc]; id != 0; {
		previous := m.previous[id]
		m.source.remove(m.source.ctx, id)
		delete_key(&m.documents, id)
		delete_key(&m.previous, id)
		id = previous
	}
	delete_key(&m.heads, doc)
	if len(m.documents) * 4 < cap(m.documents) {
		shrink(&m.documents)
		shrink(&m.previous)
	}
	if len(m.heads) * 4 < cap(m.heads) {
		shrink(&m.heads)
	}
}

multi_vector_count :: proc(ctx: rawptr) -> int {
	m := cast(^Multi_Vector_Source)ctx
	return len(m.documents)
}

multi_vector_destroy :: proc(ctx: rawptr) {
	m := cast(^Multi_Vector_Source)ctx
	m.source.destroy(m.source.ctx)
	delete(m.documents)
	delete(m.heads)
	delete(m.previous)
	free(m, m.allocator)
}

Multi_Vector_Filter :: struct {
	source: ^Multi_Vector_Source,
	query: ^Vector_Query,
}

multi_vector_accept :: proc(ctx: rawptr, id: u32) -> bool {
	filter := cast(^Multi_Vector_Filter)ctx
	return filter.query.accept(filter.query.accept_ctx, filter.source.documents[id])
}

multi_vector_document_hits :: proc(m: ^Multi_Vector_Source, hits: []Vector_Hit, out: ^[dynamic]Vector_Hit, limit: int) -> Error {
	start := len(out)
	seen := make(map[u32]bool, context.temp_allocator)
	for hit in hits {
		id := m.documents[hit.doc]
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
