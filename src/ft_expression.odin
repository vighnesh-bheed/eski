package main

import "core:c/libc"
import "core:math"
import "core:strings"
import fi "ftindex"

FT_Json_Double :: distinct f64

FT_Value :: union {
	f64,
	i64,
	FT_Json_Double,
	string,
	[]FT_Value,
	FT_Object,
}

FT_Cell :: struct {
	name: string,
	value: FT_Value,
}

FT_Expr_Kind :: enum {
	Literal,
	Property,
	Call,
	Not, Positive, Negative,
	Or, And,
	Equal, Unequal, Less, Greater, At_Most, At_Least,
	Add, Subtract, Multiply, Divide, Modulo, Power,
}

FT_Expr :: struct {
	kind: FT_Expr_Kind,
	name: string,
	value: FT_Value,
	args: []^FT_Expr,
	depth: int,
}

FT_Expr_Parser :: struct {
	input: string,
	at: int,
	error: string,
	last: int,
	value: string,
}

FT_EXPR_DEPTH :: 128

FT_Expr_Function :: enum {
	Unknown,
	Exists, Case,
	Log, Abs, Ceil, Floor, Log2, Exp, Sqrt,
	Upper, Lower, Starts_With, Contains, Strlen, Substr, Format, Split, Geo_Distance, Matched_Terms,
	Timefmt, Parsetime, Day, Hour, Minute, Month, Day_Of_Week, Day_Of_Month, Day_Of_Year, Year, Month_Of_Year,
}

FT_EXPR_FUNCTIONS := #partial [FT_Expr_Function]struct{name: string, min, max: int}{
	.Exists = {"exists", 1, 1},
	.Case = {"case", 3, 3},
	.Log = {"log", 1, 1},
	.Abs = {"abs", 1, 1},
	.Ceil = {"ceil", 1, 1},
	.Floor = {"floor", 1, 1},
	.Log2 = {"log2", 1, 1},
	.Exp = {"exp", 1, 1},
	.Sqrt = {"sqrt", 1, 1},
	.Upper = {"upper", 1, 1},
	.Lower = {"lower", 1, 1},
	.Starts_With = {"startswith", 2, 2},
	.Contains = {"contains", 2, 2},
	.Strlen = {"strlen", 1, 1},
	.Substr = {"substr", 3, 3},
	.Format = {"format", 1, max(int)},
	.Split = {"split", 1, 3},
	.Timefmt = {"timefmt", 1, 2},
	.Parsetime = {"parsetime", 2, 2},
	.Geo_Distance = {"geodistance", 2, 4},
	.Matched_Terms = {"matched_terms", 0, 1},
	.Day = {"day", 1, 1},
	.Hour = {"hour", 1, 1},
	.Minute = {"minute", 1, 1},
	.Month = {"month", 1, 1},
	.Day_Of_Week = {"dayofweek", 1, 1},
	.Day_Of_Month = {"dayofmonth", 1, 1},
	.Day_Of_Year = {"dayofyear", 1, 1},
	.Year = {"year", 1, 1},
	.Month_Of_Year = {"monthofyear", 1, 1},
}

ft_expr_parse :: proc(query: string) -> (^FT_Expr, string) {
	parser := FT_Expr_Parser{input = query}
	node := ft_expr_read(&parser, 1, 0)
	ft_expr_space(&parser)
	if node == nil || parser.at != len(query) {
		ft_expr_syntax(&parser)
	}
	return node, parser.error
}

ft_expr_space :: proc(p: ^FT_Expr_Parser) {
	for p.at < len(p.input) {
		c := p.input[p.at]
		if c != ' ' && (c < '\t' || c > '\r') {
			break
		}
		p.at += 1
	}
}

ft_expr_syntax :: proc(p: ^FT_Expr_Parser) {
	if p.error != "" {
		return
	}
	at := p.at
	for at < len(p.input) && (p.input[at] == ' ' || (p.input[at] >= '\t' && p.input[at] <= '\r')) {
		at += 1
	}
	offset, near := p.last, p.value
	if at < len(p.input) {
		offset = at
		if text, found := ft_expr_value_token(p.input, at); found {
			near = text
		}
	}
	p.error = ft_error("SEARCH_EXPR Syntax error at offset ", ft_int_text(i64(offset)), " near '", near, "'")
}

