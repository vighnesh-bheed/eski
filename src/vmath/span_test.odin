package vmath

import "core:math"
import "core:testing"

SPAN_ROWS :: 97

@(test)
limit_above_never_rounds_below :: proc(t: ^testing.T) {
	values := [?]f64{0, 1, -1, 0.1, -0.1, 2.5, 1e-50, -1e-50, 1e300, -1e300, 16777217, -16777217, math.inf_f64(1), math.inf_f64(-1), 3.4028234663852886e38, 3.5e38}
	for x in values {
		l := limit_above(x)
		testing.expectf(t, f64(l) >= x, "%v became %v", x, l)
		if f64(f32(x)) == x {
			testing.expectf(t, transmute(u32)l == transmute(u32)f32(x) || x == 0, "%v is a float32 and became %v", x, l)
		}
	}
	testing.expect(t, limit_above(math.nan_f64()) == math.inf_f32(1))
}
