package vsettype

bytes_of :: proc(s: string) -> []u8 {
	return transmute([]u8)s
}

Test_Rng :: struct {
	state: u64,
}

test_next :: proc(r: ^Test_Rng) -> u64 {
	r.state += GOLDEN_GAMMA
	return mix64(r.state)
}

test_below :: proc(r: ^Test_Rng, n: int) -> int {
	return int(test_next(r) % u64(max(n, 1)))
}

test_unit :: proc(r: ^Test_Rng) -> f32 {
	return f32(f64(test_next(r) >> 11) * (1.0 / 9007199254740992.0)) * 2 - 1
}

random_vector :: proc(r: ^Test_Rng, out: []f32) {
	for &v in out {
		v = test_unit(r)
	}
}
