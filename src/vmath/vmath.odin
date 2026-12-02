package vmath

Family :: enum u8 {
	Vector_Set,
	Search,
}

Elem :: enum u8 {
	F32,
	Int8,
	Bin,
	F64,
	F16,
	BF16,
	U8,
}

Metric :: enum u8 {
	Cosine,
	L2,
	IP,
}

VSET_ELEMS :: bit_set[Elem]{.F32, .Int8, .Bin}
SEARCH_ELEMS :: bit_set[Elem]{.F32, .F64, .F16, .BF16, .Int8, .U8}

Elem_Descriptor :: struct {
	name:        string,
	search_name: string,
	families:    bit_set[Family],
}

ELEMS := [Elem]Elem_Descriptor {
	.F32  = {name = "f32", search_name = "FLOAT32", families = {.Vector_Set, .Search}},
	.Int8 = {name = "int8", search_name = "INT8", families = {.Vector_Set, .Search}},
	.Bin  = {name = "bin", families = {.Vector_Set}},
	.F64  = {name = "f64", search_name = "FLOAT64", families = {.Search}},
	.F16  = {name = "f16", search_name = "FLOAT16", families = {.Search}},
	.BF16 = {name = "bf16", search_name = "BFLOAT16", families = {.Search}},
	.U8   = {name = "u8", search_name = "UINT8", families = {.Search}},
}

Metric_Descriptor :: struct {
	name:     string,
	families: bit_set[Family],
}

METRICS := [Metric]Metric_Descriptor {
	.Cosine = {name = "COSINE", families = {.Vector_Set, .Search}},
	.L2     = {name = "L2", families = {.Search}},
	.IP     = {name = "IP", families = {.Search}},
}

@(private = "file")
name_fold_equal :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' {
			x += 'a' - 'A'
		}
		if y >= 'A' && y <= 'Z' {
			y += 'a' - 'A'
		}
		if x != y {
			return false
		}
	}
	return true
}

search_elem_named :: proc "contextless" (name: string) -> (Elem, bool) {
	for elem in Elem {
		if .Search in ELEMS[elem].families && name_fold_equal(name, ELEMS[elem].search_name) {
			return elem, true
		}
	}
	return .F32, false
}

search_metric_named :: proc "contextless" (name: string) -> (Metric, bool) {
	for metric in Metric {
		if .Search in METRICS[metric].families && name_fold_equal(name, METRICS[metric].name) {
			return metric, true
		}
	}
	return .Cosine, false
}

DIM_MAX :: 1 << 19
NIL_SLOT :: max(u32)
SLOT_LIMIT :: (1 << 31) - 1
FREE_MARK :: u32(1) << 31
FREE_NIL :: FREE_MARK - 1
Q8_SCALE :: f32(127)
I8_CHUNK :: 1 << 16
F32_WIDE_MIN :: 16
Q8_FUSED_MIN :: 32
BF16_WIDE_MIN :: 32

bin_words :: #force_inline proc "contextless" (dim: int) -> int {
	return (dim + 63) >> 6
}

family_supports :: proc "contextless" (family: Family, elem: Elem, metric: Metric) -> bool {
	if elem < min(Elem) || elem > max(Elem) || metric < min(Metric) || metric > max(Metric) {
		return false
	}
	return family in ELEMS[elem].families && family in METRICS[metric].families
}

elem_size :: proc "contextless" (elem: Elem) -> int {
	switch elem {
	case .F32:
		return size_of(f32)
	case .F64:
		return size_of(f64)
	case .F16, .BF16:
		return size_of(u16)
	case .Int8, .U8:
		return 1
	case .Bin:
		return 0
	}
	return 0
}

elem_vector_bytes :: proc "contextless" (elem: Elem, dim: int) -> int {
	if elem == .Bin {
		return bin_words(dim) * size_of(u64)
	}
	return dim * elem_size(elem)
}

elem_has_range :: #force_inline proc "contextless" (elem: Elem, family := Family.Vector_Set) -> bool {
	return family == .Vector_Set && elem == .Int8
}

search_has_norm :: #force_inline proc "contextless" (elem: Elem, metric: Metric) -> bool {
	return metric == .Cosine && (elem == .Int8 || elem == .U8)
}

elem_scalar_bytes :: proc "contextless" (elem: Elem, family := Family.Vector_Set) -> int {
	return size_of(f32) * (2 if elem_has_range(elem, family) else 1)
}

slot_bytes :: proc "contextless" (elem: Elem, dim: int, family := Family.Vector_Set) -> int {
	return elem_vector_bytes(elem, dim) + elem_scalar_bytes(elem, family)
}

elem_name :: proc "contextless" (elem: Elem) -> string {
	return ELEMS[elem].name if elem >= min(Elem) && elem <= max(Elem) else ""
}

search_type_name :: proc "contextless" (elem: Elem) -> string {
	return ELEMS[elem].search_name if elem >= min(Elem) && elem <= max(Elem) else ""
}

metric_name :: proc "contextless" (metric: Metric) -> string {
	return METRICS[metric].name if metric >= min(Metric) && metric <= max(Metric) else ""
}

dim_valid :: #force_inline proc "contextless" (dim: int) -> bool {
	return dim >= 1 && dim <= DIM_MAX
}

f32_view :: #force_inline proc "contextless" (b: []u8) -> []f32 {
	return ([^]f32)(raw_data(b))[:len(b) / size_of(f32)]
}

f64_view :: #force_inline proc "contextless" (b: []u8) -> []f64 {
	return ([^]f64)(raw_data(b))[:len(b) / size_of(f64)]
}

u16_view :: #force_inline proc "contextless" (b: []u8) -> []u16 {
	return ([^]u16)(raw_data(b))[:len(b) / size_of(u16)]
}

i8_view :: #force_inline proc "contextless" (b: []u8) -> []i8 {
	return ([^]i8)(raw_data(b))[:len(b)]
}

u64_view :: #force_inline proc "contextless" (b: []u8) -> []u64 {
	return ([^]u64)(raw_data(b))[:len(b) / size_of(u64)]
}
