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

flat_emit :: proc(hits: []flatindex.Hit, out: ^[dynamic]Vector_Hit) -> Error {
	for h in hits {
		if _, e := append(out, Vector_Hit{doc = h.id, distance = h.dist}); e != nil {
			return .Out_Of_Memory
		}
	}
	return .None
}
