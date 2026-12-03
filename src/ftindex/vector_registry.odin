package ftindex

import "base:runtime"
import ftq "../ftquery"
import "../vmath"

Vector_Param :: enum u8 {
	Type,
	Dim,
	Distance_Metric,
	Initial_Cap,
	Block_Size,
	M,
	Ef_Construction,
	Ef_Runtime,
	Epsilon,
	Compression,
	Construction_Window_Size,
	Graph_Max_Degree,
	Search_Window_Size,
	Training_Threshold,
	Reduce,
}

VECTOR_PARAM_NAMES := [Vector_Param]string {
	.Type                     = "TYPE",
	.Dim                      = "DIM",
	.Distance_Metric          = "DISTANCE_METRIC",
	.Initial_Cap              = "INITIAL_CAP",
	.Block_Size               = "BLOCK_SIZE",
	.M                        = "M",
	.Ef_Construction          = "EF_CONSTRUCTION",
	.Ef_Runtime               = "EF_RUNTIME",
	.Epsilon                  = "EPSILON",
	.Compression              = "COMPRESSION",
	.Construction_Window_Size = "CONSTRUCTION_WINDOW_SIZE",
	.Graph_Max_Degree         = "GRAPH_MAX_DEGREE",
	.Search_Window_Size       = "SEARCH_WINDOW_SIZE",
	.Training_Threshold       = "TRAINING_THRESHOLD",
	.Reduce                   = "REDUCE",
}

VECTOR_PARAMS_COMMON :: bit_set[Vector_Param]{.Type, .Dim, .Distance_Metric, .Initial_Cap}

VECTOR_PARAMS_REQUIRED := [3]Vector_Param{.Type, .Dim, .Distance_Metric}

VECTOR_ELEMS_SEARCH :: bit_set[vmath.Elem]{.F32, .F64, .F16, .BF16, .Int8, .U8}

VECTOR_METRICS_ALL :: bit_set[vmath.Metric]{.Cosine, .L2, .IP}

Vector_Feature :: enum u8 {
	Ranges,
	Filters,
	Exhaustive,
	Graph,
}

Vector_Report :: struct {
	param: Vector_Param,
	label: string,
}

Vector_Algorithm :: struct {
	name:         string,
	id:           Vector_Method,
	params:       bit_set[Vector_Param],
	elems:        bit_set[vmath.Elem],
	elem_refusal: string,
	metrics:      bit_set[vmath.Metric],
	features:     bit_set[Vector_Feature],
	query_params: bit_set[Vector_Param],
	query:        ftq.Vector_Method,
	described:    []Vector_Report,
	saved:        []Vector_Param,
	refused:      bool,
	make:         Vector_Factory,
}

@(private = "file")
flat_factory :: proc(ctx: rawptr, field: ^Field, allocator: runtime.Allocator) -> (Vector_Source, Error) {
	return flat_source_make(field, allocator)
}

@(private = "file")
hnsw_factory :: proc(ctx: rawptr, field: ^Field, allocator: runtime.Allocator) -> (Vector_Source, Error) {
	return hnsw_source_make(field, allocator)
}

