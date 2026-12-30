package ftindex

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import ftq "../ftquery"
import "../doctable"
import "../flatindex"
import "../label"
import "../numindex"
import "../postings"
import "../prefix"
import "../retrieve"
import "../roaring"
import "../tagindex"
import "../termdict"
import "../termstats"
import "../text"

Matcher_Kind :: enum u8 {
	Prefix,
	Suffix,
	Infix,
	Wildcard,
	Fuzzy_1,
	Fuzzy_2,
	Fuzzy_3,
}

Matchers :: [Matcher_Kind]^termdict.Matcher

Execute_Options :: struct {
	scorer:        ^retrieve.Scorer,
	scorer_kind:   Scorer_Kind,
	tanh_factor:   f64,
	payload:       string,
	explain_scores: bool,
	slop:          Maybe(int),
	in_order:      bool,
	limit:         Maybe(int),
	visibility:    ^label.Visibility,
	unscored_tags: bool,
	track_matches: bool,
	matchers:      ^Matchers,
	expansions:    Maybe(int),
	minimum_pattern: Maybe(int),
	builtin_patterns: bool,
	unscored_wildcard: bool,
	view:          ^Execution_View,
	unscored:      bool,
	ordered:       bool,
	order_field:   int,
	order_desc:    bool,
	order_skip:    int,
	order_ties:    bool,
}

ORDER_WALK_SHARE :: 64

ORDER_WALK_SLACK :: 1024

ORDER_MARK_SHARE :: 1024

Execute_Work :: enum {
	Scored,
	Marked,
	Counted,
	Walked,
	Ordered,
	Unordered,
	Ranged,
	Sorted,
}

@(thread_local)
execute_work: [Execute_Work]int

execute_note :: #force_inline proc "contextless" (kind: Execute_Work, n := 1) {
	when ODIN_TEST {
		execute_work[kind] += n
	}
}

Walk_Work :: struct {
	execute: [Execute_Work]int,
	flat:    [flatindex.Work_Kind]int,
}

walk_work_take :: proc "contextless" () -> (taken: Walk_Work) {
	taken = Walk_Work{execute_work, flatindex.work}
	execute_work = {}
	flatindex.work = {}
	return
}

walk_work_carry :: proc "contextless" (w: Walk_Work) {
	for n, kind in w.execute {
		execute_work[kind] += n
	}
	for n, kind in w.flat {
		flatindex.work[kind] += n
	}
}

Hit :: struct {
	doc:      u32,
	score:    f64,
	distance: f64,
}

Yield :: struct {
	alias: string,
	field: int,
	hits:  []Vector_Hit,
}

Result :: struct {
	hits:      [dynamic]Hit,
	total:     int,
	knn:       bool,
	knn_field: int,
	knn_alias: string,
	yields:    [dynamic]Yield,
	truncated: bool,
	ordered:   bool,
	matches:   map[u32][]string,
	explanations: map[u32]retrieve.Explanation,
	arena:     mem.Dynamic_Arena,
	allocator: runtime.Allocator,
}

result_destroy :: proc(r: ^Result) {
	delete(r.hits)
	delete(r.yields)
	mem.dynamic_arena_destroy(&r.arena)
	r^ = {}
}

result_settle :: proc(r: ^Result) {
	if len(r.yields) == 0 && len(r.matches) == 0 && len(r.explanations) == 0 {
		mem.dynamic_arena_free_all(&r.arena)
	}
}

Built :: struct {
	cursor:     ^retrieve.Cursor,
	positional: bool,
}

NONE_BUILT :: Built{}

Builder :: struct {
	ix:        ^Index,
	q:         ^ftq.Query,
	parsed:    ^ftq.Parsed,
	opts:      ^Execute_Options,
	scorer:    ^retrieve.Scorer,
	a:         mem.Allocator,
	deleted:   ^roaring.Bitmap,
	err:       Error,
	query_err: ftq.Error,
	result:    ^Result,
	knn:       ^Knn_Cursor,
	slop:      int,
	limit:     int,
	expand:    int,
	custom:    bool,
	walk:      ^numindex.Index,
	ranged:    bool,
	range_lo:  numindex.Bound,
	range_hi:  numindex.Bound,
}

RANGE_WALK_SHARE :: 4

fail :: proc(b: ^Builder, e: Error) {
	if b.err == .None {
		b.err = e
	}
}

mask_fields :: proc "contextless" (mask: ftq.Field_Mask) -> postings.Fields {
	if mask == ftq.ALL_FIELDS {
		return 0
	}
	return postings.Fields(mask)
}

term_built :: proc(b: ^Builder, id: termdict.Id, mask: ftq.Field_Mask, weight: f64) -> Built {
	if int(id) >= len(b.ix.lists) || b.ix.lists[id] == nil {
		return NONE_BUILT
	}
	deleted := b.deleted
	dirty := b.ix.tracked && roaring.contains(&b.ix.dirty, u32(id))
	if dirty {
		deleted = &b.ix.docs.deleted
	}
	if mask != ftq.ALL_FIELDS {
		wanted := mask_fields(mask)
		fields := b.ix.term_fields[id]
		if fields & wanted != 0 && dirty && len(b.ix.text_fields) > 1 {
			fields = live_fields(b.ix.lists[id], deleted, wanted, b.a)
		}
		if fields & wanted == 0 {
			return NONE_BUILT
		}
	}
	n, present := term_frequency_in_view(b, TEXT_DICTIONARY, term_dictionary(b.ix, TEXT_DICTIONARY), id)
	if !present {
		return NONE_BUILT
	}
	tc := new(retrieve.Term_Cursor, b.a)
	retrieve.term_cursor_init(tc, b.ix.lists[id], deleted, mask_fields(mask), retrieve.leaf(.Term, weight), postings.ALL_FIELDS, b.a)
	if b.ix.tracked {
		tc.cost = termstats.term_total(&b.ix.stats, u32(id))
	}
	retrieve.prepare(b.scorer, &tc.leaf, n)
	if b.opts.track_matches || b.opts.explain_scores {
		tc.match, _ = termdict.text(&b.ix.terms, id)
	}
	return Built{cursor = tc, positional = true}
}

term_lookup :: proc(b: ^Builder, s: string, mask: ftq.Field_Mask, weight: f64) -> Built {
	id, found := termdict.lookup_shared(&b.ix.terms, s)
	if !found {
		return NONE_BUILT
	}
	return term_built(b, id, mask, weight)
}

all_docs :: proc(b: ^Builder, kind: retrieve.Leaf_Kind) -> Built {
	bc := new(retrieve.Bitmap_Cursor, b.a)
	retrieve.bitmap_cursor_init(bc, &b.ix.docs.live, nil, retrieve.leaf(kind))
	if b.opts.explain_scores && kind == .Wildcard {
		bc.match = "*"
	}
	retrieve.prepare(b.scorer, &bc.leaf, 0)
	return Built{cursor = bc}
}

