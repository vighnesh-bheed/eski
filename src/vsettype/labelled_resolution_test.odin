package vsettype

import "core:fmt"
import "core:strings"

view_digest :: proc(s: Vset, a: ^Access, names: []string, queries: [][]f32, sc: ^Scratch, links: ^Links) -> string {
	b := strings.builder_make(context.temp_allocator)
	if s == nil {
		return "missing"
	}
	a.stream^ = 0xFEED
	v, _ := view_open(s, a, sc)
	fmt.sbprintf(&b, "size %d info %v memory %d serialized %d exists %v\n", view_size(&v), view_info(&v), view_memory(&v), view_serialized_size(&v), has_visible(s, a))
	top, has_top := top_visible_label(s, a)
	fmt.sbprintf(&b, "top %d %v\n", top, has_top)
	refs := make([dynamic]Ref, context.temp_allocator)
	view_range(&v, {kind = .Min}, {kind = .Max}, -1, &refs)
	fmt.sbprintf(&b, "range")
	for r in refs {
		fmt.sbprintf(&b, " %q", string(ref_name(s, r)))
	}
	fmt.sbprintf(&b, "\n")
	clear(&refs)
	view_range(&v, {kind = .Inclusive, value = bytes_of("n1")}, {kind = .Exclusive, value = bytes_of("n3")}, 3, &refs)
	fmt.sbprintf(&b, "subrange %d\n", len(refs))
	for name in names {
		r, ok := view_find(&v, bytes_of(name))
		if !ok {
			fmt.sbprintf(&b, "%q absent\n", name)
			continue
		}
		raw := ref_raw_embedding(s, r)
		text, has := ref_attribute(s, r)
		fmt.sbprintf(&b, "%q label %d raw %x %x attr %v %q\n", name, ref_label(s, r), raw.data, transmute(u32)raw.norm, has, text)
	}
	hits := make([dynamic]Hit, context.temp_allocator)
	for q, qi in queries {
		for count in ([]int{3, 17}) {
			for mode in 0 ..< 3 {
				req := Search_Request{kind = .Vector, vector = q, count = count, truth = mode == 1, filter = ".a > 1", use_filter = mode == 2}
				clear(&hits)
				f := view_search(&v, &req, sc, &hits)
				fmt.sbprintf(&b, "q%d c%d m%d %v: %s\n", qi, count, mode, f.err, hits_text(s, hits[:]))
			}
		}
	}
	for name in names[:4] {
		req := Search_Request{kind = .Element, element = bytes_of(name), count = 6}
		clear(&hits)
		f := view_search(&v, &req, sc, &hits)
		fmt.sbprintf(&b, "ele %q %v: %s\n", name, f.err, hits_text(s, hits[:]))
	}
	clear(&refs)
	for _ in 0 ..< 3 {
		if r, ok := view_random_member(&v); ok {
			append(&refs, r)
		}
	}
	view_random_distinct(&v, 4, &refs)
	view_random_repeats(&v, 5, &refs)
	view_random_distinct(&v, 1000, &refs)
	fmt.sbprintf(&b, "random")
	for r in refs {
		fmt.sbprintf(&b, " %q", string(ref_name(s, r)))
	}
	fmt.sbprintf(&b, "\n")
	for name in names {
		if !view_links(&v, bytes_of(name), sc, links) {
			continue
		}
		self, _ := view_find(&v, bytes_of(name))
		fmt.sbprintf(&b, "links %q", name)
		start := 0
		for end in links.ends {
			fmt.sbprintf(&b, " [")
			for r in links.refs[start:end] {
				fmt.sbprintf(&b, "%q/%x ", string(ref_name(s, r)), transmute(u32)ref_link_score(s, self, r))
			}
			fmt.sbprintf(&b, "]")
			start = end
		}
		fmt.sbprintf(&b, "\n")
	}
	return strings.to_string(b)
}

digest_difference :: proc(a: string, b: string) -> string {
	x := strings.split_lines(a, context.temp_allocator)
	y := strings.split_lines(b, context.temp_allocator)
	out := strings.builder_make(context.temp_allocator)
	for i in 0 ..< max(len(x), len(y)) {
		l := x[i] if i < len(x) else ""
		r := y[i] if i < len(y) else ""
		if l != r {
			fmt.sbprintf(&out, "- %s\n+ %s\n", l, r)
		}
	}
	return strings.to_string(out)
}