@(private = "file")
vector_builtin := [3]Vector_Algorithm {
	{
		name = "FLAT",
		id = .Flat,
		params = {.Block_Size},
		elems = VECTOR_ELEMS_SEARCH,
		metrics = VECTOR_METRICS_ALL,
		features = {.Ranges, .Filters, .Exhaustive},
		query = .Flat,
		saved = []Vector_Param{.Block_Size},
		make = flat_factory,
	},
	{
		name = "HNSW",
		id = .Hnsw,
		params = {.M, .Ef_Construction, .Ef_Runtime, .Epsilon},
		elems = VECTOR_ELEMS_SEARCH,
		metrics = VECTOR_METRICS_ALL,
		features = {.Ranges, .Filters, .Graph},
		query_params = {.Ef_Runtime, .Epsilon},
		query = .Hnsw,
		described = []Vector_Report{{.M, "M"}, {.Ef_Construction, "ef_construction"}, {.Ef_Runtime, "ef_runtime"}},
		saved = []Vector_Param{.M, .Ef_Construction, .Ef_Runtime, .Epsilon},
		make = hnsw_factory,
	},
	{
		name = "SVS-VAMANA",
		id = .Svs_Vamana,
		params = {.Epsilon, .Compression, .Construction_Window_Size, .Graph_Max_Degree, .Search_Window_Size, .Training_Threshold, .Reduce},
		elems = {.F32, .F16},
		elem_refusal = "SEARCH_PARSE_ARGS Not supported data type is given. Expected: FLOAT16, FLOAT32",
		metrics = VECTOR_METRICS_ALL,
		query = .Svs_Vamana,
		refused = true,
	},
}

VECTOR_ALGORITHMS_EXTRA :: 8

@(private = "file")
vector_extra: [VECTOR_ALGORITHMS_EXTRA]Vector_Algorithm

@(private = "file")
vector_extra_count: int

registry_name_equal :: proc "contextless" (a, b: string) -> bool {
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

vector_algorithm :: proc "contextless" (id: Vector_Method) -> ^Vector_Algorithm {
	for &a in vector_builtin {
		if a.id == id {
			return &a
		}
	}
	for &a in vector_extra[:vector_extra_count] {
		if a.id == id {
			return &a
		}
	}
	return nil
}

vector_algorithm_named :: proc "contextless" (name: string) -> ^Vector_Algorithm {
	for &a in vector_builtin {
		if registry_name_equal(name, a.name) {
			return &a
		}
	}
	for &a in vector_extra[:vector_extra_count] {
		if registry_name_equal(name, a.name) {
			return &a
		}
	}
	return nil
}

vector_algorithm_register :: proc "contextless" (a: Vector_Algorithm) -> bool {
	if a.name == "" || vector_extra_count == VECTOR_ALGORITHMS_EXTRA || vector_algorithm(a.id) != nil || vector_algorithm_named(a.name) != nil {
		return false
	}
	if !a.refused && a.make == nil {
		return false
	}
	vector_extra[vector_extra_count] = a
	vector_extra_count += 1
	return true
}

vector_algorithm_unregister :: proc "contextless" (id: Vector_Method) -> bool {
	for i in 0 ..< vector_extra_count {
		if vector_extra[i].id == id {
			copy(vector_extra[i:vector_extra_count], vector_extra[i + 1:vector_extra_count])
			vector_extra_count -= 1
			vector_extra[vector_extra_count] = {}
			return true
		}
	}
	return false
}

vector_has :: proc "contextless" (v: Vector_Options, feature: Vector_Feature) -> bool {
	a := vector_algorithm(v.method)
	return a != nil && feature in a.features
}

vector_name :: proc "contextless" (v: Vector_Options) -> string {
	a := vector_algorithm(v.method)
	return a.name if a != nil else ""
}

vector_param_value :: proc "contextless" (v: Vector_Options, p: Vector_Param) -> i64 {
	#partial switch p {
	case .Dim:
		return i64(v.dim)
	case .M:
		return i64(v.m)
	case .Ef_Construction:
		return i64(v.ef_construction)
	case .Ef_Runtime:
		return i64(v.ef_runtime)
	}
	return 0
}

vector_query_method :: proc "contextless" (v: Vector_Options) -> ftq.Vector_Method {
	a := vector_algorithm(v.method)
	return a.query if a != nil else .Flat
}

vector_query_accepts :: proc "contextless" (v: Vector_Options, ef_runtime, epsilon: bool) -> bool {
	a := vector_algorithm(v.method)
	if a == nil {
		return !ef_runtime && !epsilon
	}
	return (!ef_runtime || .Ef_Runtime in a.query_params) && (!epsilon || .Epsilon in a.query_params)
}
