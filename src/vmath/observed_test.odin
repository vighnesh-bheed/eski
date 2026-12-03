package vmath

Scored_Name :: struct {
	name:  string,
	score: f64,
}

seq_dot :: proc(a: []f32, b: []f32) -> f32 {
	s: f32
	for i in 0 ..< len(a) {
		s = s + a[i] * b[i]
	}
	return s
}
