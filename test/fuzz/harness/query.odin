package fuzz_harness

import "core:strings"
import fq "../../../src/ftquery"

QUERY_FIELDS := [?]fq.Field {
	{name = "t", kind = .Text},
	{name = "u", kind = .Text, options = {.No_Stem}},
	{name = "g", kind = .Tag},
	{name = "c", kind = .Tag, options = {.Case_Sensitive, .Index_Empty, .Index_Missing}},
	{name = "n", kind = .Numeric},
	{name = "loc", kind = .Geo},
	{name = "v", kind = .Vector, method = .Flat, blob_size = 8},
	{name = "h", kind = .Vector, method = .Hnsw, blob_size = 8},
	{name = "shape", kind = .Geoshape},
}

QUERY_STOPWORDS := [?]string{"a", "the", "is"}

QUERY_PARAMS := [?]fq.Param {
	{"p", "Pp"},
	{"vec", "AAAAAAAA"},
	{"a", "1"},
	{"b", "7"},
	{"k", "3"},
	{"r", "0.5"},
	{"pt", "POINT(1 2)"},
	{"w", "3"},
	{"lon", "-122.4"},
	{"lat", "37.7"},
}

query_allowed :: proc(text: []u8) -> bool {
	for c in text {
		if c == ';' {
			return false
		}
	}
	return true
}

query_options :: proc(selector: u8) -> fq.Options {
	return fq.Options {
		dialect = int(selector & 3) + 1,
		verbatim = selector & 4 != 0,
		explain = selector & 8 != 0,
		language = "english" if selector & 16 != 0 else "",
		params = QUERY_PARAMS[:],
		hooks = {normalize = fq.ascii_normalize},
		check_vectors = selector & 32 == 0,
	}
}

query_tree_ok :: proc(q: ^fq.Query, schema: ^fq.Schema, id: fq.Node_Id, depth: int) -> bool {
	if id < 0 || int(id) >= len(q.nodes) || depth > 4 * fq.MAX_DEPTH {
		return false
	}
	n := &q.nodes[int(id)]
	for child in n.children {
		if !query_tree_ok(q, schema, child, depth + 1) {
			return false
		}
	}
	#partial switch n.kind {
	case .Not, .Optional:
		return len(n.children) == 1
	case .Numeric, .Geo, .Missing, .Geoshape:
		return n.field >= 0 && n.field < len(schema.fields)
	case .Vector:
		return n.vector != nil && n.vector.field >= 0 && n.vector.field < len(schema.fields) && len(n.children) <= 1
	case .Union, .Intersect:
		return len(n.children) >= 1
	}
	return true
}

fuzz_query :: proc(data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	text := data[1:]
	if !query_allowed(text) {
		return false
	}
	schema := fq.Schema{fields = QUERY_FIELDS[:], stopwords = QUERY_STOPWORDS[:], custom_stopwords = data[0] & 64 != 0}
	opts := query_options(data[0])
	query := string(text)
	parsed, err := fq.parse(query, &schema, opts)
	defer fq.parsed_destroy(parsed)
	if err.code != .None {
		reply := fq.error_reply(err)
		expect(len(err.message) > 0, "a refused query has no message")
		expect(strings.has_prefix(reply, fq.ERROR_WORDS[err.code]), "a refused query's reply does not start with its error word")
		expect(parsed == nil || parsed.query.root == fq.NO_NODE, "a refused query left a tree")
		return true
	}
	expect(query_tree_ok(&parsed.query, &schema, parsed.query.root, 0), "an accepted query has a malformed tree")
	first := fq.explain(&parsed.query, &schema)
	expect(len(first) > 0 && first[len(first) - 1] == '\n', "an explanation does not end with a newline")
	lines, joined := fq.explain_lines(&parsed.query, &schema)
	expect(len(lines) > 0 && len(joined) > 0, "an accepted query explains to no lines")
	again, err2 := fq.parse(query, &schema, opts)
	defer fq.parsed_destroy(again)
	expect(err2.code == .None, "a query accepted once is refused the second time")
	second := fq.explain(&again.query, &schema)
	expect(first == second, "a query explains differently the second time")
	return true
}
