package main

import "core:strings"
import fi "ftindex"

FT_HYBRID_DIALECT :: 2
FT_HYBRID_DIALECT_ERROR ::"SEARCH_PARSE_ARGS DIALECT is not supported in FT.HYBRID or any of its subqueries. Please check the documentation on search-default-dialect configuration."

FT_Hybrid_Request :: struct {
	query, filter, field, parameter: string,
	text_alias, vector_alias, fused_alias: string,
	has_filter, combine, explain: bool,
	fusion: fi.Fusion_Settings,
	vector: fi.Hybrid_Vector,
	pipeline: FT_Pipeline,
}

ft_hybrid_vector_parse :: proc(args: [][]u8, at: ^int, ranged: bool, out: ^fi.Hybrid_Vector) -> string {
	option := "RANGE" if ranged else "KNN"
	required := "RADIUS" if ranged else "K"
	if at^ == len(args) {
		return "SEARCH_SYNTAX Invalid argument count: expected an unsigned integer"
	}
	n, parsed := search_number(args[at^])
	at^ += 1
	if !parsed || n < 0 {
		return "SEARCH_SYNTAX Invalid argument count: expected an unsigned integer"
	}
	if n == 0 || n % 2 != 0 {
		return ft_error("SEARCH_SYNTAX Invalid argument count: ", ft_int_text(n), " (must be a positive even number for key/value pairs)")
	}
	if n > i64(len(args) - at^) {
		return ft_error("SEARCH_PARSE_ARGS Bad arguments for ", option, ": ", SEARCH_MISSING_ARGUMENT)
	}
	end := at^ + int(n)
	found := false
	out.range = ranged
	for at^ < end {
		token, val := args[at^], args[at^+1]
		at^ += 2
		switch {
		case eq_nocase(token, "radius" if ranged else "k"):
			found = true
			if ranged {
				value, ok := fi.number_parse(ft_token(val))
				if !ok || !(value >= 0) {
					return "SEARCH_SYNTAX Invalid RADIUS value"
				}
				out.radius = value
			} else {
				value, ok := search_number(val)
				if !ok || value <= 0 {
					return "SEARCH_SYNTAX Invalid K value"
				}
				out.k = int(value)
			}
		case ranged && eq_nocase(token, "epsilon"):
			value, ok := fi.number_parse(ft_token(val))
			if !ok || !(value > 0) {
				return "SEARCH_SYNTAX Invalid EPSILON value"
			}
			out.epsilon = value
		case !ranged && eq_nocase(token, "ef_runtime"):
			value, ok := search_number(val)
			if !ok || value <= 0 {
				return "SEARCH_SYNTAX Invalid EF_RUNTIME value"
			}
			out.ef_runtime = int(value)
		case:
			return ft_error("SEARCH_ARG_UNRECOGNIZED Unknown argument `", ft_token(token), "` in ", option)
		}
	}
	if !found {
		return ft_error("SEARCH_PARSE_ARGS Missing required argument ", required)
	}
	return ""
}

ft_hybrid_combine :: proc(args: [][]u8, at: ^int, out: ^FT_Hybrid_Request) -> string {
	if out.combine {
		return "SEARCH_PARSE_ARGS COMBINE: Multiple COMBINE options are not allowed"
	}
	out.combine = true
	if at^ == len(args) {
		return "SEARCH_PARSE_ARGS COMBINE: Expected an argument, but none provided"
	}
	method := fi.fusion_method_named(string(args[at^]))
	at^ += 1
	if method == nil {
		return "SEARCH_PARSE_ARGS COMBINE: Invalid value for argument"
	}
	out.fusion.method = method
	params, err := search_counted_args(args, at, "COMBINE", context.temp_allocator)
	if err != "" {
		return err
	}
	for i := 0; i < len(params); i += 2 {
		name := strings.to_upper(ft_token(params[i]), context.temp_allocator)
		param, known := fi.fusion_param_named(name)
		if !known || !fi.fusion_accepts(&out.fusion, param) {
			return ft_error("SEARCH_PARSE_ARGS ", name, ": Unknown argument")
		}
		if i + 1 == len(params) {
			return ft_error("SEARCH_PARSE_ARGS ", name, ": ", SEARCH_MISSING_ARGUMENT)
		}
		token := params[i+1]
		switch param {
		case .Yield_Score_As:
			out.fused_alias = ft_token(token)
		case .Window:
			value, ok := search_number(token)
			if !ok {
				return ft_error("SEARCH_PARSE_ARGS WINDOW: ", SEARCH_INVALID_ARGUMENT)
			}
			if value < 1 {
				return "SEARCH_PARSE_ARGS WINDOW: Value below minimum"
			}
			out.fusion.window = int(value)
		case .Alpha, .Beta, .Constant:
			value, ok := fi.number_parse(ft_token(token))
			if !ok {
				return ft_error("SEARCH_PARSE_ARGS ", name, ": ", SEARCH_INVALID_ARGUMENT)
			}
			fi.fusion_set(&out.fusion, param, value)
		}
	}
	return fi.fusion_check(&out.fusion)
}
