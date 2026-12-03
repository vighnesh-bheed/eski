package main

import "base:runtime"
import "base:intrinsics"
import "hll"
import "core:math"
import "core:slice"
import "core:strings"
import fi "ftindex"

FT_Reducer_Kind :: enum u8 {
	Unknown           = 0,
	Count             = 1,
	Sum               = 2,
	Avg               = 3,
	Min               = 4,
	Max               = 5,
	Count_Distinct    = 6,
	Count_Distinctish = 7,
	To_List           = 8,
	First_Value       = 9,
	Stddev            = 10,
	Quantile          = 11,
	Random_Sample     = 12,
	Collect           = 13,
}

FT_Reducer_Parse_Proc :: #type proc(r: ^FT_Reducer, params: [][]u8) -> string

FT_Reducer_Row_Proc :: #type proc(r: ^FT_Reducer, state: ^FT_Reduction, row: ^FT_Row, value: FT_Value)

FT_Reducer_Value_Proc :: #type proc(r: ^FT_Reducer, state: ^FT_Reduction, value: FT_Value)

FT_Reducer_Finish_Proc :: #type proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value

FT_Reducer_Descriptor :: struct {
	name:      string,
	id:        FT_Reducer_Kind,
	property:  bool,
	nests:     bool,
	order_use: FT_Property_Use,
	parse:     FT_Reducer_Parse_Proc,
	row:       FT_Reducer_Row_Proc,
	value:     FT_Reducer_Value_Proc,
	finish:    FT_Reducer_Finish_Proc,
}

@(private = "file")
ft_reducer_builtin := [13]FT_Reducer_Descriptor {
	{name = "COUNT", id = .Count, order_use = .Sort, parse = ft_count_parse, row = ft_count_row, finish = ft_count_finish},
	{name = "SUM", id = .Sum, property = true, order_use = .Sort, value = ft_sum_value, finish = ft_sum_finish},
	{name = "AVG", id = .Avg, property = true, order_use = .Sort, value = ft_sum_value, finish = ft_avg_finish},
	{name = "MIN", id = .Min, property = true, order_use = .Sort, value = ft_min_value, finish = ft_min_finish},
	{name = "MAX", id = .Max, property = true, order_use = .Sort, value = ft_max_value, finish = ft_max_finish},
	{name = "COUNT_DISTINCT", id = .Count_Distinct, property = true, order_use = .Sort, value = ft_distinct_value, finish = ft_distinct_finish},
	{name = "COUNT_DISTINCTISH", id = .Count_Distinctish, property = true, order_use = .Sort, value = ft_distinctish_value, finish = ft_distinctish_finish},
	{name = "TOLIST", id = .To_List, property = true, order_use = .Sort, value = ft_tolist_value, finish = ft_values_finish},
	{name = "FIRST_VALUE", id = .First_Value, property = true, order_use = .Reducer, parse = ft_first_value_parse, row = ft_first_value_row, finish = ft_first_value_finish},
	{name = "STDDEV", id = .Stddev, property = true, order_use = .Sort, value = ft_stddev_value, finish = ft_stddev_finish},
	{name = "QUANTILE", id = .Quantile, property = true, order_use = .Sort, parse = ft_quantile_parse, value = ft_quantile_value, finish = ft_quantile_finish},
	{name = "RANDOM_SAMPLE", id = .Random_Sample, property = true, order_use = .Sort, parse = ft_random_sample_parse, value = ft_random_sample_value, finish = ft_values_finish},
	{name = "COLLECT", id = .Collect, nests = true, order_use = .Sort, parse = ft_collect_parse, row = ft_collect_row, finish = ft_collect_reduce_finish},
}

FT_REDUCERS_EXTRA :: 8

@(private = "file")
ft_reducer_extra: [FT_REDUCERS_EXTRA]FT_Reducer_Descriptor

@(private = "file")
ft_reducer_extra_count: int

