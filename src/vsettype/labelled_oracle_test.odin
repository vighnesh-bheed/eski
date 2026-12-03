package vsettype

import "core:strconv"
import lbl "../label"

Oracle_Copy :: struct {
	name:     string,
	label:    lbl.Id,
	vector:   []f32,
	attr:     string,
	has_attr: bool,
	born:     int,
}

oracle_attr_value :: proc(c: ^Oracle_Copy) -> (int, bool) {
	if !c.has_attr || len(c.attr) < 7 {
		return 0, false
	}
	return strconv.parse_int(c.attr[5:len(c.attr) - 1])
}

oracle_accept :: proc(c: ^Oracle_Copy, filter: int) -> bool {
	if filter == 0 {
		return true
	}
	v, ok := oracle_attr_value(c)
	if !ok {
		return false
	}
	return v > 2 if filter == 1 else v == 1
}

FILTER_TEXTS :: [3]string{"", ".a > 2", ".a == 1"}

Oracle_Stats :: struct {
	refused:  int,
	forced:   int,
	checks:   int,
	shadowed: int,
	graphs:   int,
	parts:    int,
}