tag_value_built :: proc(b: ^Builder, field: int, id: termdict.Id, weight: f64) -> Built {
	t := b.ix.slots[field].tag
	bm := tagindex.bitmap(&t.values, id)
	if bm == nil || roaring.is_empty(bm) {
		return NONE_BUILT
	}
	n, present := term_frequency_in_view(b, field, term_dictionary(b.ix, field), id)
	if !present {
		return NONE_BUILT
	}
	kind := retrieve.Leaf_Kind.Filter if b.opts.unscored_tags else retrieve.Leaf_Kind.Tag
	bc := new(retrieve.Bitmap_Cursor, b.a)
	retrieve.bitmap_cursor_init(bc, bm, b.deleted, retrieve.leaf(kind, weight))
	retrieve.prepare(b.scorer, &bc.leaf, n)
	if b.opts.track_matches || b.opts.explain_scores {
		dictionary := term_dictionary(b.ix, field)
		bc.match, _ = termdict.text(dictionary.dict, id)
	}
	return Built{cursor = bc}
}

matcher_for :: proc(b: ^Builder, kind: ftq.Node_Kind, distance: int, stats: ^termstats.Stats) -> ^termdict.Matcher {
	mk: Matcher_Kind
	#partial switch kind {
	case .Prefix:
		mk = .Prefix
	case .Suffix:
		mk = .Suffix
	case .Infix:
		mk = .Infix
	case .Wildcard_Pattern:
		mk = .Wildcard
	case .Fuzzy:
		mk = .Fuzzy_1 if distance <= 1 else (.Fuzzy_2 if distance == 2 else .Fuzzy_3)
	}
	if b.opts.matchers != nil && b.opts.matchers[mk] != nil {
		return b.opts.matchers[mk]
	}
	if mk == .Prefix {
		p := new(prefix.Params, b.a)
		p^ = prefix.params_default()
		if b.opts.visibility != nil {
			p^ = prefix.params_visible(stats, b.opts.visibility)
		}
		m := new(termdict.Matcher, b.a)
		m^ = prefix.matcher(p)
		return m
	}
	return nil
}

expand_pattern :: proc(b: ^Builder, n: ^ftq.Node, field: int) -> []termdict.Id {
	if b.opts.builtin_patterns || (n.kind == .Prefix && view_indexes(b.opts) != nil && (b.opts.matchers == nil || b.opts.matchers[.Prefix] == nil)) {
		return merged_pattern(b, n, field)
	}
	source := term_dictionary(b.ix, field)
	m := matcher_for(b, n.kind, n.distance, source.stats)
	if m == nil {
		fail(b, .Unsupported)
		return nil
	}
	ids := make([dynamic]termdict.Id, b.a)
	truncated, e := termdict.expand(m, source.dict, n.text, b.expand, &ids)
	if e != .None {
		fail(b, .Out_Of_Memory)
		return nil
	}
	if truncated {
		b.result.truncated = true
	}
	return ids[:]
}

trie_matches :: proc(b: ^Builder, term: string) -> bool {
	buf := make([dynamic]u8, 0, len(term), b.a)
	text.trie_form(transmute([]u8)term, &buf)
	return string(buf[:]) == term
}

union_built :: proc(b: ^Builder, parts: []^retrieve.Cursor, weight: f64, mode: retrieve.Union_Mode, positional: bool) -> Built {
	if len(parts) == 0 {
		return NONE_BUILT
	}
	if len(parts) == 1 {
		return Built{cursor = parts[0], positional = positional}
	}
	u := new(retrieve.Union, b.a)
	if retrieve.union_init(u, parts, weight, mode, b.a) != .None {
		fail(b, .Out_Of_Memory)
		return NONE_BUILT
	}
	return Built{cursor = u, positional = positional}
}

text_pattern :: proc(b: ^Builder, n: ^ftq.Node) -> Built {
	ids := expand_pattern(b, n, TEXT_DICTIONARY)
	parts := make([dynamic]^retrieve.Cursor, b.a)
	for id in ids {
		t, _ := termdict.text(&b.ix.terms, id)
		if !trie_matches(b, t) {
			continue
		}
		built := term_built(b, id, n.mask, 1)
		if built.cursor != nil {
			append(&parts, built.cursor)
		}
	}
	return union_built(b, parts[:], n.weight, .First, true)
}

tag_text :: proc(b: ^Builder, id: ftq.Node_Id) -> (value: string, ok: bool) {
	n := ftq.node_get(b.q, id)
	#partial switch n.kind {
	case .Token:
		return n.text, true
	case .Intersect:
		sb := strings.builder_make(b.a)
		for child, i in n.children {
			s, sok := tag_text(b, child)
			if !sok {
				return "", false
			}
			if i > 0 {
				strings.write_byte(&sb, ' ')
			}
			strings.write_string(&sb, s)
		}
		return strings.to_string(sb), true
	}
	return "", false
}

tag_node :: proc(b: ^Builder, n: ^ftq.Node) -> Built {
	if n.field < 0 {
		return NONE_BUILT
	}
	slot := &b.ix.slots[n.field]
	t := slot.tag
	if t == nil {
		return NONE_BUILT
	}
	parts := make([dynamic]^retrieve.Cursor, b.a)
	for child in n.children {
		c := ftq.node_get(b.q, child)
		#partial switch c.kind {
		case .Token, .Intersect:
			value, ok := tag_text(b, child)
			if !ok {
				continue
			}

			vid, found := termdict.lookup_shared(&t.values.values, value)
			if !found {
				continue
			}
			built := tag_value_built(b, n.field, vid, n.weight)
			if built.cursor != nil {
				append(&parts, built.cursor)
			}
		case .Prefix, .Suffix, .Infix, .Wildcard_Pattern, .Fuzzy:
			ids := expand_pattern(b, c, n.field)
			if b.err != .None {
				return NONE_BUILT
			}
			group := make([dynamic]^retrieve.Cursor, b.a)
			for vid in ids {
				built := tag_value_built(b, n.field, vid, n.weight)
				if built.cursor != nil {
					append(&group, built.cursor)
				}
			}
			g := union_built(b, group[:], 1, .First, false)
			if g.cursor != nil {
				append(&parts, g.cursor)
			}
		}
	}
	return union_built(b, parts[:], n.weight, .Sum, false)
}

INDEXEMPTY_MESSAGE :: "Use `INDEXEMPTY` in field creation in order to index and query for empty strings"

numeric_node :: proc(b: ^Builder, n: ^ftq.Node) -> Built {
	if n.field < 0 || b.ix.slots[n.field].numbers == nil {
		return NONE_BUILT
	}
	lo, hi := range_bounds(n.min, n.max, n.min_open, n.max_open)
	docs := make([dynamic]u32, b.a)
	if numindex.range_docs(b.ix.slots[n.field].numbers, lo, hi, &docs) != .None {
		fail(b, .Out_Of_Memory)
		return NONE_BUILT
	}
	if len(docs) == 0 {
		return NONE_BUILT
	}
	ac := new(retrieve.Array_Cursor, b.a)
	retrieve.array_cursor_init(ac, docs[:], b.deleted, value_filter_leaf(b))
	return Built{cursor = ac}
}

value_filter_leaf :: proc(b: ^Builder) -> retrieve.Leaf {
	if b.custom {
		return retrieve.leaf(.Filter)
	}
	return {kind = .Value, weight = 1, prepared = 1}
}

missing_node :: proc(b: ^Builder, n: ^ftq.Node) -> Built {
	if n.field < 0 {
		return NONE_BUILT
	}
	bm := &b.ix.slots[n.field].missing
	if roaring.is_empty(bm) {
		return NONE_BUILT
	}
	bc := new(retrieve.Bitmap_Cursor, b.a)
	retrieve.bitmap_cursor_init(bc, bm, b.deleted, retrieve.leaf(.Filter))
	return Built{cursor = bc}
}

