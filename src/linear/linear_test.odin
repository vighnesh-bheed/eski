package linear

import "core:testing"

@(test)
linear_weights_each_branch :: proc(t: ^testing.T) {
	p := params_default()
	testing.expect_value(t, p.alpha, 0.3)
	testing.expect_value(t, p.beta, 0.7)
	testing.expect_value(t, weight(p, 0), 0.3)
	testing.expect_value(t, weight(p, 1), 0.7)
	testing.expect_value(t, contribution(weight(p, 0), 2), 0.3 * 2.0)
	testing.expect_value(t, contribution(weight(p, 1), 0.5), 0.7 * 0.5)
	q := Params{alpha = -1, beta = 2}
	testing.expect_value(t, contribution(weight(q, 0), 4), -4.0)
	testing.expect_value(t, contribution(weight(q, 1), 4), 8.0)
}
