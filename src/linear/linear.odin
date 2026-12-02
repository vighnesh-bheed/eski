package linear

ALPHA :: 0.3

BETA :: 0.7

Params :: struct {
	alpha: f64,
	beta:  f64,
}

params_default :: proc "contextless" () -> Params {
	return Params{alpha = ALPHA, beta = BETA}
}

contribution :: proc "contextless" (weight, score: f64) -> f64 {
	return weight * score
}

weight :: proc "contextless" (p: Params, branch: int) -> f64 {
	return p.alpha if branch == 0 else p.beta
}