ft_reducer_named :: proc "contextless" (upper: string) -> ^FT_Reducer_Descriptor {
	for &d in ft_reducer_builtin {
		if upper == d.name {
			return &d
		}
	}
	for &d in ft_reducer_extra[:ft_reducer_extra_count] {
		if upper == d.name {
			return &d
		}
	}
	return nil
}

ft_reducer_descriptor :: proc "contextless" (id: FT_Reducer_Kind) -> ^FT_Reducer_Descriptor {
	for &d in ft_reducer_builtin {
		if d.id == id {
			return &d
		}
	}
	for &d in ft_reducer_extra[:ft_reducer_extra_count] {
		if d.id == id {
			return &d
		}
	}
	return nil
}

ft_reducer_register :: proc "contextless" (d: FT_Reducer_Descriptor) -> bool {
	if d.name == "" || d.id == .Unknown || d.finish == nil || (d.row == nil && d.value == nil) || (!d.property && d.row == nil) ||
	   ft_reducer_extra_count == FT_REDUCERS_EXTRA || ft_reducer_descriptor(d.id) != nil || ft_reducer_named(d.name) != nil {
		return false
	}
	ft_reducer_extra[ft_reducer_extra_count] = d
	ft_reducer_extra_count += 1
	return true
}

ft_reducer_unregister :: proc "contextless" (id: FT_Reducer_Kind) -> bool {
	for i in 0 ..< ft_reducer_extra_count {
		if ft_reducer_extra[i].id == id {
			copy(ft_reducer_extra[i:ft_reducer_extra_count], ft_reducer_extra[i + 1:ft_reducer_extra_count])
			ft_reducer_extra_count -= 1
			ft_reducer_extra[ft_reducer_extra_count] = {}
			return true
		}
	}
	return false
}

FT_Reducer :: struct {
	kind: FT_Reducer_Kind,
	descriptor: ^FT_Reducer_Descriptor,
	name: string,
	property: string,
	order: []FT_Order,
	fraction: f64,
	size: int,
	fields: []string,
	all, unique: bool,
	offset, count: int,
	scratch: [dynamic]u8,
}

FT_Object :: distinct []FT_Cell

ft_reducer_parse :: proc(args: [][]u8, at: ^int) -> (FT_Reducer, string) {
	if at^ == len(args) {
		return {}, ft_argument_error("REDUCE", SEARCH_MISSING_ARGUMENT)
	}
	original := ft_token(args[at^])
	name := strings.to_upper(original, context.temp_allocator)
	at^ += 1
	r: FT_Reducer
	r.descriptor = ft_reducer_named(name)
	params, err := search_counted_args(args, at, "REDUCE", context.temp_allocator)
	if err != "" {
		return {}, err
	}
	if r.descriptor == nil {
		return {}, ft_error("SEARCH_REDUCER_NOT_FOUND No such reducer: ", original)
	}
	r.kind = r.descriptor.id
	if at^ + 1 < len(args) && eq_nocase(args[at^], "as") {
		r.name = ft_token(args[at^+1])
		at^ += 2
	} else {
		key := make([dynamic]u8, context.temp_allocator)
		append(&key, "__generated_alias")
		append(&key, ..transmute([]u8)strings.to_lower(name, context.temp_allocator))
		for arg, i in params {
			if i != 0 {
				append(&key, ',')
			}
			lower := strings.to_lower(ft_property(ft_token(arg)), context.temp_allocator)
			append(&key, ..transmute([]u8)lower)
		}
		r.name = string(key[:])
	}
	d := r.descriptor
	if d.property {
		if len(params) == 0 {
			return {}, ft_error("SEARCH_PARSE_ARGS Missing arguments for ", name)
		}
		r.property = ft_property(ft_token(params[0]))
	}
	if d.parse != nil {
		if parse_error := d.parse(&r, params); parse_error != "" {
			return {}, parse_error
		}
	}
	return r, ""
}

@(private = "file")
ft_count_parse :: proc(r: ^FT_Reducer, params: [][]u8) -> string {
	if len(params) != 0 {
		return "SEARCH_ATTR_BAD Count accepts 0 values only"
	}
	return ""
}