ft_expr_value_token :: proc(input: string, at: int) -> (string, bool) {
	ch := input[at]
	end := at + 1
	switch {
	case ch == '@':
		for end < len(input) && (ft_expr_word(input[end]) || input[end] == '.') {
			end += 1
		}
		return input[at+1:end], end > at + 1
	case ch == '\'' || ch == '"':
		for end < len(input) {
			if input[end] == '\\' {
				end += 2
				continue
			}
			if input[end] == ch {
				return input[at:end+1], true
			}
			end += 1
		}
		return "", false
	case ft_expr_digit(ch) || ch == '.' || ((ch == '+' || ch == '-') && end < len(input) && (ft_expr_digit(input[end]) || input[end] == '.')):
		for end < len(input) && (ft_expr_digit(input[end]) || input[end] == '.') {
			end += 1
		}
		return input[at:end], true
	case ft_expr_word(ch):
		for end < len(input) && ft_expr_word(input[end]) {
			end += 1
		}
		return input[at:end], true
	}
	return "", false
}

ft_expr_node :: proc(p: ^FT_Expr_Parser, value: FT_Expr) -> ^FT_Expr {
	depth := 1
	for child in value.args {
		if child == nil {
			return nil
		}
		depth = max(depth, child.depth + 1)
	}
	if depth > FT_EXPR_DEPTH {
		p.error = "SEARCH_EXPR Expression nesting limit exceeded"
		return nil
	}
	out := new(FT_Expr, context.temp_allocator)
	out^ = value
	out.depth = depth
	return out
}

ft_expr_children :: proc(items: ..^FT_Expr) -> []^FT_Expr {
	out := make([]^FT_Expr, len(items), context.temp_allocator)
	copy(out, items)
	return out
}

ft_expr_read :: proc(p: ^FT_Expr_Parser, precedence, level: int) -> ^FT_Expr {
	if level >= FT_EXPR_DEPTH {
		p.error = "SEARCH_EXPR Expression nesting limit exceeded"
		return nil
	}
	left := ft_expr_atom(p, level)
	for left != nil {
		ft_expr_space(p)
		kind, power, size := ft_expr_operator(p.input[p.at:])
		if power < precedence {
			break
		}
		p.last = p.at
		p.at += size
		right := ft_expr_read(p, power + int(kind != .Power), level + 1)
		left = ft_expr_node(p, FT_Expr{kind = kind, args = ft_expr_children(left, right)})
	}
	return left
}

ft_expr_operator :: proc "contextless" (input: string) -> (FT_Expr_Kind, int, int) {
	if len(input) >= 2 {
		switch input[:2] {
		case "||": return .Or, 1, 2
		case "&&": return .And, 2, 2
		case "==": return .Equal, 3, 2
		case "!=": return .Unequal, 3, 2
		case "<=": return .At_Most, 4, 2
		case ">=": return .At_Least, 4, 2
		}
	}
	if len(input) == 0 {
		return {}, 0, 0
	}
	if len(input) > 1 && (input[0] == '+' || input[0] == '-') && (ft_expr_digit(input[1]) || input[1] == '.') {
		return {}, 0, 0
	}
	switch input[0] {
	case '<': return .Less, 4, 1
	case '>': return .Greater, 4, 1
	case '+': return .Add, 5, 1
	case '-': return .Subtract, 5, 1
	case '*': return .Multiply, 6, 1
	case '/': return .Divide, 6, 1
	case '%': return .Modulo, 6, 1
	case '^': return .Power, 7, 1
	}
	return {}, 0, 0
}

ft_expr_digit :: proc "contextless" (ch: u8) -> bool {
	return ch >= '0' && ch <= '9'
}

