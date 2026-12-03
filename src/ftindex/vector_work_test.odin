package ftindex

import "core:fmt"
import "core:testing"

WORK_DOCS :: 3000

work_index :: proc(t: ^testing.T, ix: ^Index, multi: bool) {
	fields := [?]Field {
		{name = "f", source = "f", kind = .Vector, weight = 1, separator = ',', vector = {method = .Flat, elem = .F32, metric = .L2, dim = 8}},
		{name = "g", source = "g", kind = .Tag, weight = 1, separator = ','},
	}
	factory: Vector_Factory = multi_vector_factory if multi else test_factory
	testing.expect_value(t, init(ix, definition_default(fields[:]), factory), Error.None)
	r := Rng{0x51_0A7}
	for i in 0 ..< WORK_DOCS {
		vec: [8]f32
		for &x in vec {
			x = f32(rng_below(&r, 2001) - 1000) / 1000
		}
		blob := string(([^]u8)(&vec)[:32])
		group := "rare" if i % 50 == 7 else ("even" if i % 2 == 0 else "odd")
		add(ix, fmt.tprintf("v%d", i), []Value{{"f", blob}, {"g", group}})
	}
}

Work_Deadline :: struct {
	calls: int,
	after: int,
}

work_deadline :: proc(ctx: rawptr) -> bool {
	state := (^Work_Deadline)(ctx)
	state.calls += 1
	return state.calls > state.after
}

Work_Clock :: struct {
	sampled: int,
	now:     int,
}

work_clock_sampled :: proc(ctx: rawptr) -> bool {
	(^Work_Clock)(ctx).sampled += 1
	return false
}

work_clock_now :: proc(ctx: rawptr) -> bool {
	(^Work_Clock)(ctx).now += 1
	return false
}