@(private = "file")
ft_first_value_parse :: proc(r: ^FT_Reducer, params: [][]u8) -> string {
	if len(params) == 1 {
		return ""
	}
	if !eq_nocase(params[1], "by") {
		return ft_error("SEARCH_ARG_UNRECOGNIZED Unknown argument `", ft_token(params[1]), "` at position 1 for FIRST_VALUE")
	}
	if len(params) < 3 {
		return "SEARCH_PARSE_ARGS Missing arguments for FIRST_VALUE"
	}
	field := FT_Order{name = ft_property(ft_token(params[2]))}
	if len(params) >= 4 {
		field.desc = eq_nocase(params[3], "desc")
		if !field.desc && !eq_nocase(params[3], "asc") {
			return ft_error("SEARCH_ARG_UNRECOGNIZED Unknown argument `", ft_token(params[3]), "` at position 3 for FIRST_VALUE")
		}
	}
	r.order = make([]FT_Order, 1, context.temp_allocator)
	r.order[0] = field
	return ""
}

@(private = "file")
ft_quantile_parse :: proc(r: ^FT_Reducer, params: [][]u8) -> string {
	if len(params) < 2 {
		return "SEARCH_PARSE_ARGS Missing arguments for QUANTILE"
	}
	value, ok := fi.number_parse(ft_token(params[1]))
	if !ok || !(value >= 0 && value <= 1) {
		return "SEARCH_PARSE_ARGS Percentage must be between 0.0 and 1.0"
	}
	r.fraction = value
	return ""
}

@(private = "file")
ft_random_sample_parse :: proc(r: ^FT_Reducer, params: [][]u8) -> string {
	if len(params) < 2 {
		return "SEARCH_PARSE_ARGS Missing arguments for RANDOM_SAMPLE"
	}
	value, ok := search_number(params[1])
	if !ok || value <= 0 || value > FT_AGGREGATE_LIMIT {
		return "SEARCH_PARSE_ARGS Invalid RANDOM_SAMPLE size"
	}
	r.size = int(value)
	return ""
}

ft_collect_parse :: proc(r: ^FT_Reducer, args: [][]u8) -> string {
	if len(args) < 2 || !eq_nocase(args[0], "fields") {
		return "SEARCH_PARSE_ARGS COLLECT requires FIELDS"
	}
	r.count = FT_AGGREGATE_LIMIT
	at := 1
	if ft_token(args[at]) == "*" {
		r.all = true
		at += 1
	} else {
		fields, err := search_counted_args(args, &at, "FIELDS", context.temp_allocator)
		if err != "" {
			return err
		}
		r.all = len(fields) == 1 && ft_token(fields[0]) == "*"
		if !r.all {
			r.fields = make([]string, len(fields), context.temp_allocator)
			for field, i in fields {
				r.fields[i] = ft_property(ft_token(field))
			}
		}
	}
	for at < len(args) {
		token := args[at]
		at += 1
		switch {
		case eq_nocase(token, "distinct"):
			r.unique = true
		case eq_nocase(token, "sortby"):
			tokens, err := search_counted_args(args, &at, "SORTBY", context.temp_allocator)
			if err != "" {
				return err
			}
			if r.order, err = ft_sort_fields(tokens); err != "" {
				return err
			}
		case eq_nocase(token, "limit"):
			offset, count, err := ft_aggregate_limit(args[at:], false)
			if err != "" {
				return err
			}
			r.offset, r.count = offset, count
			at += 2
		case:
			return ft_unknown_argument(args, at - 1, "COLLECT")
		}
	}
	return ""
}

