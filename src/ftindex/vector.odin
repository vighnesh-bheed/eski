package ftindex

import "../vmath"

Vector_Hit :: struct {
	doc:      u32,
	distance: f64,
}

Vector_Accept :: #type proc(ctx: rawptr, id: u32) -> bool

Hybrid_Policy :: enum u8 {
	Auto,
	Batches,
	Adhoc_Bf,
}

Vector_Stop :: #type proc(ctx: rawptr) -> bool

Vector_Query :: struct {
	blob:       []u8,
	k:          int,
	radius:     f64,
	ef_runtime: int,
	epsilon:    f64,
	policy:     Hybrid_Policy,
	batch_size: int,
	accept:     Vector_Accept,
	accept_ctx: rawptr,
	accepted:   int,
	ids:        []u32,
	restricted: bool,
	planned:    bool,
	screened:   bool,
	stop:       Vector_Stop,
	stop_ctx:   rawptr,
}

Vector_Add_Proc :: #type proc(ctx: rawptr, id: u32, blob: []u8) -> Error

Vector_Remove_Proc :: #type proc(ctx: rawptr, id: u32)

Vector_Count_Proc :: #type proc(ctx: rawptr) -> int

Vector_Search_Proc :: #type proc(ctx: rawptr, q: ^Vector_Query, out: ^[dynamic]Vector_Hit) -> Error

Vector_Destroy_Proc :: #type proc(ctx: rawptr)

Vector_Source :: struct {
	ctx:     rawptr,
	add:     Vector_Add_Proc,
	remove:  Vector_Remove_Proc,
	count:   Vector_Count_Proc,
	nearest: Vector_Search_Proc,
	within:  Vector_Search_Proc,
	destroy: Vector_Destroy_Proc,
}

vector_elem_size :: proc "contextless" (elem: vmath.Elem) -> int {
	return vmath.elem_size(elem)
}
