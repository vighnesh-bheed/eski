package vsettype

strconv_atoi :: proc(s: string) -> (int, bool) {
	v := 0
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + int(c - '0')
	}
	return v, true
}