phrase_node :: proc(b: ^Builder, n: ^ftq.Node) -> Built {
	parts := make([dynamic]^retrieve.Cursor, b.a)
	for child in n.children {
		c := ftq.node_get(b.q, child)
		if c.kind != .Token {
			return NONE_BUILT
		}
		built := term_lookup(b, c.text, c.mask, c.weight)
		if built.cursor == nil {
			return NONE_BUILT
		}
		append(&parts, built.cursor)
	}
	if len(parts) == 0 {
		return NONE_BUILT
	}
	if len(parts) == 1 && n.weight == 1 {
		return Built{cursor = parts[0], positional = true}
	}
	slop := n.slop if n.slop >= 0 else 0
	p := new(retrieve.Phrase, b.a)
	if retrieve.phrase_init(p, parts[:], slop, true, n.weight, false, b.a) != .None {
		fail(b, .Out_Of_Memory)
		return NONE_BUILT
	}
	return Built{cursor = p, positional = true}
}

Window :: struct {
	using base: retrieve.Cursor,
	inner:      ^retrieve.Cursor,
	parts:      []^retrieve.Cursor,
	slop:       int,
	in_order:   bool,
	lists:      [][dynamic]u32,
	views:      [][]u32,
	heads:      []int,
	merged:     [dynamic]u32,
}

window_accepts :: proc(w: ^Window, d: u32) -> bool {
	k := 0
	for p in w.parts {
		if p.doc != d {
			continue
		}
		clear(&w.lists[k])
		if !retrieve.positions(p, &w.lists[k]) || len(w.lists[k]) == 0 {
			continue
		}
		w.views[k] = w.lists[k][:]
		k += 1
	}
	if k < 2 {
		return true
	}
	if w.in_order {
		return retrieve.ordered_window(w.views[:k], w.slop)
	}
	return retrieve.unordered_window(w.views[:k], w.slop, w.heads[:k])
}

window_settle :: proc(w: ^Window, d: u32) -> u32 {
	d := d
	for d != retrieve.END {
		if window_accepts(w, d) {
			w.doc = d
			return d
		}
		d = retrieve.next(w.inner)
	}
	w.doc = retrieve.END
	return retrieve.END
}

WINDOW_OPS := retrieve.Ops {
	next = proc(c: ^retrieve.Cursor) -> u32 {
		w := (^Window)(c)
		if w.doc == retrieve.END {
			return retrieve.END
		}
		return window_settle(w, retrieve.next(w.inner))
	},
	advance = proc(c: ^retrieve.Cursor, target: u32) -> u32 {
		w := (^Window)(c)
		if w.doc != 0 && w.doc >= target {
			return w.doc
		}
		return window_settle(w, retrieve.advance(w.inner, target))
	},
	score = proc(c: ^retrieve.Cursor, s: ^retrieve.Scoring) -> f64 {
		w := (^Window)(c)
		return retrieve.score(w.inner, s)
	},
	positions = proc(c: ^retrieve.Cursor, out: ^[dynamic]u32) -> bool {
		w := (^Window)(c)
		return merged_positions(w.parts, w.doc, out)
	},
}

merged_positions :: proc(parts: []^retrieve.Cursor, d: u32, out: ^[dynamic]u32) -> bool {
	start := len(out)
	found := false
	for p in parts {
		if p.doc != d {
			continue
		}
		if retrieve.positions(p, out) {
			found = true
		}
	}
	if !found {
		return false
	}
	tail := out[start:]
	retrieve.sort_u32(tail)
	n := 0
	for i in 0 ..< len(tail) {
		if i == 0 || tail[i] != tail[n - 1] {
			tail[n] = tail[i]
			n += 1
		}
	}
	resize(out, start + n)
	return true
}

Merged :: struct {
	using base: retrieve.Cursor,
	inner:      ^retrieve.Cursor,
	parts:      []^retrieve.Cursor,
}

MERGED_OPS := retrieve.Ops {
	next = proc(c: ^retrieve.Cursor) -> u32 {
		m := (^Merged)(c)
		m.doc = retrieve.next(m.inner)
		return m.doc
	},
	advance = proc(c: ^retrieve.Cursor, target: u32) -> u32 {
		m := (^Merged)(c)
		m.doc = retrieve.advance(m.inner, target)
		return m.doc
	},
	score = proc(c: ^retrieve.Cursor, s: ^retrieve.Scoring) -> f64 {
		m := (^Merged)(c)
		return retrieve.score(m.inner, s)
	},
	positions = proc(c: ^retrieve.Cursor, out: ^[dynamic]u32) -> bool {
		m := (^Merged)(c)
		return merged_positions(m.parts, m.doc, out)
	},
}

window_make :: proc(b: ^Builder, inner: ^retrieve.Cursor, parts: []^retrieve.Cursor, slop: int, in_order: bool) -> ^Window {
	w := new(Window, b.a)
	w.base = retrieve.Cursor{doc = 0, cost = inner.cost, estimate = inner.estimate, ops = &WINDOW_OPS}
	w.inner = inner
	w.parts = parts
	w.slop = slop
	w.in_order = in_order
	w.lists = make([][dynamic]u32, len(parts), b.a)
	for &l in w.lists {
		l = make([dynamic]u32, 0, 8, b.a)
	}
	w.views = make([][]u32, len(parts), b.a)
	w.heads = make([]int, len(parts), b.a)
	return w
}

