package jsondoc

import "core:mem"
import "core:strconv"
import "../fpconv"

Buffer :: struct {
	bytes: [dynamic]u8,
	error: string,
}

buffer_init :: proc(b: ^Buffer, allocator: mem.Allocator) {
	b.bytes.allocator = allocator
}

buffer_add :: proc(b: ^Buffer, text: string) {
	if b.error != "" || len(text) == 0 {
		return
	}
	if len(text) > MAX_TEXT_BYTES - len(b.bytes) {
		b.error = SIZE_LIMIT
		return
	}
	if _, err := append(&b.bytes, ..transmute([]u8)text); err != nil {
		b.error = OUT_OF_MEMORY
	}
}

buffer_byte :: proc(b: ^Buffer, c: u8) {
	one := [1]u8{c}
	buffer_add(b, string(one[:]))
}

buffer_integer :: proc(b: ^Buffer, n: i64) {
	buf: [32]u8
	buffer_add(b, strconv.write_int(buf[:], n, 10))
}

format_parse_error :: proc(err: Parse_Error, prefix: bool, allocator := context.allocator) -> string {
	if err.line == 0 {
		return err.message
	}
	b: Buffer
	buffer_init(&b, allocator)
	defer delete(b.bytes)
	if prefix {
		buffer_add(&b, "ERR ")
	}
	buffer_add(&b, err.message)
	buffer_add(&b, " at line ")
	buffer_integer(&b, i64(err.line))
	buffer_add(&b, " column ")
	buffer_integer(&b, i64(err.column))
	if b.error != "" {
		return b.error
	}
	text, ok := copy_text(string(b.bytes[:]), allocator)
	return text if ok else OUT_OF_MEMORY
}

json_double :: proc(dst: []u8, n: f64, bits := 64, precision := -1) -> string {
	spelling: [32]u8
	text := strconv.write_float(spelling[:], n, 'e', precision, bits)
	p := 0
	start := 0
	if text[0] == '-' {
		dst[p] = '-'
		p += 1
		start += 1
	} else if text[0] == '+' {
		start += 1
	}
	digits: [24]u8
	count := 0
	exp_start := start
	for exp_start < len(text) && text[exp_start] != 'e' {
		if text[exp_start] != '.' {
			digits[count] = text[exp_start]
			count += 1
		}
		exp_start += 1
	}
	if exp_start == len(text) || count == 0 {
		return text
	}
	e, _ := strconv.parse_i64(text[exp_start+1:], 10)
	point := int(e) + 1
	if count <= point && point <= 16 {
		p += copy(dst[p:], digits[:count])
		for _ in count ..< point {
			dst[p] = '0'
			p += 1
		}
		p += copy(dst[p:], ".0")
	} else if point > 0 && point <= 16 {
		p += copy(dst[p:], digits[:point])
		dst[p] = '.'
		p += 1
		p += copy(dst[p:], digits[point:count])
	} else if -5 < point && point <= 0 {
		p += copy(dst[p:], "0.")
		for _ in 0 ..< -point {
			dst[p] = '0'
			p += 1
		}
		p += copy(dst[p:], digits[:count])
	} else {
		dst[p] = digits[0]
		p += 1
		if count > 1 {
			dst[p] = '.'
			p += 1
			p += copy(dst[p:], digits[1:count])
		}
		dst[p] = 'e'
		p += 1
		p += len(strconv.write_int(dst[p:], e, 10))
	}
	return string(dst[:p])
}

resp_double :: proc(dst: []u8, n: f64) -> string {
	count := fpconv.format_double(dst, n)
	return string(dst[:count])
}
