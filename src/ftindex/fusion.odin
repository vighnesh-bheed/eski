package ftindex

import "core:c/libc"
import "core:fmt"
import "core:strings"
import "../linear"
import "../retrieve"
import "../rrf"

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

FUSION_PARAM_NAMES := [Fusion_Param]string {
	.Window         = "WINDOW",
	.Yield_Score_As = "YIELD_SCORE_AS",
	.Constant       = "CONSTANT",
	.Alpha          = "ALPHA",
	.Beta           = "BETA",
}

FUSION_PARAMS_COMMON :: bit_set[Fusion_Param]{.Window, .Yield_Score_As}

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

@(private = "file")
fusion_builtin := [2]Fusion_Method {
	{
		name = "RRF",
		id = .Rrf,
		params = {.Constant},
		contribution = rrf_contribution,
		explain = rrf_explain,
		merger = "Hybrid Merger",
	},
	{
		name = "LINEAR",
		id = .Linear,
		params = {.Alpha, .Beta},
		check = linear_check,
		contribution = linear_contribution,
		explain = linear_explain,
		merger = "Hybrid Merger",
	},
}

FUSION_METHODS_EXTRA :: 8

@(private = "file")
fusion_extra: [FUSION_METHODS_EXTRA]Fusion_Method

@(private = "file")
fusion_extra_count: int

fusion_method :: proc "contextless" (id: Fusion_Kind) -> ^Fusion_Method {
	for &m in fusion_builtin {
		if m.id == id {
			return &m
		}
	}
	for &m in fusion_extra[:fusion_extra_count] {
		if m.id == id {
			return &m
		}
	}
	return nil
}

fusion_method_named :: proc "contextless" (name: string) -> ^Fusion_Method {
	for &m in fusion_builtin {
		if registry_name_equal(name, m.name) {
			return &m
		}
	}
	for &m in fusion_extra[:fusion_extra_count] {
		if registry_name_equal(name, m.name) {
			return &m
		}
	}
	return nil
}

fusion_register :: proc "contextless" (m: Fusion_Method) -> bool {
	if m.name == "" || m.contribution == nil || m.explain == nil || fusion_extra_count == FUSION_METHODS_EXTRA ||
	   fusion_method(m.id) != nil || fusion_method_named(m.name) != nil {
		return false
	}
	fusion_extra[fusion_extra_count] = m
	fusion_extra_count += 1
	return true
}

fusion_unregister :: proc "contextless" (id: Fusion_Kind) -> bool {
	for i in 0 ..< fusion_extra_count {
		if fusion_extra[i].id == id {
			copy(fusion_extra[i:fusion_extra_count], fusion_extra[i + 1:fusion_extra_count])
			fusion_extra_count -= 1
			fusion_extra[fusion_extra_count] = {}
			return true
		}
	}
	return false
}

fusion_param_named :: proc "contextless" (upper: string) -> (Fusion_Param, bool) {
	for p in Fusion_Param {
		if upper == FUSION_PARAM_NAMES[p] {
			return p, true
		}
	}
	return .Window, false
}

fusion_default :: proc "contextless" () -> Fusion_Settings {
	return Fusion_Settings{method = fusion_method(.Rrf), window = rrf.WINDOW, constant = rrf.CONSTANT, weights = linear.params_default()}
}

fusion_accepts :: proc "contextless" (s: ^Fusion_Settings, p: Fusion_Param) -> bool {
	return p in FUSION_PARAMS_COMMON || (s.method != nil && p in s.method.params)
}

fusion_set :: proc "contextless" (s: ^Fusion_Settings, p: Fusion_Param, value: f64) {
	#partial switch p {
	case .Constant:
		s.constant = value
	case .Alpha:
		s.weights.alpha = value
	case .Beta:
		s.weights.beta = value
	}
	s.given += {p}
}

fusion_check :: proc(s: ^Fusion_Settings) -> string {
	if s.method == nil || s.method.check == nil {
		return ""
	}
	return s.method.check(s)
}

fusion_make :: proc(s: ^Fusion_Settings) -> retrieve.Fusion {
	return retrieve.Fusion{ctx = s, fuse = fusion_fuse}
}

fusion_fuse :: proc(ctx: rawptr, branches: [][]retrieve.Ranked, out: ^[dynamic]retrieve.Ranked) -> retrieve.Error {
	s := (^Fusion_Settings)(ctx)
	if s == nil || s.method == nil || s.method.contribution == nil {
		return .Invalid_Argument
	}
	at := make(map[u32]int, context.temp_allocator)
	for branch, bi in branches {
		for r, rank in branch {
			value := s.method.contribution(s, bi, rank + 1, r.score)
			pos, seen := at[r.doc]
			if !seen {
				pos = len(out)
				at[r.doc] = pos
				if _, e := append(out, retrieve.Ranked{doc = r.doc, score = value if bi == 0 else 0}); e != nil {
					return .Out_Of_Memory
				}
				if bi == 0 {
					continue
				}
			}
			out[pos].score += value
		}
	}
	return .None
}