intersect_node :: proc(b: ^Builder, id: ftq.Node_Id) -> Built {
	n := ftq.node_get(b.q, id)
	required := make([dynamic]^retrieve.Cursor, b.a)
	optional := make([dynamic]^retrieve.Cursor, b.a)
	negative := make([dynamic]^retrieve.Cursor, b.a)
	positional := make([dynamic]^retrieve.Cursor, b.a)
	held := ftq.NO_NODE
	for child in n.children {
		c := ftq.node_get(b.q, child)
		if held == ftq.NO_NODE && b.walk != nil && id == b.parsed.query.root && walk_range(b, c) {
			held = child
			continue
		}
		#partial switch c.kind {
		case .Not:
			if len(c.children) == 0 {
				continue
			}
			built := build(b, c.children[0])
			if b.err != .None {
				return NONE_BUILT
			}
			if built.cursor != nil {
				append(&negative, built.cursor)
			}
		case .Optional:
			if len(c.children) == 0 {
				continue
			}
			built := build(b, c.children[0])
			if b.err != .None {
				return NONE_BUILT
			}
			if built.cursor != nil {
				built.cursor.estimate = f64(max(doctable.max_id(&b.ix.docs), 1))
				append(&optional, built.cursor)
				if built.positional {
					append(&positional, built.cursor)
				}
			}
		case:
			built := build(b, child)
			if b.err != .None {
				return NONE_BUILT
			}
			if built.cursor == nil {
				return NONE_BUILT
			}
			append(&required, built.cursor)
			if built.positional {
				append(&positional, built.cursor)
			}
		}
	}
	if held != ftq.NO_NODE {
		c := ftq.node_get(b.q, held)
		lo, hi := range_bounds(c.min, c.max, c.min_open, c.max_open)
		least := u64(max(doctable.max_id(&b.ix.docs), 1))
		for cursor, at in required {
			least = cursor.cost if at == 0 else min(least, cursor.cost)
		}
		if u64(range_span(b.walk, lo, hi)) * RANGE_WALK_SHARE >= least && mark_worth(b, f64(least)) {
			b.ranged, b.range_lo, b.range_hi = true, lo, hi
		} else {
			built := build(b, held)
			if b.err != .None || built.cursor == nil {
				return NONE_BUILT
			}
			append(&required, built.cursor)
		}
	}
	if len(required) == 0 {
		base := all_docs(b, .Filter)
		append(&required, base.cursor)
	}
	core: ^retrieve.Cursor
	single := len(required) == 1 && len(optional) == 0
	if single {
		core = required[0]
	} else {
		ix := new(retrieve.Intersection, b.a)
		if retrieve.intersection_init(ix, required[:], optional[:], n.weight, .Auto, b.a) != .None {
			fail(b, .Out_Of_Memory)
			return NONE_BUILT
		}
		if b.opts.explain_scores {
			ix.trace_optional = optional[:]
		}
		core = ix
	}
	slop := n.slop if n.slop >= 0 else b.slop
	in_order := n.in_order || b.opts.in_order
	if len(positional) >= 2 && (slop >= 0 || in_order) {
		core = window_make(b, core, positional[:], slop, in_order)
	} else if len(positional) >= 1 && core.ops.positions == nil {
		m := new(Merged, b.a)
		m.base = retrieve.Cursor{doc = 0, cost = core.cost, estimate = core.estimate, ops = &MERGED_OPS}
		m.inner = core
		m.parts = positional[:]
		core = m
	}
	if len(negative) > 0 {
		exclude := negative[0]
		if len(negative) > 1 {
			u := new(retrieve.Union, b.a)
			if retrieve.union_init(u, negative[:], 1, .Sum, b.a) != .None {
				fail(b, .Out_Of_Memory)
				return NONE_BUILT
			}
			exclude = u
		}
		x := new(retrieve.Difference, b.a)
		retrieve.difference_init(x, core, exclude)
		if b.opts.explain_scores || legacy_scorer(b.opts.scorer_kind) {
			x.trace_excluded, x.trace_flatten, x.trace_weight = len(negative), !single, n.weight
		}
		return Built{cursor = x, positional = len(positional) > 0}
	}
	return Built{cursor = core, positional = len(positional) > 0}
}

not_node :: proc(b: ^Builder, n: ^ftq.Node) -> Built {
	base := all_docs(b, .Filter)
	if len(n.children) == 0 {
		return base
	}
	child := build(b, n.children[0])
	if b.err != .None {
		return NONE_BUILT
	}
	if child.cursor == nil {
		return base
	}
	x := new(retrieve.Difference, b.a)
	retrieve.difference_init(x, base.cursor, child.cursor)
	return Built{cursor = x}
}

optional_node :: proc(b: ^Builder, n: ^ftq.Node) -> Built {
	base := all_docs(b, .Filter)
	if len(n.children) == 0 {
		return base
	}
	child := build(b, n.children[0])
	if b.err != .None {
		return NONE_BUILT
	}
	if child.cursor == nil {
		return base
	}
	ix := new(retrieve.Intersection, b.a)
	opt := make([]^retrieve.Cursor, 1, b.a)
	opt[0] = child.cursor
	req := make([]^retrieve.Cursor, 1, b.a)
	req[0] = base.cursor
	if retrieve.intersection_init(ix, req, opt, 1, .Auto, b.a) != .None {
		fail(b, .Out_Of_Memory)
		return NONE_BUILT
	}
	if b.opts.explain_scores {
		ix.trace_optional = opt
	}
	return Built{cursor = ix}
}

union_node :: proc(b: ^Builder, n: ^ftq.Node) -> Built {
	parts := make([dynamic]^retrieve.Cursor, b.a)
	positional := true
	for child in n.children {
		built := build(b, child)
		if b.err != .None {
			return NONE_BUILT
		}
		if built.cursor == nil {
			continue
		}
		append(&parts, built.cursor)
		positional = positional && built.positional
	}
	return union_built(b, parts[:], n.weight, .Sum, positional)
}

build :: proc(b: ^Builder, id: ftq.Node_Id) -> Built {
	if !check_deadline(b) {
		return NONE_BUILT
	}
	if id == ftq.NO_NODE || b.err != .None {
		return NONE_BUILT
	}
	n := ftq.node_get(b.q, id)
	switch n.kind {
	case .Null:
		return NONE_BUILT
	case .Token:
		return term_lookup(b, n.text, n.mask, n.weight)
	case .Phrase:
		return phrase_node(b, n)
	case .Union:
		return union_node(b, n)
	case .Intersect:
		return intersect_node(b, id)
	case .Not:
		return not_node(b, n)
	case .Optional:
		return optional_node(b, n)
	case .Prefix, .Suffix, .Infix, .Wildcard_Pattern, .Fuzzy:
		return text_pattern(b, n)
	case .Numeric:
		return numeric_node(b, n)
	case .Tag:
		return tag_node(b, n)
	case .Wildcard:
		return all_docs(b, .Filter if b.opts.unscored_wildcard else .Wildcard)
	case .Missing:
		return missing_node(b, n)
	case .Vector:
		return vector_node(b, id)
	case .Geo:
		return geo_node(b, n)
	case .Geoshape:
		fail(b, .Unsupported)
		return NONE_BUILT
	}
	return NONE_BUILT
}

document_of :: proc(ix: ^Index, id: u32) -> (retrieve.Document, bool) {
	d := doctable.get(&ix.docs, id)
	if d == nil {
		return {}, false
	}
	return scoring_document(d, id), true
}

visible_doc :: proc(ix: ^Index, v: ^label.Visibility, id: u32) -> bool {
	if v == nil {
		return true
	}
	d := doctable.get(&ix.docs, id)
	return d != nil && label.visible(v, d.label)
}

collection_of :: proc(ix: ^Index, v: ^label.Visibility) -> retrieve.Collection {
	t := termstats.totals(&ix.stats) if v == nil else termstats.totals_visible(&ix.stats, v)
	return retrieve.Collection{documents = t.documents, total_length = t.total_length}
}

Session :: struct {
	params: Scorer_State,
	scorer: retrieve.Scorer,
}

builder_init :: proc(b: ^Builder, ix: ^Index, parsed: ^ftq.Parsed, opts: ^Execute_Options, session: ^Session, result: ^Result) {
	b^ = Builder{ix = ix, parsed = parsed, opts = opts, result = result}
	b.q = &parsed.query if parsed != nil else nil
	b.a = mem.dynamic_arena_allocator(&result.arena)
	if opts.scorer != nil {
		b.scorer = opts.scorer
		b.custom = true
	} else if make_scorer := scorer_custom(opts.scorer_kind); make_scorer != nil {
		session.scorer = make_scorer(opts.tanh_factor, b.a)
		b.scorer = &session.scorer
		b.custom = true
	} else {
		session.scorer = scorer_init(&session.params, opts.scorer_kind, opts.tanh_factor)
		b.scorer = &session.scorer
	}
	b.deleted = nil if ix.tracked else &ix.docs.deleted
	b.slop = opts.slop.? or_else -1
	b.limit = opts.limit.? or_else -1
	b.expand = opts.expansions.? or_else prefix.LIMIT
	retrieve.begin(b.scorer, view_collection(ix, opts))
}

