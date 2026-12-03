package jsondoc

ROOT_REQUIRED :: "ERR new objects must be created at the root"
Condition :: enum {
	None, NX, XX,
}

Outcome :: struct {
	reply: Reply,
	changed: bool,
}

type_error :: proc(text: string, changed := false) -> Outcome {
	return {reply_error(text), changed}
}

validate_set :: proc(root: ^Value, path: Path) -> string {
	if path.expr == nil {
		return PATH_MISSING
	}
	if path.expr.kind != .Selector {
		return PROJECTION_ERROR
	}
	if root == nil && len(path.expr.steps) > 0 {
		return ROOT_REQUIRED
	}
	return ""
}

set_scalar :: proc(v: ^Value, data: Data) {
	adjust_charge(v, local_charge(data) - local_charge(value_data(v)))
	v.narrow = .Normal
	set_data(v, data)
}
