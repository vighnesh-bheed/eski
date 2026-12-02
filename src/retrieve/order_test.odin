package retrieve

import "core:testing"

order_scorer :: proc() -> Scorer {
	return Scorer {
		term = proc(ctx: rawptr, l: ^Leaf, hit: Hit, doc: ^Document) -> f64 {
			return l.weight
		},
		combine = proc(ctx: rawptr, node: Node_Kind, total, child: f64) -> f64 {
			return total * 10 + child
		},
	}
}

order_corpus :: proc(c: ^Corpus, docs: []string) {
	corpus_init(c)
	for text, i in docs {
		corpus_add(c, u32(i + 1), {{field = 0, text = text}})
	}
}

@(test)
union_sums_live_children_in_list_order :: proc(t: ^testing.T) {
	c: Corpus
	order_corpus(&c, {"a b c d", "e", "e", "e", "b c d"})
	defer corpus_destroy(&c)
	s := order_scorer()
	pool: Term_Pool
	defer pool_destroy(&pool)
	sc := Scoring{scorer = &s}
	u: Union
	union_init(&u, {pool_term(&pool, &c, "a", nil, 1), pool_term(&pool, &c, "b", nil, 2), pool_term(&pool, &c, "c", nil, 3), pool_term(&pool, &c, "d", nil, 4)})
	defer union_destroy(&u)
	testing.expect_value(t, next(&u), 1)
	testing.expect_value(t, score(&u, &sc), 1234.0)
	testing.expect_value(t, next(&u), 5)
	testing.expect_value(t, score(&u, &sc), 423.0)
	testing.expect_value(t, next(&u), END)
	v: Union
	union_init(&v, {pool_term(&pool, &c, "a", nil, 1), pool_term(&pool, &c, "b", nil, 2), pool_term(&pool, &c, "c", nil, 3), pool_term(&pool, &c, "d", nil, 4)})
	defer union_destroy(&v)
	testing.expect_value(t, advance(&v, 1), 1)
	testing.expect_value(t, advance(&v, 4), 5)
	testing.expect_value(t, score(&v, &sc), 423.0)
}

@(test)
union_retires_children_found_spent_in_one_step :: proc(t: ^testing.T) {
	c: Corpus
	order_corpus(&c, {"a b c d e", "b c d", "b c"})
	defer corpus_destroy(&c)
	s := order_scorer()
	pool: Term_Pool
	defer pool_destroy(&pool)
	sc := Scoring{scorer = &s}
	u: Union
	union_init(&u, {pool_term(&pool, &c, "a", nil, 1), pool_term(&pool, &c, "b", nil, 2), pool_term(&pool, &c, "c", nil, 3), pool_term(&pool, &c, "d", nil, 4), pool_term(&pool, &c, "e", nil, 5)})
	defer union_destroy(&u)
	testing.expect_value(t, next(&u), 1)
	testing.expect_value(t, score(&u, &sc), 12345.0)
	testing.expect_value(t, next(&u), 2)
	testing.expect_value(t, score(&u, &sc), 423.0)
	testing.expect_value(t, next(&u), 3)
	testing.expect_value(t, score(&u, &sc), 32.0)
	first: Union
	union_init(&first, {pool_term(&pool, &c, "a", nil, 1), pool_term(&pool, &c, "b", nil, 2), pool_term(&pool, &c, "c", nil, 3)}, 1, .First)
	defer union_destroy(&first)
	testing.expect_value(t, next(&first), 1)
	testing.expect_value(t, next(&first), 2)
	testing.expect_value(t, score(&first, &sc), 2.0)
}

@(test)
nested_intersection_sorts_by_its_smallest_child_over_its_size :: proc(t: ^testing.T) {
	c: Corpus
	order_corpus(&c, {"t x y", "t x y", "t x y", "x y", "y", "y"})
	defer corpus_destroy(&c)
	s := order_scorer()
	pool: Term_Pool
	defer pool_destroy(&pool)
	sc := Scoring{scorer = &s}
	inner: Intersection
	intersection_init(&inner, {pool_term(&pool, &c, "x", nil, 2), pool_term(&pool, &c, "y", nil, 3)})
	defer intersection_destroy(&inner)
	testing.expect_value(t, inner.cost, 4)
	testing.expect_value(t, estimate(&inner), 2.0)
	outer: Intersection
	outer_term := pool_term(&pool, &c, "t", nil, 1)
	intersection_init(&outer, {outer_term, &inner})
	defer intersection_destroy(&outer)
	testing.expect_value(t, outer.children[0], &inner.base)
	testing.expect_value(t, next(&outer), 1)
	testing.expect_value(t, score(&outer, &sc), 231.0)
	u: Union
	union_init(&u, {pool_term(&pool, &c, "t", nil, 1), &outer})
	defer union_destroy(&u)
	testing.expect_value(t, estimate(&u), 4.0)
}