fusion_explain :: proc(s: ^Fusion_Settings, hit: ^Fusion_Hit) -> retrieve.Explanation {
	if s.method == nil || s.method.explain == nil {
		return {}
	}
	return s.method.explain(s, hit)
}

fusion_merger :: proc "contextless" (s: ^Fusion_Settings) -> string {
	return s.method.merger if s.method != nil else ""
}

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

@(private = "file")
rrf_contribution :: proc(s: ^Fusion_Settings, branch: int, rank: int, score: f64) -> f64 {
	return rrf.contribution(s.constant, rank)
}

@(private = "file")
rrf_explain :: proc(s: ^Fusion_Settings, hit: ^Fusion_Hit) -> retrieve.Explanation {
	text_score := "0 [text: no match]"
	vector_score := "0 [vector: no match]"
	head := fmt.tprintf("Text scorer: %s", hit.scorer)
	tree := fmt.tprintf("Hybrid score (RRF: window=%d, constant=%.2f)", s.window, s.constant)
	text_branch: retrieve.Explanation
	text_branch.text = "text rank = <no match>"
	if hit.text_rank != 0 {
		text_score = fmt.tprintf("1 / (constant %.2f + rank %d)", s.constant, hit.text_rank)
		text_branch = fusion_explanation(fmt.tprintf("text rank = %d", hit.text_rank), fusion_explanation(head, hit.text))
	}
	details := fusion_explanation("vector rank = <no match>")
	if hit.vector_rank != 0 {
		vector_score = fmt.tprintf("1 / (constant %.2f + rank %d)", s.constant, hit.vector_rank)
		details.text = fmt.tprintf("vector rank = %d", hit.vector_rank)
	}
	vector_branch := fusion_explanation(fmt.tprintf("vector branch (%s)", fusion_vector_method(hit)), details)
	return fusion_final(hit, text_score, vector_score, fusion_explanation(tree, text_branch, vector_branch))
}

@(private = "file")
linear_check :: proc(s: ^Fusion_Settings) -> string {
	alpha, beta := .Alpha in s.given, .Beta in s.given
	if alpha != beta {
		return "SEARCH_SYNTAX Missing value for BETA" if alpha else "SEARCH_SYNTAX Missing value for ALPHA"
	}
	return ""
}

@(private = "file")
linear_contribution :: proc(s: ^Fusion_Settings, branch: int, rank: int, score: f64) -> f64 {
	return linear.contribution(linear.weight(s.weights, branch), score)
}

@(private = "file")
linear_explain :: proc(s: ^Fusion_Settings, hit: ^Fusion_Hit) -> retrieve.Explanation {
	alpha, beta := s.weights.alpha, s.weights.beta
	text_score := "0 [text: no match]"
	vector_score := "0 [vector: no match]"
	method := fusion_vector_method(hit)
	head := fmt.tprintf("Text scorer: %s", hit.scorer)
	tree := fmt.tprintf("Hybrid score (LINEAR: alpha=%.4f, beta=%.4f, window=%d)", alpha, beta, s.window)
	text_branch: retrieve.Explanation
	text_branch.text = "text contribution = <no match>"
	if hit.text_rank != 0 {
		text_score = fmt.tprintf("%.4f * %.4f", alpha, hit.text_score)
		text_branch = fusion_explanation(fmt.tprintf("text contribution = %s = %.4f", text_score, alpha * hit.text_score),
			fusion_explanation(head, fusion_explanation(fmt.tprintf("normalized text score = %.4f", hit.text_score)), hit.text))
	}
	details := fusion_explanation("vector contribution = <no match>")
	vector_branch := fusion_explanation(fmt.tprintf("vector branch (%s)", method), details)
	if hit.vector_rank != 0 {
		vector_score = fmt.tprintf("%.4f * %.4f", beta, hit.vector_score)
		vector_branch = fusion_explanation(fmt.tprintf("vector branch (%s)", method),
			fusion_explanation(fmt.tprintf("vector contribution = %s = %.4f", vector_score, beta * hit.vector_score)),
			fusion_explanation(fmt.tprintf("normalized vector score = %.4f", hit.vector_score)))
	}
	return fusion_final(hit, text_score, vector_score, fusion_explanation(tree, text_branch, vector_branch))
}
