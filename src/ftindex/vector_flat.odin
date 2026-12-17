package ftindex

import "base:runtime"
import "../flatindex"

Flat_Source :: struct {
	index:     flatindex.Index,
	allocator: runtime.Allocator,
}

flat_error :: proc "contextless" (e: flatindex.Error) -> Error {
	#partial switch e {
	case .None, .Not_Found:
		return .None
	case .Out_Of_Memory:
		return .Out_Of_Memory
	case .Blob_Size:
		return .Blob_Size
	}
	return .Vector_Source
}

flat_source_make :: proc(field: ^Field, allocator: runtime.Allocator) -> (Vector_Source, Error) {
	f, ne := new(Flat_Source, allocator)
	if ne != nil {
		return {}, .Out_Of_Memory
	}
	f.allocator = allocator
	v := field.vector
	if flatindex.init(&f.index, flatindex.spec_default(v.elem, v.metric, v.dim), allocator) != .None {
		free(f, allocator)
		return {}, .Invalid_Definition
	}
	return Vector_Source {
			ctx = f,
			add = flat_source_add,
			remove = flat_source_remove,
			count = flat_source_count,
			nearest = flat_source_nearest,
			within = flat_source_within,
			destroy = proc(ctx: rawptr) {
				f := (^Flat_Source)(ctx)
				a := f.allocator
				flatindex.destroy(&f.index)
				free(f, a)
			},
		},
		.None
}

flat_source_add :: proc(ctx: rawptr, id: u32, blob: []u8) -> Error {
	f := (^Flat_Source)(ctx)
	_, e := flatindex.add(&f.index, id, blob)
	return flat_error(e)
}

flat_source_remove :: proc(ctx: rawptr, id: u32) {
	f := (^Flat_Source)(ctx)
	flatindex.remove(&f.index, id)
}

flat_source_count :: proc(ctx: rawptr) -> int {
	return flatindex.count(&(^Flat_Source)(ctx).index)
}

flat_filter :: proc(q: ^Vector_Query) -> flatindex.Filter {
	vector_query_plan(q)
	f: flatindex.Filter
	if q.restricted {
		f = flatindex.filter_ids(q.ids, q.accept, q.accept_ctx)
	} else if q.accept != nil {
		f = flatindex.filter_accept(q.accept, q.accept_ctx)
	}
	f.stop, f.stop_ctx = q.stop, q.stop_ctx
	return f
}

flat_emit :: proc(hits: []flatindex.Hit, out: ^[dynamic]Vector_Hit) -> Error {
	for h in hits {
		if _, e := append(out, Vector_Hit{doc = h.id, distance = h.dist}); e != nil {
			return .Out_Of_Memory
		}
	}
	return .None
}

flat_source_nearest :: proc(ctx: rawptr, q: ^Vector_Query, out: ^[dynamic]Vector_Hit) -> Error {
	f := (^Flat_Source)(ctx)
	if q.k <= 0 || flatindex.count(&f.index) == 0 {
		return .None
	}
	qy: flatindex.Query
	if e := flatindex.query_for(&qy, &f.index, q.blob, context.temp_allocator); e != .None {
		return flat_error(e)
	}
	defer flatindex.query_destroy(&qy)
	hits := make([dynamic]flatindex.Hit, context.temp_allocator)
	if e := flatindex.knn(&f.index, &qy, q.k, &hits, flat_filter(q)); e != .None {
		return flat_error(e)
	}
	return flat_emit(hits[:], out)
}

flat_source_within :: proc(ctx: rawptr, q: ^Vector_Query, out: ^[dynamic]Vector_Hit) -> Error {
	f := (^Flat_Source)(ctx)
	if flatindex.count(&f.index) == 0 {
		return .None
	}
	qy: flatindex.Query
	if e := flatindex.query_for(&qy, &f.index, q.blob, context.temp_allocator); e != .None {
		return flat_error(e)
	}
	defer flatindex.query_destroy(&qy)
	hits := make([dynamic]flatindex.Hit, context.temp_allocator)
	filter := flat_filter(q)
	filter.eager = q.screened
	if e := flatindex.range_search(&f.index, &qy, q.radius, &hits, filter); e != .None {
		return flat_error(e)
	}
	return flat_emit(hits[:], out)
}