result_init :: proc(r: ^Result, allocator: runtime.Allocator) {
	r^ = Result{allocator = allocator, knn_field = -1}
	mem.dynamic_arena_init(&r.arena, allocator, allocator)
	r.hits = make([dynamic]Hit, allocator)
	r.yields = make([dynamic]Yield, allocator)
}

execute :: proc(ix: ^Index, parsed: ^ftq.Parsed, options: Execute_Options, allocator := context.allocator) -> (result: Result, err: Error, query_err: ftq.Error) {
	opts := options
	result_init(&result, allocator)
	indexes := view_indexes(&opts)
	if !view_includes(indexes, ix) {
		return result, .None, {}
	}
	if execution_timed_out(&opts) {
		return result, .Timeout, {}
	}
	if !view_has_live_counts(indexes, opts.visibility) {
		return result, .Unsupported, {}
	}
	if parsed == nil || parsed.query.root == ftq.NO_NODE {
		return result, .None, {}
	}
	session: Session
	b: Builder
	builder_init(&b, ix, parsed, &opts, &session, &result)
	if !validate_tree(&b, parsed.query.root) {
		return result, b.err, b.query_err
	}
	screened := execution_screened(&opts)
	if !screened {
		b.walk = order_walk(&b)
	}
	root: Built
	if top := ftq.node_get(b.q, parsed.query.root); b.walk != nil && walk_range(&b, top) {
		b.range_lo, b.range_hi = range_bounds(top.min, top.max, top.min_open, top.max_open)
		b.ranged = mark_worth(&b, f64(range_span(b.walk, b.range_lo, b.range_hi)))
	}
	if b.ranged {
		root = all_docs(&b, .Filter)
	} else {
		root = build(&b, parsed.query.root)
	}
	if !check_deadline(&b) {
		return result, b.err, b.query_err
	}
	if root.cursor == nil {
		return result, .None, {}
	}
	re, rqe := run_root(&b, root.cursor)
	if re == .None && screened {
		re = order_hits(ix, parsed, &opts, &result, b.a)
	}
	return result, re, rqe
}

order_walk :: proc(b: ^Builder) -> ^numindex.Index {
	if !b.opts.ordered || !b.opts.unscored || b.opts.explain_scores || b.opts.track_matches {
		return nil
	}
	for node in b.q.nodes {
		if node.kind == .Vector {
			return nil
		}
	}
	return order_numbers(b)
}

order_numbers :: proc(b: ^Builder) -> ^numindex.Index {
	field := b.opts.order_field
	if !b.opts.ordered || b.limit <= 0 || field < 0 || field >= len(b.ix.slots) {
		return nil
	}
	f := &b.ix.definition.fields[field]
	s := &b.ix.slots[field]
	if f.kind != .Numeric || f.no_index || s.loose {
		return nil
	}
	return s.numbers
}

walk_range :: proc(b: ^Builder, n: ^ftq.Node) -> bool {
	return n.kind == .Numeric && n.field == b.opts.order_field && !math.is_nan(n.min) && !math.is_nan(n.max)
}

range_span :: proc(numbers: ^numindex.Index, lo, hi: numindex.Bound) -> int {
	if len(numbers.leaves) == 0 {
		return 0
	}
	first := numindex.leaf_for(numbers, numindex.Entry{value = lo.value, doc = 0})
	last := numindex.leaf_for(numbers, numindex.Entry{value = hi.value, doc = max(u32)})
	span := 0
	for at in first ..= last {
		span += len(numbers.leaves[at].entries)
	}
	return span
}

run_ranged :: proc(b: ^Builder, numbers: ^numindex.Index, words: []u64) -> (err: Error, query_err: ftq.Error) {
	r := b.result
	lo, hi := b.range_lo, b.range_hi
	skip := max(b.opts.order_skip, 0)
	desc := b.opts.order_desc
	leaves := numbers.leaves[:]
	total := 0
	if len(leaves) != 0 {
		first := numindex.leaf_for(numbers, numindex.Entry{value = lo.value, doc = 0})
		last := numindex.leaf_for(numbers, numindex.Entry{value = hi.value, doc = max(u32)})
		for step in 0 ..= last - first {
			entries := leaves[last - step if desc else first + step].entries[:]
			execute_note(.Walked, len(entries))
			for k in 0 ..< len(entries) {
				e := entries[len(entries) - 1 - k if desc else k]
				if !numindex.above_low(e.value, lo) || !numindex.below_high(e.value, hi) || words[e.doc >> 6] & (u64(1) << (e.doc & 63)) == 0 {
					continue
				}
				total += 1
				if total > skip && total <= b.limit {
					if _, full := append(&r.hits, Hit{doc = e.doc, score = e.value, distance = math.nan_f64()}); full != nil {
						return .Out_Of_Memory, {}
					}
				}
			}
			if !check_deadline(b) {
				return .Timeout, {}
			}
		}
	}
	r.total = total
	r.ordered = true
	execute_note(.Ordered)
	execute_note(.Ranged)
	return .None, {}
}

order_bounds :: proc(b: ^Builder) -> (lo, hi: numindex.Bound, bounded: bool) {
	root := ftq.node_get(b.q, b.parsed.query.root)
	field := b.opts.order_field
	if root.kind == .Numeric && root.field == field {
		lo, hi = range_bounds(root.min, root.max, root.min_open, root.max_open)
		return lo, hi, !math.is_nan(lo.value) && !math.is_nan(hi.value)
	}
	if root.kind != .Intersect {
		return
	}
	for child in root.children {
		n := ftq.node_get(b.q, child)
		if n.kind == .Numeric && n.field == field {
			lo, hi = range_bounds(n.min, n.max, n.min_open, n.max_open)
			return lo, hi, !math.is_nan(lo.value) && !math.is_nan(hi.value)
		}
	}
	return
}

whole_bitmap :: proc(b: ^Builder, root: ^retrieve.Cursor) -> ^roaring.Bitmap {
	if root.ops != &retrieve.BITMAP_OPS || root.doc != 0 || b.opts.visibility != nil {
		return nil
	}
	if view := b.opts.view; view != nil && view.accept != nil {
		return nil
	}
	bc := (^retrieve.Bitmap_Cursor)(root)
	if bc.deleted != nil || bc.iterator.started {
		return nil
	}
	return bc.iterator.bitmap
}

mark_worth :: proc(b: ^Builder, candidates: f64) -> bool {
	return candidates * ORDER_MARK_SHARE >= f64(doctable.max_id(&b.ix.docs))
}

count_candidates :: proc(b: ^Builder, root: ^retrieve.Cursor) -> (total: int) {
	ix := b.ix
	if bitmap := whole_bitmap(b, root); bitmap != nil {
		total = roaring.cardinality(bitmap) if bitmap == &ix.docs.live else roaring.and_count(bitmap, &ix.docs.live)
		execute_note(.Counted, total)
		return
	}
	for check_deadline(b) {
		d := retrieve.next(root)
		if d == retrieve.END {
			break
		}
		if execution_accepts(ix, b.opts, d, doctable.get(&ix.docs, d)) {
			total += 1
		}
	}
	execute_note(.Marked, total)
	return
}

