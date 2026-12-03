package vmath

LEVEL_TOLERANCE :: 128.0 / 8388608.0
LEVEL_PAIRS :: 6

level_close :: proc(a: f64, b: f64) -> bool {
	if same_f64(a, b) {
		return true
	}
	if a != a || b != b {
		return false
	}
	return abs(a - b) <= LEVEL_TOLERANCE * max(1, abs(a), abs(b))
}
