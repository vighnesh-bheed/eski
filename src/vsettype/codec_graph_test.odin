package vsettype

G_Rng :: struct {
	s: u64,
}

g_next :: proc(r: ^G_Rng) -> u64 {
	r.s += 0x9E3779B97F4A7C15
	z := r.s
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

g_below :: proc(r: ^G_Rng, n: int) -> int {
	return int(g_next(r) % u64(n))
}

g_vector :: proc(r: ^G_Rng, out: []f32, coarse: bool) {
	for &x in out {
		if coarse {
			x = f32(g_below(r, 3)) - 1
		} else {
			x = f32(i64(g_next(r) % 2001) - 1000) / 1000
		}
	}
}

g_hits_equal :: proc(x, y: []Hit) -> bool {
	if len(x) != len(y) {
		return false
	}
	for i in 0 ..< len(x) {
		if transmute(u64)x[i].score != transmute(u64)y[i].score || x[i].seq != y[i].seq || x[i].slot != y[i].slot {
			return false
		}
	}
	return true
}
