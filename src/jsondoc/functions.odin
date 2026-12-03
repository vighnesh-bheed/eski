package jsondoc

import "core:mem"
import "core:unicode/utf8"

concat_text :: proc(a, b: string, allocator: mem.Allocator) -> (string, string) {
	if len(b) > MAX_TEXT_BYTES - len(a) {
		return "", SIZE_LIMIT
	}
	if len(a) + len(b) == 0 {
		return "", ""
	}
	buf, err := make([]u8, len(a) + len(b), allocator)
	if err != nil {
		return "", OUT_OF_MEMORY
	}
	copy(buf, a)
	copy(buf[len(a):], b)
	return string(buf), ""
}

Regex_Atom :: struct {
	text: string,
	literal: rune,
	repeat: u8,
	any, class, inverted: bool,
}

regex_match :: proc(input, pattern: string, whole: bool) -> bool {
	if len(pattern) > 1024 {
		return false
	}
	source := pattern
	ignore_case := len(source) >= 4 && source[:4] == "(?i)"
	if ignore_case {
		source = source[4:]
	}
	at_start := whole
	at_end := whole
	if len(source) > 0 && source[0] == '^' {
		at_start = true
		source = source[1:]
	}
	atoms: [128]Regex_Atom
	count := 0
	for len(source) > 0 {
		if source == "$" {
			at_end = true
			break
		}
		if count == len(atoms) {
			return false
		}
		a := Regex_Atom{}
		c, width := utf8.decode_rune_in_string(source)
		source = source[width:]
		switch c {
		case '.': a.any = true
		case '[':
			a.class = true
			a.inverted = len(source) > 0 && source[0] == '^'
			if a.inverted {
				source = source[1:]
			}
			end := 0
			for end < len(source) && source[end] != ']' {
				end += 1
			}
			if end == 0 || end == len(source) {
				return false
			}
			a.text = source[:end]
			source = source[end+1:]
		case '\\':
			if len(source) == 0 {
				return false
			}
			a.literal, width = utf8.decode_rune_in_string(source)
			source = source[width:]
		case '(', ')', '|', '*', '+', '?', '{', '}', '^', '$':
			return false
		case:
			a.literal = c
		}
		if len(source) > 0 && (source[0] == '*' || source[0] == '+' || source[0] == '?') {
			a.repeat = source[0]
			source = source[1:]
		}
		atoms[count] = a
		count += 1
	}
	matched: [129]bool
	matched[0] = true
	regex_empty(atoms[:count], matched[:count+1])
	if matched[count] && !at_end {
		return true
	}
	for c in input {
		next: [129]bool
		next[0] = !at_start
		for a, i in atoms[:count] {
			if matched[i] && regex_accept(a, c, ignore_case) {
				next[i+1] = true
				if a.repeat == '*' || a.repeat == '+' {
					next[i] = true if a.repeat == '*' else next[i]
				}
			}
			if a.repeat == '+' && matched[i+1] && regex_accept(a, c, ignore_case) {
				next[i+1] = true
			}
		}
		regex_empty(atoms[:count], next[:count+1])
		if next[count] && !at_end {
			return true
		}
		matched = next
	}
	return matched[count]
}

regex_empty :: proc(atoms: []Regex_Atom, matched: []bool) {
	for atom, i in atoms {
		if matched[i] && (atom.repeat == '*' || atom.repeat == '?') {
			matched[i+1] = true
		}
	}
}

regex_fold :: proc(c: rune, fold: bool) -> rune {
	return c + ('a' - 'A') if fold && 'A' <= c && c <= 'Z' else c
}

regex_accept :: proc(a: Regex_Atom, c: rune, case_fold: bool) -> bool {
	if a.any {
		return c != '\n'
	}
	ch := regex_fold(c, case_fold)
	if !a.class {
		return ch == regex_fold(a.literal, case_fold)
	}
	s := a.text
	for len(s) > 0 {
		lower, width := utf8.decode_rune_in_string(s)
		s = s[width:]
		upper := lower
		if len(s) > 1 && s[0] == '-' {
			upper, width = utf8.decode_rune_in_string(s[1:])
			s = s[1+width:]
		}
		if regex_fold(lower, case_fold) <= ch && ch <= regex_fold(upper, case_fold) {
			return !a.inverted
		}
	}
	return a.inverted
}