ft_group_value_key :: proc(buf: ^[dynamic]u8, val: FT_Value) {
	switch v in val {
	case i64:
		bits := transmute([8]u8)v
		append(buf, 5)
		append(buf, ..bits[:])
		return
	case FT_Json_Double:
		ft_group_value_key(buf, f64(v))
		return
	case f64:
		x := v
		if x == 0 { x = 0 }
		if math.is_nan(x) { x = math.nan_f64() }
		bits := transmute([8]u8)x
		append(buf, 1)
		append(buf, ..bits[:])
		return
	case string:
		n := transmute([8]u8)u64(len(v))
		append(buf, 2)
		append(buf, ..n[:])
		append(buf, ..transmute([]u8)v)
		return
	case []FT_Value:
		n := transmute([8]u8)u64(len(v))
		append(buf, 3)
		append(buf, ..n[:])
		for item in v {
			ft_group_value_key(buf, item)
		}
		return
	case FT_Object:
		n := transmute([8]u8)u64(len(v))
		append(buf, 4)
		append(buf, ..n[:])
		for field in v {
			ft_group_value_key(buf, field.name)
			ft_group_value_key(buf, field.value)
		}
		return
	}
	append(buf, 0)
}

FT_NUMBER_SET_EMPTY :: max(u64)

FT_NUMBER_SET_FIRST :: 16

FT_Number_Set :: struct {
	slots:  []u64,
	used:   int,
	closed: bool,
}

ft_number_set_place :: #force_inline proc "contextless" (slots: []u64, bits: u64) -> int #no_bounds_check {
	mask := len(slots) - 1
	at := int((bits * 0x9e3779b97f4a7c15) >> 32) & mask
	for _ in 0 ..< len(slots) {
		if slots[at] == FT_NUMBER_SET_EMPTY || slots[at] == bits {
			return at
		}
		at = (at + 1) & mask
	}
	return -1
}

ft_number_set_add :: proc(set: ^FT_Number_Set, bits: u64) -> (added, good: bool) {
	if !set.closed && 2 * (set.used + 1) > len(set.slots) {
		grown, failed := make([]u64, max(FT_NUMBER_SET_FIRST, 2 * len(set.slots)), context.temp_allocator)
		if failed != nil || len(grown) == 0 {
			set.closed = true
		} else {
			for &slot in grown {
				slot = FT_NUMBER_SET_EMPTY
			}
			for held in set.slots {
				if held != FT_NUMBER_SET_EMPTY {
					grown[ft_number_set_place(grown, held)] = held
				}
			}
			set.slots = grown
		}
	}
	at := ft_number_set_place(set.slots, bits)
	if at >= 0 && set.slots[at] == bits {
		return false, true
	}
	if set.closed || at < 0 {
		set.closed = true
		return false, false
	}
	set.slots[at] = bits
	set.used += 1
	return true, true
}

ft_number_key :: #force_inline proc "contextless" (value: FT_Value) -> (bits: u64, numeric: bool) {
	x: f64
	#partial switch v in value {
	case f64:
		x = v
	case FT_Json_Double:
		x = f64(v)
	case:
		return 0, false
	}
	if x == 0 {
		x = 0
	}
	if x != x {
		x = math.nan_f64()
	}
	bits = transmute(u64)x
	return bits, bits != FT_NUMBER_SET_EMPTY
}

FT_Reduction :: struct {
	count: int,
	sum, mean, m2: f64,
	value, sort: FT_Value,
	seen: map[string]bool,
	numbers: FT_Number_Set,
	values: [dynamic]FT_Value,
	samples: [dynamic]f64,
	collect: [dynamic]FT_Row,
	random: u64,
	approx: ^[1024]u8,
}

ft_reduce_add :: proc(r: ^FT_Reducer, state: ^FT_Reduction, row: ^FT_Row) {
	d := r.descriptor
	if d == nil {
		return
	}
	if !d.property {
		d.row(r, state, row, nil)
		return
	}
	value, _ := ft_cell_get(row.cells[:], r.property)
	if value == nil {
		return
	}
	if d.row != nil {
		d.row(r, state, row, value)
		return
	}
	if values, array := value.([]FT_Value); array {
		for item in values {
			if item != nil { d.value(r, state, item) }
		}
	} else {
		d.value(r, state, value)
	}
}

