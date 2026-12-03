package vfilter

Tree_Kind :: enum u8 {
	Leaf_Constant,
	Leaf_Field,
	Unary,
	Binary,
}

Tree :: struct {
	kind:  Tree_Kind,
	op:    Op,
	text:  string,
	left:  int,
	right: int,
}

TREE_CONSTANTS := [?]string{"0", "1", "2", "3", "-1", "2.5", "10", `"x"`, `"10"`, `""`, `[1, "x"]`, "[]", `["2", 3]`, "null", `"abc"`, `"b"`}
TREE_FIELDS := [?]string{".n", ".s", ".arr", ".b", ".missing", ".f", ".z"}
TREE_BINARY := [?]Op{.Pow, .Mul, .Div, .Mod, .Add, .Sub, .Gt, .Ge, .Lt, .Le, .Eq, .Ne, .In, .And, .Or}

tree_precedence :: proc(node: Tree) -> int {
	switch node.kind {
	case .Leaf_Constant, .Leaf_Field:
		return 100
	case .Unary, .Binary:
		return op_precedence(node.op)
	}
	return 0
}

Tree_Context :: struct {
	constants: map[string]Program,
}

tree_constant :: proc(tc: ^Tree_Context, text: string) -> Value {
	if program, found := tc.constants[text]; found {
		return program.constants[0]
	}
	program, _, _ := compile(text)
	tc.constants[text] = program
	return program.constants[0]
}

tree_eval :: proc(tc: ^Tree_Context, nodes: []Tree, index: int, blob: []u8) -> (value: Value, ok: bool) {
	node := nodes[index]
	switch node.kind {
	case .Leaf_Constant:
		return tree_constant(tc, node.text), true
	case .Leaf_Field:
		name := node.text[1:]
		return attribute_lookup(blob, Field_Ref{name = name, hash = name_hash(name)})
	case .Unary:
		operand, operand_ok := tree_eval(tc, nodes, node.left, blob)
		return bool_value(!value_truthy(operand)), operand_ok
	case .Binary:
		left, left_ok := tree_eval(tc, nodes, node.left, blob)
		right, right_ok := tree_eval(tc, nodes, node.right, blob)
		return apply_binary(node.op, left, right), left_ok && right_ok
	}
	return {}, false
}