ft_expr_word :: proc "contextless" (ch: u8) -> bool {
	return ft_expr_digit(ch) || (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || ch == '_' || ch >= 128
}

ft_expr_atom :: proc(p: ^FT_Expr_Parser, level: int) -> ^FT_Expr {
	ft_expr_space(p)
	if p.at == len(p.input) {
		ft_expr_syntax(p)
		return nil
	}
	ch := p.input[p.at]
	switch ch {
	case '(':
		p.last = p.at
		p.at += 1
		value := ft_expr_read(p, 1, level + 1)
		ft_expr_space(p)
		if p.at == len(p.input) || p.input[p.at] != ')' {
			ft_expr_syntax(p)
			return nil
		}
		p.last = p.at
		p.at += 1
		return value
	case '!', '+', '-':
		p.last = p.at
		p.at += 1
		kind := FT_Expr_Kind.Not
		if ch == '+' { kind = .Positive }
		if ch == '-' { kind = .Negative }
		value := ft_expr_read(p, 8, level + 1)
		return ft_expr_node(p, FT_Expr{kind = kind, args = ft_expr_children(value)})
	case '\'', '"':
		return ft_expr_string(p)
	case '@':
		p.at += 1
		first := p.at
		for p.at < len(p.input) && (ft_expr_word(p.input[p.at]) || p.input[p.at] == '.') {
			p.at += 1
		}
		if p.at == first {
			p.at = first - 1
			ft_expr_syntax(p)
			return nil
		}
		p.last, p.value = first - 1, p.input[first:p.at]
		return ft_expr_node(p, FT_Expr{kind = .Property, name = p.input[first:p.at]})
	}
	if ft_expr_digit(ch) || ch == '.' {
		first := p.at
		for p.at < len(p.input) && (ft_expr_digit(p.input[p.at]) || p.input[p.at] == '.') {
			p.at += 1
		}
		if p.at < len(p.input) && (p.input[p.at] == 'e' || p.input[p.at] == 'E') {
			p.at += 1
			if p.at < len(p.input) && (p.input[p.at] == '+' || p.input[p.at] == '-') {
				p.at += 1
			}
			for p.at < len(p.input) && ft_expr_digit(p.input[p.at]) {
				p.at += 1
			}
		}
		value, ok := fi.number_parse(p.input[first:p.at])
		if ok {
			p.last, p.value = first, p.input[first:p.at]
			return ft_expr_node(p, FT_Expr{value = value})
		}
		p.at = first
	}
	first := p.at
	for p.at < len(p.input) && ft_expr_word(p.input[p.at]) {
		p.at += 1
	}
	if p.at != first {
		name := p.input[first:p.at]
		p.last, p.value = first, name
		ft_expr_space(p)
		if p.at < len(p.input) && p.input[p.at] == '(' {
			return ft_expr_call(p, name, level)
		}
		switch name {
		case "inf", "INF":
			return ft_expr_node(p, FT_Expr{value = math.inf_f64(1)})
		case "NULL", "null":
			return ft_expr_node(p, FT_Expr{})
		}
		p.at = first
	}
	ft_expr_syntax(p)
	return nil
}

ft_expr_string :: proc(p: ^FT_Expr_Parser) -> ^FT_Expr {
	first := p.at
	quote := p.input[p.at]
	p.at += 1
	out := make([dynamic]u8, context.temp_allocator)
	for p.at < len(p.input) {
		ch := p.input[p.at]
		p.at += 1
		if ch == quote {
			p.last, p.value = first, p.input[first:p.at]
			return ft_expr_node(p, FT_Expr{value = string(out[:])})
		}
		if ch == '\\' && p.at < len(p.input) {
			ch = p.input[p.at]
			p.at += 1
		}
		append(&out, ch)
	}
	p.at = first
	ft_expr_syntax(p)
	return nil
}

ft_expr_function :: proc "contextless" (name: string) -> FT_Expr_Function {
	for kind in FT_Expr_Function {
		if kind != .Unknown && eq_nocase(transmute([]u8)name, FT_EXPR_FUNCTIONS[kind].name) {
			return kind
		}
	}
	return .Unknown
}

ft_expr_call :: proc(p: ^FT_Expr_Parser, name: string, level: int) -> ^FT_Expr {
	kind := ft_expr_function(name)
	if kind == .Unknown {
		p.error = ft_error("SEARCH_EXPR Unknown function name '", name, "'")
		return nil
	}
	p.last = p.at
	p.at += 1
	ft_expr_space(p)
	args := make([dynamic]^FT_Expr, context.temp_allocator)
	if p.at < len(p.input) && p.input[p.at] != ')' {
		for {
			arg := ft_expr_read(p, 1, level + 1)
			if arg == nil {
				return nil
			}
			append(&args, arg)
			ft_expr_space(p)
			if p.at == len(p.input) || p.input[p.at] != ',' {
				break
			}
			p.last = p.at
			p.at += 1
		}
	}
	if p.at == len(p.input) || p.input[p.at] != ')' {
		ft_expr_syntax(p)
		return nil
	}
	p.last = p.at
	p.at += 1
	function := FT_EXPR_FUNCTIONS[kind]
	if len(args) < function.min || len(args) > function.max {
		if function.min == function.max {
			p.error = ft_error("SEARCH_EXPR Function '", function.name, "' expects ", ft_int_text(i64(function.min)), " arguments, but got ", ft_int_text(i64(len(args))))
		} else {
			p.error = ft_error("SEARCH_EXPR Invalid number of arguments for function '", name, "'")
		}
		return nil
	}
	return ft_expr_node(p, FT_Expr{kind = .Call, name = function.name, args = args[:]})
}

ft_cell_get :: proc "contextless" (cells: []FT_Cell, name: string) -> (FT_Value, bool) {
	for cell in cells {
		if cell.name == name {
			return cell.value, true
		}
	}
	return nil, false
}

ft_number_text :: proc(v: f64) -> string {
	if v == math.trunc(v) && v >= -9223372036854775808.0 && v < 9223372036854775808.0 {
		return ft_int_text(i64(v))
	}
	buf: [48]u8
	n := int(libc.snprintf(raw_data(buf[:]), len(buf), "%.12g", v))
	return strings.clone(string(buf[:clamp(n, 0, len(buf) - 1)]), context.temp_allocator)
}

ft_value_string :: proc(value: FT_Value) -> string {
	switch v in value {
	case string:
		return v
	case f64:
		return ft_number_text(v)
	case i64:
		return ft_int_text(v)
	case FT_Json_Double:
		return ft_value_string(f64(v))
	case []FT_Value, FT_Object:
	}
	return ""
}

ft_truth :: proc "contextless" (value: FT_Value) -> bool {
	switch v in value {
	case f64: return v != 0 && v == v
	case i64: return v != 0
	case FT_Json_Double: return v != 0 && v == v
	case string: return len(v) != 0
	case []FT_Value: return len(v) != 0
	case FT_Object: return len(v) != 0
	}
	return false
}

FT_VALUE_MISSING :: "SEARCH_VALUE_NOT_FOUND Could not find the value for a parameter name, consider using EXISTS if applicable for "
FT_VALUE_NUMERIC :: "SEARCH_NUMERIC_VALUE_INVALID Invalid numeric value"
FT_VALUE_CONVERSION :: "Error converting string"

ft_is_number :: proc "contextless" (value: FT_Value) -> bool {
	#partial switch _ in value {
	case f64, i64, FT_Json_Double:
		return true
	}
	return false
}