ft_reduce_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	if r.descriptor == nil {
		return nil
	}
	return r.descriptor.finish(r, state)
}

@(private = "file")
ft_count_row :: proc(r: ^FT_Reducer, state: ^FT_Reduction, row: ^FT_Row, value: FT_Value) {
	state.count += 1
}

@(private = "file")
ft_collect_row :: proc(r: ^FT_Reducer, state: ^FT_Reduction, row: ^FT_Row, value: FT_Value) {
	if state.collect == nil {
		state.collect = make([dynamic]FT_Row, context.temp_allocator)
	}
	append(&state.collect, row^)
}

@(private = "file")
ft_first_value_row :: proc(r: ^FT_Reducer, state: ^FT_Reduction, row: ^FT_Row, value: FT_Value) {
	best: FT_Value
	better := state.count == 0
	if len(r.order) != 0 {
		best, _ = ft_cell_get(row.cells[:], r.order[0].name)
		if best != nil && state.sort == nil {
			better = true
		} else if best != nil {
			cmp := ft_compare(best, state.sort)
			better = cmp > 0 if r.order[0].desc else cmp < 0
		}
	}
	if better {
		state.value, state.sort = value, best
	}
	state.count += 1
}

@(private = "file")
ft_reduce_key :: proc(r: ^FT_Reducer, value: FT_Value) -> []u8 {
	if cap(r.scratch) == 0 {
		r.scratch = make([dynamic]u8, 0, 64, context.temp_allocator)
	}
	clear(&r.scratch)
	ft_group_value_key(&r.scratch, value)
	return r.scratch[:]
}

@(private = "file")
ft_reduce_distinct :: proc(r: ^FT_Reducer, state: ^FT_Reduction, value: FT_Value, keep: bool) {
	if bits, numeric := ft_number_key(value); numeric && !search_order_whole() {
		if added, good := ft_number_set_add(&state.numbers, bits); good {
			if added && keep {
				if state.values == nil {
					state.values = make([dynamic]FT_Value, context.temp_allocator)
				}
				append(&state.values, value)
			}
			return
		}
	}
	if state.seen == nil {
		state.seen = make(map[string]bool, context.temp_allocator)
	}
	key := string(ft_reduce_key(r, value))
	if key not_in state.seen {
		state.seen[strings.clone(key, context.temp_allocator)] = true
		if keep {
			if state.values == nil {
				state.values = make([dynamic]FT_Value, context.temp_allocator)
			}
			append(&state.values, value)
		}
	}
}

@(private = "file")
ft_distinct_value :: proc(r: ^FT_Reducer, state: ^FT_Reduction, value: FT_Value) {
	ft_reduce_distinct(r, state, value, false)
}

@(private = "file")
ft_tolist_value :: proc(r: ^FT_Reducer, state: ^FT_Reduction, value: FT_Value) {
	ft_reduce_distinct(r, state, value, true)
}

@(private = "file")
ft_distinctish_value :: proc(r: ^FT_Reducer, state: ^FT_Reduction, value: FT_Value) {
	if state.approx == nil {
		state.approx = new([1024]u8, context.temp_allocator)
	}
	hash := hll.murmurhash64a(ft_reduce_key(r, value), hll.HLL_HASH_SEED)
	register := int(hash & 1023)
	rank := u8(intrinsics.count_trailing_zeros((hash >> 10) | (u64(1) << 54)) + 1)
	state.approx[register] = max(state.approx[register], rank)
}

@(private = "file")
ft_random_sample_value :: proc(r: ^FT_Reducer, state: ^FT_Reduction, value: FT_Value) {
	state.count += 1
	if state.values == nil {
		state.values = make([dynamic]FT_Value, context.temp_allocator)
		seed: [8]u8
		runtime.rand_bytes(seed[:])
		state.random = transmute(u64)seed | 1
	}
	if len(state.values) < r.size {
		append(&state.values, value)
	} else {
		x := state.random
		x ~= x << 13
		x ~= x >> 7
		x ~= x << 17
		state.random = x
		at := int(x % u64(state.count))
		if at < r.size {
			state.values[at] = value
		}
	}
}

