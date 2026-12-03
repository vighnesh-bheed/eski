package vsettype

import "core:slice"
import "core:strconv"
import "core:strings"

Resp_Node :: struct {
	kind:  u8,
	text:  string,
	items: []Resp_Node,
}

resp_parse :: proc(data: string, at: ^int) -> (node: Resp_Node, ok: bool) {
	if at^ >= len(data) {
		return {}, false
	}
	kind := data[at^]
	end := strings.index(data[at^:], "\r\n")
	if end < 0 {
		return {}, false
	}
	line := data[at^ + 1:at^ + end]
	at^ += end + 2
	node.kind = kind
	switch kind {
	case '+', '-', ':', ',', '#', '_':
		node.text = line
		return node, true
	case '$':
		n, nok := strconv.parse_int(line, 10)
		if !nok {
			return {}, false
		}
		if n < 0 {
			node.kind = '_'
			return node, true
		}
		if at^ + n + 2 > len(data) {
			return {}, false
		}
		node.text = data[at^:at^ + n]
		at^ += n + 2
		return node, true
	case '*', '%', '~':
		n, nok := strconv.parse_int(line, 10)
		if !nok {
			return {}, false
		}
		if n < 0 {
			node.kind = '_'
			return node, true
		}
		count := n * 2 if kind == '%' else n
		items := make([]Resp_Node, count, context.temp_allocator)
		for i in 0 ..< count {
			items[i] = resp_parse(data, at) or_return
		}
		node.items = items
		return node, true
	}
	return {}, false
}

resp_tree :: proc(data: string) -> (Resp_Node, bool) {
	at := 0
	node, ok := resp_parse(data, &at)
	return node, ok && at == len(data)
}

Replay_Stats :: struct {
	package_exact:      int,
	package_shape:      int,
	package_ties:       int,
	errors:             int,
	server_exact:       int,
	args_cases:         int,
	mismatched:         [dynamic]int,
	shape_mismatched:   [dynamic]int,
	server_mismatched:  [dynamic]int,
	args_not_errors:    [dynamic]int,
	commands:           map[string]int,
}

compare_vinfo :: proc(ours: Resp_Node, want: Resp_Node) -> bool {
	if ours.kind != want.kind || len(ours.items) != len(want.items) {
		return false
	}
	for i := 0; i + 1 < len(want.items); i += 2 {
		field := want.items[i].text
		if ours.items[i].text != field {
			return false
		}
		if field == "max-level" || field == "vset-uid" {
			continue
		}
		if ours.items[i + 1].text != want.items[i + 1].text || ours.items[i + 1].kind != want.items[i + 1].kind {
			return false
		}
	}
	return true
}

flatten_pairs :: proc(n: Resp_Node, out: ^[dynamic]string) {
	if n.kind == '*' || n.kind == '%' {
		for item in n.items {
			flatten_pairs(item, out)
		}
		return
	}
	append(out, strings.concatenate({string([]u8{n.kind}), n.text}, context.temp_allocator))
}

compare_unordered :: proc(ours: Resp_Node, want: Resp_Node) -> bool {
	if ours.kind != want.kind || len(ours.items) != len(want.items) {
		return false
	}
	a := make([dynamic]string, context.temp_allocator)
	b := make([dynamic]string, context.temp_allocator)
	flatten_pairs(ours, &a)
	flatten_pairs(want, &b)
	if len(a) != len(b) {
		return false
	}
	slice.sort(a[:])
	slice.sort(b[:])
	for x, i in a {
		if x != b[i] {
			return false
		}
	}
	return true
}

vsim_names :: proc(n: Resp_Node, proto: int, scores: bool, attribs: bool) -> (names: []string, extras: []Resp_Node) {
	if n.kind == '*' && !scores && !attribs {
		out := make([]string, len(n.items), context.temp_allocator)
		for item, i in n.items {
			out[i] = item.text
		}
		return out, nil
	}
	stride := 2
	if proto < 3 && scores && attribs {
		stride = 3
	}
	count := len(n.items) / stride
	out := make([]string, count, context.temp_allocator)
	rest := make([]Resp_Node, count, context.temp_allocator)
	for i in 0 ..< count {
		out[i] = n.items[i * stride].text
		if stride == 3 {
			rest[i] = n.items[i * stride + 2]
		} else if proto >= 3 && scores && attribs {
			rest[i] = n.items[i * stride + 1].items[1]
		} else if attribs && !scores {
			rest[i] = n.items[i * stride + 1]
		} else {
			rest[i] = {}
		}
	}
	return out, rest
}

KNOWN_SHAPE_GAPS :: []int{}
KNOWN_EXACT_GAPS :: []int{}

contains_id :: proc(ids: []int, id: int) -> bool {
	for x in ids {
		if x == id {
			return true
		}
	}
	return false
}