mark_candidates :: proc(b: ^Builder, root: ^retrieve.Cursor) -> (words: []u64, total: int, err: Error) {
	ix := b.ix
	size := (int(doctable.max_id(&ix.docs) >> 16) + 1) * roaring.BITSET_WORDS
	failed: runtime.Allocator_Error
	words, failed = make([]u64, size, b.a)
	if failed != nil {
		return nil, 0, .Out_Of_Memory
	}
	if bitmap := whole_bitmap(b, root); bitmap != nil {
		roaring.fill_words(bitmap, words)
		if bitmap != &ix.docs.live {
			live: []u64
			live, failed = make([]u64, size, b.a)
			if failed != nil {
				return nil, 0, .Out_Of_Memory
			}
			roaring.fill_words(&ix.docs.live, live)
			for &word, at in words {
				word &= live[at]
			}
		}
		words[0] &~= 1
		total = roaring.words_count(words)
		execute_note(.Counted, total)
		return words, total, .None
	}
	for check_deadline(b) {
		d := retrieve.next(root)
		if d == retrieve.END {
			break
		}
		if !execution_accepts(ix, b.opts, d, doctable.get(&ix.docs, d)) {
			continue
		}
		words[d >> 6] |= u64(1) << (d & 63)
		total += 1
	}
	execute_note(.Marked, total)
	return words, total, .None
}

run_ordered :: proc(b: ^Builder, root: ^retrieve.Cursor, numbers: ^numindex.Index) -> (err: Error, query_err: ftq.Error) {
	r := b.result
	words, total, failed := mark_candidates(b, root)
	if failed != .None {
		return failed, {}
	}
	if !check_deadline(b) {
		return .Timeout, {}
	}
	if b.ranged {
		return run_ranged(b, numbers, words)
	}
	r.total = total
	answered, problem := walk_marked(b, numbers, words, total, &r.hits)
	if problem != .None {
		return problem, {}
	}
	if answered {
		r.ordered = true
		execute_note(.Ordered)
		return .None, {}
	}
	execute_note(.Unordered)
	clear(&r.hits)
	return emit_marked(r, words, total), {}
}

walk_marked :: proc(b: ^Builder, numbers: ^numindex.Index, words: []u64, total: int, hits: ^[dynamic]Hit) -> (answered: bool, err: Error) {
	want := min(b.limit, total)
	most := total if b.opts.order_ties else want
	skip := max(b.opts.order_skip, 0)
	taken := 0
	value: f64
	budget := ORDER_WALK_SLACK + ORDER_WALK_SHARE * min(total, (max(int) - ORDER_WALK_SLACK) / ORDER_WALK_SHARE)
	desc := b.opts.order_desc
	leaves := numbers.leaves[:]
	first, last := 0, len(leaves) - 1
	if lo, hi, bounded := order_bounds(b); bounded && len(leaves) != 0 {
		first = numindex.leaf_for(numbers, numindex.Entry{value = lo.value, doc = 0})
		last = numindex.leaf_for(numbers, numindex.Entry{value = hi.value, doc = max(u32)})
	}
	for step in 0 ..= last - first {
		if taken >= most {
			return true, .None
		}
		if budget <= 0 {
			return false, .None
		}
		entries := leaves[last - step if desc else first + step].entries[:]
		budget -= len(entries)
		execute_note(.Walked, len(entries))
		for k in 0 ..< len(entries) {
			e := entries[len(entries) - 1 - k if desc else k]
			if taken >= want && e.value != value {
				return true, .None
			}
			if words[e.doc >> 6] & (u64(1) << (e.doc & 63)) == 0 {
				continue
			}
			taken += 1
			value = e.value
			if taken > skip {
				if _, full := append(hits, Hit{doc = e.doc, score = e.value, distance = math.nan_f64()}); full != nil {
					return false, .Out_Of_Memory
				}
			}
			if taken >= most {
				return true, .None
			}
		}
		if !check_deadline(b) {
			return false, .Timeout
		}
	}
	return taken >= want, .None
}

order_hits :: proc(ix: ^Index, parsed: ^ftq.Parsed, opts: ^Execute_Options, r: ^Result, allocator: runtime.Allocator) -> Error {
	total := len(r.hits)
	if !opts.ordered || total == 0 {
		return .None
	}
	b := Builder{ix = ix, q = &parsed.query, parsed = parsed, opts = opts, result = r, a = allocator, limit = opts.limit.? or_else -1}
	numbers := order_walk(&b)
	if numbers == nil || !mark_worth(&b, f64(total)) {
		return .None
	}
	words, failed := make([]u64, int(doctable.max_id(&ix.docs) >> 6) + 1, allocator)
	if failed != nil {
		return .Out_Of_Memory
	}
	for hit in r.hits {
		words[hit.doc >> 6] |= u64(1) << (hit.doc & 63)
	}
	execute_note(.Marked, total)
	page: [dynamic]Hit
	page, failed = make([dynamic]Hit, 0, min(b.limit, total), allocator)
	if failed != nil {
		return .Out_Of_Memory
	}
	answered, problem := walk_marked(&b, numbers, words, total, &page)
	if problem != .None {
		return problem
	}
	if !answered {
		execute_note(.Unordered)
		return .None
	}
	copy(r.hits[:], page[:])
	resize(&r.hits, len(page))
	r.ordered = true
	execute_note(.Ordered)
	return .None
}

emit_marked :: proc(r: ^Result, words: []u64, total: int) -> Error {
	if reserve(&r.hits, total) != nil {
		return .Out_Of_Memory
	}
	for word, at in words {
		rest := word
		for rest != 0 {
			bit := intrinsics.count_trailing_zeros(rest)
			rest &= rest - 1
			append(&r.hits, Hit{doc = u32(at) * 64 + u32(bit), score = 0, distance = math.nan_f64()})
		}
	}
	return .None
}

