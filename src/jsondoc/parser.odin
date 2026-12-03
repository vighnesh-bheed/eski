package jsondoc

Parse_Error :: struct {
	message: string,
	line, column: int,
}

digit :: proc(c: u8) -> bool {
	return '0' <= c && c <= '9'
}

unsigned_decimal :: proc(text: string) -> (u64, bool) {
	n: u64
	for c in transmute([]u8)text {
		if !digit(c) {
			return 0, false
		}
		d := u64(c-'0')
		if n > (max(u64)-d)/10 {
			return 0, false
		}
		n = n*10+d
	}
	return n, true
}