ft_expr_null_aware :: proc "contextless" (kind: FT_Expr_Function) -> bool {
	#partial switch kind {
	case .Upper, .Lower, .Format, .Timefmt:
		return true
	}
	return false
}

ft_expr_format :: proc(format: string, args: []FT_Value) -> (FT_Value, string) {
	out := make([dynamic]u8, context.temp_allocator)
	arg := 0
	for i := 0; i < len(format); i += 1 {
		ch := format[i]
		if ch != '%' {
			append(&out, ch)
			continue
		}
		i += 1
		if i == len(format) {
			return nil, "SEARCH_EXPR Invalid format string"
		}
		if format[i] == '%' {
			append(&out, '%')
		} else if format[i] == 's' && arg < len(args) {
			append(&out, ..transmute([]u8)(ft_value_string(args[arg]) if args[arg] != nil else "(null)"))
			arg += 1
		} else {
			return nil, "SEARCH_EXPR Invalid format string"
		}
	}
	return string(out[:]), ""
}

foreign import ft_libc "system:c"

foreign ft_libc {
	@(link_name="strptime")
	ft_strptime :: proc "c" (input, format: cstring, result: ^libc.tm) -> [^]u8 ---
	@(link_name="timegm")
	ft_timegm :: proc "c" (value: ^libc.tm) -> libc.time_t ---
}

ft_expr_tracks_matches :: proc(expr: ^FT_Expr) -> bool {
	if expr.kind == .Call && expr.name == "matched_terms" {
		return true
	}
	for child in expr.args {
		if ft_expr_tracks_matches(child) {
			return true
		}
	}
	return false
}