run_root :: proc(b: ^Builder, root: ^retrieve.Cursor) -> (err: Error, query_err: ftq.Error) {
	ix := b.ix
	r := b.result
	plain := b.opts.unscored && b.knn == nil && !b.opts.explain_scores && !b.opts.track_matches
	keep_all := b.limit < 0
	if b.opts.ordered {
		if b.walk != nil && (b.ranged || (plain && mark_worth(b, retrieve.estimate(root)))) {
			return run_ordered(b, root, b.walk)
		}
		keep_all = true
	} else if b.limit > 0 {
		plain = false
	}
	if plain && b.limit == 0 && !keep_all {
		total := count_candidates(b, root)
		if !check_deadline(b) {
			return .Timeout, {}
		}
		r.total = total
		return .None, {}
	}
	top: retrieve.Top_K
	if !keep_all && !plain {
		if retrieve.top_k_init(&top, b.limit, b.a) != .None {
			return .Out_Of_Memory, {}
		}
	}
	s := retrieve.Scoring{scorer = b.scorer}
	trace_arena: mem.Dynamic_Arena
	trace_allocator: mem.Allocator
	if !b.custom && (legacy_scorer(b.opts.scorer_kind) || b.opts.explain_scores) {
		mem.dynamic_arena_init(&trace_arena, b.result.allocator, b.result.allocator)
		trace_allocator = mem.dynamic_arena_allocator(&trace_arena)
	}
	defer if trace_allocator.procedure != nil {
		mem.dynamic_arena_destroy(&trace_arena)
	}
	matches := make([dynamic]string, b.a) if b.opts.track_matches else nil
	if b.opts.track_matches {
		s.matches = &matches
	}
	total := 0
	for check_deadline(b) {
		d := retrieve.next(root)
		if d == retrieve.END {
			break
		}
		doc := doctable.get(&ix.docs, d)
		if !execution_accepts(ix, b.opts, d, doc) {
			continue
		}
		if plain {
			total += 1
			if keep_all || len(r.hits) < b.limit {
				if _, e := append(&r.hits, Hit{doc = d, score = 0, distance = math.nan_f64()}); e != nil {
					return .Out_Of_Memory, {}
				}
			}
			continue
		}
		s.doc = scoring_document(doc, d)
		execute_note(.Scored)
		value, explanation := score_document(b, &s, root, doc.key, trace_allocator)
		if trace_allocator.procedure != nil {
			mem.dynamic_arena_reset(&trace_arena)
		}
		if b.opts.explain_scores {
			if r.explanations == nil {
				r.explanations = make(map[u32]retrieve.Explanation, b.a)
			}
			r.explanations[d] = explanation
		}
		if len(matches) != 0 {
			save_matches(b, d, matches[:])
			clear(&matches)
		}
		total += 1
		if keep_all {
			if _, e := append(&r.hits, Hit{doc = d, score = value, distance = math.nan_f64()}); e != nil {
				return .Out_Of_Memory, {}
			}
		} else if retrieve.top_k_push(&top, d, value) != .None {
			return .Out_Of_Memory, {}
		}
	}
	if !check_deadline(b) {
		return .Timeout, {}
	}
	r.total = total
	if plain {
		return .None, {}
	}
	if keep_all {
		sort_result(r.hits[:])
	} else {
		ranked := make([dynamic]retrieve.Ranked, b.a)
		if retrieve.top_k_results(&top, &ranked) != .None {
			return .Out_Of_Memory, {}
		}
		for x in ranked {
			append(&r.hits, Hit{doc = x.doc, score = x.score, distance = math.nan_f64()})
		}
	}
	if b.knn != nil && root == &b.knn.base {
		r.knn = true
		r.knn_field = b.knn.field
		r.knn_alias = b.knn.alias
		for &h in r.hits {
			h.distance = knn_distance(b.knn, h.doc)
		}
	}
	if !check_deadline(b) {
		return .Timeout, {}
	}
	return .None, {}
}

sort_result :: proc(hits: []Hit) {
	n := len(hits)
	if n < 2 {
		return
	}
	in_order := true
	for i in 1 ..< n {
		if retrieve.ranks_before(retrieve.Ranked{hits[i].doc, hits[i].score}, retrieve.Ranked{hits[i - 1].doc, hits[i - 1].score}) {
			in_order = false
			break
		}
	}
	if in_order {
		return
	}
	execute_note(.Sorted, n)
	ranked := make([]retrieve.Ranked, n, context.temp_allocator)
	for h, i in hits {
		ranked[i] = retrieve.Ranked{doc = h.doc, score = h.score}
	}
	retrieve.sort_ranked(ranked)
	for x, i in ranked {
		hits[i] = Hit{doc = x.doc, score = x.score, distance = math.nan_f64()}
	}
}

Knn_Cursor :: struct {
	using base: retrieve.Cursor,
	docs:       []u32,
	scores:     []f64,
	distances:  []f64,
	index:      int,
	field:      int,
	alias:      string,
}

knn_settle :: proc(k: ^Knn_Cursor) -> u32 {
	if k.index >= len(k.docs) {
		k.doc = retrieve.END
		return retrieve.END
	}
	k.doc = k.docs[k.index]
	return k.doc
}

KNN_OPS := retrieve.Ops {
	next = proc(c: ^retrieve.Cursor) -> u32 {
		k := (^Knn_Cursor)(c)
		if k.doc == retrieve.END {
			return retrieve.END
		}
		if k.doc != 0 {
			k.index += 1
		}
		return knn_settle(k)
	},
	advance = proc(c: ^retrieve.Cursor, target: u32) -> u32 {
		k := (^Knn_Cursor)(c)
		if k.doc != 0 && k.doc >= target {
			return k.doc
		}
		for k.index < len(k.docs) && k.docs[k.index] < target {
			k.index += 1
		}
		return knn_settle(k)
	},
	score = proc(c: ^retrieve.Cursor, s: ^retrieve.Scoring) -> f64 {
		k := (^Knn_Cursor)(c)
		return k.scores[k.index]
	},
}

