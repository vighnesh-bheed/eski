package ftquery

Fuzz_Random :: struct {
	state: u64,
}

fuzz_next :: proc(random: ^Fuzz_Random) -> u64 {
	x := random.state
	x ~= x >> 12
	x ~= x << 25
	x ~= x >> 27
	random.state = x
	return x * 0x2545F4914F6CDD1D
}

fuzz_below :: proc(random: ^Fuzz_Random, n: int) -> int {
	return int(fuzz_next(random) % u64(n))
}

FUZZ_FRAGMENTS := [?]string {
	"x",
	"y",
	"foo",
	"Hello",
	"the",
	"a",
	"5",
	"-5",
	"1.5",
	".5",
	"+5",
	"inf",
	"-inf",
	"1e5",
	"0x10",
	"x*",
	"*x",
	"*x*",
	"%x%",
	"%%x%%",
	"\"x y\"",
	"'x y'",
	"\"\"",
	"w'x*'",
	"w\"x*\"",
	"$p",
	"$vec",
	"$p*",
	"*$p",
	"@t:",
	"@u:",
	"@t|u:",
	"@g:",
	"@zz:",
	"@n:",
	"@g:{x}",
	"@g:{x|y}",
	"@g:{x y}",
	"@gc:{X}",
	"@g:{$p}",
	"@ge:{\"\"}",
	"@te:\"\"",
	"@n:[1 2]",
	"@n:[(1 +inf]",
	"@n:[5]",
	"@n:[$a $b]",
	"@loc:[1 2 3 km]",
	"@loc:[1 2 3 parsec]",
	"@n>=5",
	"@n<$a",
	"@shape:[WITHIN $pt]",
	"ismissing(@gm)",
	"(",
	")",
	"|",
	"-",
	"~",
	"=>{$weight:2}",
	"=>{$slop:1;$inorder:true}",
	"=>{$yield_distance_as:d}",
	"*",
	"=>[KNN 2 @v $vec]",
	"=>[KNN $k @h $vec EF_RUNTIME 5 AS d]",
	"=>[KNN 2 @v $vec HYBRID_POLICY ADHOC_BF]",
	"@v:[VECTOR_RANGE 1 $vec]",
	"@h:[VECTOR_RANGE $r $vec]=>{$EPSILON:0.5}",
	"{",
	"}",
	"[",
	"]",
	":",
	";",
	"\"",
	"%",
	"=>",
	"x\\-y",
	"\\",
	"\x00",
	"\xc3\xa9",
	"\xff",
}

FUZZ_SEPARATORS := [?]string{"", " ", " ", " ", "  ", "\t"}

fuzz_bytes := "xyzab05 ()|-~@:{}[]\"'*%$=>;,.\\!#&+/<?^_`tgnvh\x00\xc3\xa9"

FUZZ_PARAMS := [?]Param{{"p", "Pp"}, {"vec", "AAAAAAAA"}, {"a", "1"}, {"b", "7"}, {"k", "3"}, {"r", "0.5"}, {"pt", "POINT(1 2)"}, {"w", "3"}}

fuzz_schema :: proc() -> Schema {
	schema, _ := test_schema("q")
	return schema
}

Fuzz_Tally :: struct {
	parsed:   int,
	rejected: int,
}

node_shape_ok :: proc(q: ^Query, schema: ^Schema, id: Node_Id, depth: int) -> bool {
	if id < 0 || int(id) >= len(q.nodes) || depth > 2 * MAX_DEPTH {
		return false
	}
	n := &q.nodes[int(id)]
	for child in n.children {
		if !node_shape_ok(q, schema, child, depth + 1) {
			return false
		}
	}
	switch n.kind {
	case .Not, .Optional:
		return len(n.children) == 1
	case .Phrase:
		for child in n.children {
			if q.nodes[int(child)].kind != .Token {
				return false
			}
		}
	case .Numeric, .Geo, .Missing, .Geoshape:
		return n.field >= 0 && n.field < len(schema.fields)
	case .Vector:
		return n.vector != nil && n.vector.field >= 0 && n.vector.field < len(schema.fields) && len(n.children) <= 1
	case .Union, .Intersect:
		return len(n.children) >= 1
	case .Null, .Token, .Prefix, .Suffix, .Infix, .Wildcard_Pattern, .Fuzzy, .Tag, .Wildcard:
	}
	return true
}
