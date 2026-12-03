package vsettype

import "core:fmt"
import "core:strings"

digest_difference :: proc(a: string, b: string) -> string {
	x := strings.split_lines(a, context.temp_allocator)
	y := strings.split_lines(b, context.temp_allocator)
	out := strings.builder_make(context.temp_allocator)
	for i in 0 ..< max(len(x), len(y)) {
		l := x[i] if i < len(x) else ""
		r := y[i] if i < len(y) else ""
		if l != r {
			fmt.sbprintf(&out, "- %s\n+ %s\n", l, r)
		}
	}
	return strings.to_string(out)
}