knn_distance :: proc(k: ^Knn_Cursor, doc: u32) -> f64 {
	lo, hi := 0, len(k.docs)
	for lo < hi {
		mid := (lo + hi) / 2
		if k.docs[mid] < doc {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(k.docs) && k.docs[lo] == doc {
		return k.distances[lo]
	}
	return math.nan_f64()
}

Filter_Set :: struct {
	docs:      [dynamic]u32,
	scores:    [dynamic]f64,
	ix:        ^Index,
	opts:      ^Execute_Options,
	all:       bool,
	timed_out: bool,
}

filter_accept :: proc(ctx: rawptr, id: u32) -> bool {
	f := (^Filter_Set)(ctx)
	if f.timed_out || execution_timed_out(f.opts) {
		f.timed_out = true
		return false
	}
	if !f.all {
		lo, hi := 0, len(f.docs)
		for lo < hi {
			mid := (lo + hi) / 2
			if f.docs[mid] < id {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo == len(f.docs) || f.docs[lo] != id {
			return false
		}
	}
	return execution_accepts(f.ix, f.opts, id, doctable.get(&f.ix.docs, id))
}

filter_score :: proc(f: ^Filter_Set, id: u32) -> f64 {
	if f.all {
		return 0
	}
	lo, hi := 0, len(f.docs)
	for lo < hi {
		mid := (lo + hi) / 2
		if f.docs[mid] < id {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(f.docs) && f.docs[lo] == id {
		return f.scores[lo]
	}
	return 0
}

save_matches :: proc(b: ^Builder, id: u32, words: []string) {
	if b.result.matches == nil {
		b.result.matches = make(map[u32][]string, b.a)
	}
	copy := make([]string, len(words), b.a)
	for word, i in words {
		copy[i] = strings.clone(word, b.a)
	}
	b.result.matches[id] = copy
}

materialize :: proc(b: ^Builder, c: ^retrieve.Cursor, f: ^Filter_Set) {
	f.ix = b.ix
	f.opts = b.opts
	f.docs = make([dynamic]u32, b.a)
	f.scores = make([dynamic]f64, b.a)
	s := retrieve.Scoring{scorer = b.scorer}
	trace_arena: mem.Dynamic_Arena
	trace_allocator: mem.Allocator
	if !b.custom && (legacy_scorer(b.opts.scorer_kind) || b.opts.explain_scores) {
		mem.dynamic_arena_init(&trace_arena, b.result.allocator, b.result.allocator)
		trace_allocator = mem.dynamic_arena_allocator(&trace_arena)
	}
	defer if trace_allocator.procedure != nil {
		mem.dynamic_arena_destroy(&trace_arena)
	}
	matches := make([dynamic]string, b.a) if b.opts.track_matches else nil
	if b.opts.track_matches {
		s.matches = &matches
	}
	for check_deadline(b) {
		d := retrieve.next(c)
		if d == retrieve.END {
			break
		}
		doc := doctable.get(&b.ix.docs, d)
		if !execution_accepts(b.ix, b.opts, d, doc) {
			continue
		}
		s.doc = scoring_document(doc, d)
		if _, err := append(&f.docs, d); err != nil {
			fail(b, .Out_Of_Memory)
			return
		}
		if _, err := append(&f.scores, retrieve.score(c, &s)); err != nil {
			fail(b, .Out_Of_Memory)
			return
		}
		if len(matches) != 0 {
			save_matches(b, d, matches[:])
			clear(&matches)
		}
	}
}

field_vector_bytes :: proc "contextless" (ix: ^Index, field: int) -> int {
	v := ix.definition.fields[field].vector
	return v.dim * vector_elem_size(v.elem)
}

blob_size_error :: proc(got, want: int, allocator: mem.Allocator) -> ftq.Error {
	message := fmt.aprintf("Error parsing vector similarity query: query vector blob size (%d) does not match index's expected size (%d).", got, want, allocator = allocator)
	return ftq.Error{code = .Query_Bad, message = message}
}

validate_tree :: proc(b: ^Builder, id: ftq.Node_Id) -> bool {
	if !check_deadline(b) {
		return false
	}
	if id == ftq.NO_NODE {
		return true
	}
	n := ftq.node_get(b.q, id)
	#partial switch n.kind {
	case .Tag:
		if n.field >= 0 && b.ix.definition.fields[n.field].kind == .Tag && !b.ix.definition.fields[n.field].index_empty {
			for child in n.children {
				if value, ok := tag_text(b, child); ok && len(value) == 0 {
					b.query_err = ftq.Error{code = .Syntax, message = INDEXEMPTY_MESSAGE}
					fail(b, .Query_Error)
					return false
				}
			}
		}
	case .Vector:
		v := n.vector
		if v.field >= 0 && v.field < len(b.ix.slots) {
			source := b.ix.slots[v.field].vector
			if source != nil && source.count(source.ctx) > 0 && !validate_vector_node(b, id) {
				return false
			}
		}
	}
	for child in n.children {
		if !validate_tree(b, child) {
			return false
		}
	}
	return true
}

validate_vector_node :: proc(b: ^Builder, id: ftq.Node_Id) -> bool {
	p := ftq.Parser {
		q         = b.q,
		schema    = &b.ix.query_schema,
		allocator = b.a,
		dialect   = b.q.dialect,
	}
	ftq.validate_vector(&p, id)
	if p.failed {
		b.query_err = p.err
		fail(b, .Query_Error)
		return false
	}
	return true
}

attribute :: proc(v: ^ftq.Vector_Query, name: string) -> (string, bool) {
	for a in v.attributes {
		if ftq.ascii_equal_fold(a.name, name) {
			return a.value, true
		}
	}
	return "", false
}

vector_query_from :: proc(v: ^ftq.Vector_Query) -> Vector_Query {
	q := Vector_Query{blob = transmute([]u8)v.blob, k = int(min(v.k, u64(max(i32)))), radius = v.radius, accepted = -1}
	if s, ok := attribute(v, "EF_RUNTIME"); ok {
		if x, xok := strconv.parse_int(s); xok {
			q.ef_runtime = x
		}
	}
	if s, ok := attribute(v, "EPSILON"); ok {
		if x, xok := strconv.parse_f64(s); xok {
			q.epsilon = x
		}
	}
	if s, ok := attribute(v, "HYBRID_POLICY"); ok {
		if ftq.ascii_equal_fold(s, "ADHOC_BF") {
			q.policy = .Adhoc_Bf
		} else if ftq.ascii_equal_fold(s, "BATCHES") {
			q.policy = .Batches
		}
	}
	if s, ok := attribute(v, "BATCH_SIZE"); ok {
		if x, xok := strconv.parse_int(s); xok {
			q.batch_size = x
		}
	}
	return q
}

vector_node :: proc(b: ^Builder, id: ftq.Node_Id) -> Built {
	n := ftq.node_get(b.q, id)
	v := n.vector
	if v.field < 0 || v.field >= len(b.ix.slots) {
		return NONE_BUILT
	}
	source := b.ix.slots[v.field].vector
	if source == nil {
		fail(b, .Unsupported)
		return NONE_BUILT
	}
	filter: Built
	has_filter := len(n.children) > 0 && ftq.node_get(b.q, n.children[0]).kind != .Wildcard
	if v.kind == .Knn && has_filter {
		filter = build(b, n.children[0])
		if b.err != .None || filter.cursor == nil {
			return NONE_BUILT
		}
	}
	if source.count(source.ctx) == 0 {
		return NONE_BUILT
	}
	q := vector_query_from(v)
	set: Filter_Set
	if v.kind == .Knn && has_filter {
		materialize(b, filter.cursor, &set)
		if b.err != .None || len(set.docs) == 0 {
			return NONE_BUILT
		}
		q.accepted = len(set.docs)
	} else {
		set.all = true
		set.ix = b.ix
		set.opts = b.opts
		q.accepted = -1
	}
	q.accept = filter_accept
	q.accept_ctx = &set
	if !check_deadline(b) {
		return NONE_BUILT
	}
	hits := make([dynamic]Vector_Hit, b.a)
	e: Error
	if v.kind == .Knn {
		if q.k <= 0 {
			return NONE_BUILT
		}
		e = source.nearest(source.ctx, &q, &hits)
	} else {
		e = source.within(source.ctx, &q, &hits)
	}
	if set.timed_out || !check_deadline(b) {
		fail(b, .Timeout)
		return NONE_BUILT
	}
	if e == .Blob_Size {
		b.query_err = blob_size_error(len(q.blob), field_vector_bytes(b.ix, v.field), b.a)
		fail(b, .Query_Error)
		return NONE_BUILT
	}
	if e != .None {
		fail(b, e)
		return NONE_BUILT
	}
	live := make([dynamic]Vector_Hit, 0, len(hits), b.a)
	for h in hits {
		if filter_accept(&set, h.doc) {
			if _, err := append(&live, h); err != nil {
				fail(b, .Out_Of_Memory)
				return NONE_BUILT
			}
		}
		if set.timed_out {
			fail(b, .Timeout)
			return NONE_BUILT
		}
	}
	if len(live) == 0 {
		return NONE_BUILT
	}
	by_doc := live[:]
	sort_by_doc(by_doc)
	if v.kind == .Range {
		if len(v.score_alias) > 0 {
			append(&b.result.yields, Yield{alias = v.score_alias, field = v.field, hits = by_doc})
		}
		docs := make([]u32, len(by_doc), b.a)
		for h, i in by_doc {
			docs[i] = h.doc
		}
		ac := new(retrieve.Array_Cursor, b.a)
		retrieve.array_cursor_init(ac, docs, b.deleted, retrieve.leaf(.Filter))
		return Built{cursor = ac}
	}
	k := new(Knn_Cursor, b.a)
	k.base = retrieve.Cursor{doc = 0, cost = u64(len(by_doc)), ops = &KNN_OPS}
	k.docs = make([]u32, len(by_doc), b.a)
	k.scores = make([]f64, len(by_doc), b.a)
	k.distances = make([]f64, len(by_doc), b.a)
	for h, i in by_doc {
		k.docs[i] = h.doc
		k.distances[i] = h.distance
		k.scores[i] = filter_score(&set, h.doc)
	}
	k.field = v.field
	k.alias = v.score_alias
	b.knn = k
	return Built{cursor = k}
}

sort_by_doc :: proc(hits: []Vector_Hit) {
	slice.sort_by(hits, proc(a, b: Vector_Hit) -> bool {
		return a.doc < b.doc
	})
}
