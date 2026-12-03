package main

import lb "label"

ERR_LABEL_NO_KEY :: "ERR no such key"
ERR_LABEL_DECLASSIFY_DIRECTION :: "ERR the target label must be below the copy's label"
ERR_LABEL_VSET_ELEMENT :: "ERR name an element to relabel a vector set"
ERR_LABEL_NOT_VSET :: "ERR an element can only be named for a vector set"

label_key_subcommand :: proc(sub: []u8) -> string {
	switch {
	case eq_nocase(sub, "of"):
		return "label|of"
	case eq_nocase(sub, "declassify"):
		return "label|declassify"
	case eq_nocase(sub, "copies"):
		return "label|copies"
	case eq_nocase(sub, "quota"):
		return "label|quota"
	}
	return ""
}

Label_Target :: struct {
	id:      lb.Id,
	element: []u8,
	has:     bool,
}

label_reply_names :: proc(c: ^Conn, names: []string) {
	for i in 1 ..< len(names) {
		x := names[i]
		j := i
		for j > 0 && x < names[j - 1] {
			names[j] = names[j - 1]
			j -= 1
		}
		names[j] = x
	}
	reply_array(c, len(names))
	for name in names {
		reply_bulk_str(c, name)
	}
}

label_key_parse_label :: proc(marking: []u8, trust: []u8, has_trust: bool) -> (l: lb.Label, ok: bool) {
	parsed, f := lb.parse(&label_scheme, string(marking))
	if f.error != .None {
		return {}, false
	}
	if has_trust {
		for b in marking {
			if b == ';' {
				return {}, false
			}
		}
		t, found := lb.config_find_trust(&label_scheme, string(trust))
		if !found {
			return {}, false
		}
		parsed.trust = u8(t)
	}
	return parsed, true
}
