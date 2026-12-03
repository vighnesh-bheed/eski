package ftindex

import "core:c/libc"
import "core:fmt"
import "core:strings"
import "../linear"
import "../retrieve"

Fusion_Kind :: enum u8 {
	Rrf    = 0,
	Linear = 1,
}

Fusion_Param :: enum u8 {
	Window,
	Yield_Score_As,
	Constant,
	Alpha,
	Beta,
}

Fusion_Settings :: struct {
	method:   ^Fusion_Method,
	window:   int,
	constant: f64,
	weights:  linear.Params,
	given:    bit_set[Fusion_Param],
}

Fusion_Hit :: struct {
	text_rank:    int,
	vector_rank:  int,
	text_score:   f64,
	vector_score: f64,
	score:        f64,
	ranged:       bool,
	scorer:       string,
	text:         retrieve.Explanation,
}

Fusion_Check_Proc :: #type proc(s: ^Fusion_Settings) -> string

Fusion_Contribution_Proc :: #type proc(s: ^Fusion_Settings, branch: int, rank: int, score: f64) -> f64

Fusion_Explain_Proc :: #type proc(s: ^Fusion_Settings, hit: ^Fusion_Hit) -> retrieve.Explanation

Fusion_Method :: struct {
	name:         string,
	id:           Fusion_Kind,
	params:       bit_set[Fusion_Param],
	check:        Fusion_Check_Proc,
	contribution: Fusion_Contribution_Proc,
	explain:      Fusion_Explain_Proc,
	merger:       string,
}

FUSION_METHODS_EXTRA :: 8

@(private = "file")
fusion_extra_count: int

fusion_explanation :: proc(text: string, children: ..retrieve.Explanation) -> retrieve.Explanation {
	out := retrieve.Explanation{text = text}
	if len(children) > 0 {
		out.children = make([]retrieve.Explanation, len(children), context.temp_allocator)
		copy(out.children, children)
	}
	return out
}

fusion_final :: proc(hit: ^Fusion_Hit, text_score, vector_score: string, tree: retrieve.Explanation) -> retrieve.Explanation {
	buf: [48]u8
	n := int(libc.snprintf(raw_data(buf[:]), len(buf), "%.17g", hit.score))
	value := strings.clone(string(buf[:clamp(n, 0, len(buf) - 1)]), context.temp_allocator)
	return fusion_explanation(fmt.tprintf("final score: %s + %s = %s", text_score, vector_score, value), tree)
}

@(private = "file")
fusion_vector_method :: proc "contextless" (hit: ^Fusion_Hit) -> string {
	return "KNN" if !hit.ranged else "RANGE"
}