@(private = "file")
ft_reduce_number :: proc(state: ^FT_Reduction, value: FT_Value) -> (f64, bool) {
	n, ok := ft_number(value)
	if !ok || math.is_nan(n) {
		return 0, false
	}
	state.count += 1
	return n, true
}

@(private = "file")
ft_sum_value :: proc(r: ^FT_Reducer, state: ^FT_Reduction, value: FT_Value) {
	if n, ok := ft_reduce_number(state, value); ok {
		state.sum += n
	}
}

@(private = "file")
ft_min_value :: proc(r: ^FT_Reducer, state: ^FT_Reduction, value: FT_Value) {
	if n, ok := ft_reduce_number(state, value); ok {
		if current, live := state.value.(f64); !live || n < current {
			state.value = n
		}
	}
}

@(private = "file")
ft_max_value :: proc(r: ^FT_Reducer, state: ^FT_Reduction, value: FT_Value) {
	if n, ok := ft_reduce_number(state, value); ok {
		if current, live := state.value.(f64); !live || n > current {
			state.value = n
		}
	}
}

@(private = "file")
ft_stddev_value :: proc(r: ^FT_Reducer, state: ^FT_Reduction, value: FT_Value) {
	if n, ok := ft_reduce_number(state, value); ok {
		delta := n - state.mean
		state.mean += delta / f64(state.count)
		state.m2 += delta * (n - state.mean)
	}
}

@(private = "file")
ft_quantile_value :: proc(r: ^FT_Reducer, state: ^FT_Reduction, value: FT_Value) {
	if n, ok := ft_reduce_number(state, value); ok {
		if state.samples == nil {
			state.samples = make([dynamic]f64, context.temp_allocator)
		}
		append(&state.samples, n)
	}
}

@(private = "file")
ft_count_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	return f64(state.count)
}

@(private = "file")
ft_sum_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	return state.sum if state.count != 0 else math.nan_f64()
}

@(private = "file")
ft_avg_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	return (state.sum / f64(state.count)) if state.count != 0 else math.nan_f64()
}

@(private = "file")
ft_min_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	if state.value != nil { return state.value }
	return math.inf_f64(1)
}

@(private = "file")
ft_max_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	if state.value != nil { return state.value }
	return math.inf_f64(-1)
}

@(private = "file")
ft_distinct_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	return f64(len(state.seen) + state.numbers.used)
}

@(private = "file")
ft_distinctish_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	return ft_approx_distinct(state.approx)
}

@(private = "file")
ft_values_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	return state.values[:]
}

@(private = "file")
ft_first_value_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	return state.value
}

@(private = "file")
ft_stddev_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	return math.sqrt(state.m2 / f64(state.count - 1)) if state.count > 1 else f64(0)
}

@(private = "file")
ft_quantile_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	if len(state.samples) == 0 { return math.nan_f64() }
	slice.sort(state.samples[:])
	return state.samples[clamp(int(math.ceil(r.fraction * f64(len(state.samples)))) - 1, 0, len(state.samples)-1)]
}

@(private = "file")
ft_collect_reduce_finish :: proc(r: ^FT_Reducer, state: ^FT_Reduction) -> FT_Value {
	return ft_collect_finish(r, state.collect[:])
}

ft_approx_distinct :: proc(registers: ^[1024]u8) -> f64 {
	if registers == nil {
		return 0
	}
	empty := 0
	sum := 0.0
	for rank in registers^ {
		empty += int(rank == 0)
		sum += 1.0 / f64(u64(1) << rank)
	}
	m := f64(len(registers^))
	estimate := (0.7213 / (1 + 1.079 / m)) * m * m / sum
	if estimate <= 2.5 * m && empty > 0 {
		estimate = m * math.ln(m / f64(empty))
	}
	return math.round(estimate)
}
