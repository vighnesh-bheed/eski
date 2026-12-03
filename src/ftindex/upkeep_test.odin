package ftindex

import "core:fmt"
import "core:strings"
import "core:testing"
import "../doctable"
import "../label"
import "../postings"
import "../roaring"
import "../tagindex"
import "../termdict"
import "../termstats"

UPKEEP_WORDS := [?]string{"alpha", "alpine", "beta", "betray", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota", "kappa"}

UPKEEP_TAGS := [?]string{"red", "green", "blue", "grey"}

UPKEEP_QUERIES := [?]string {
	"alpha",
	"beta",
	"alpha beta",
	"alpha|gamma",
	"@u:alpha",
	"@t:gamma",
	"@u:(delta|zeta)",
	"@t:kappa @u:kappa",
	"al*",
	"bet*",
	"@g:{red}",
	"@g:{grey}",
	"@n:[2 6]",
	"alpha @g:{red}",
	"alpha @n:[0 4]",
	"ismissing(@n)",
	"ismissing(@g)",
	"-alpha",
	"\"alpha beta\"",
	"*",
}

upkeep_fields :: proc() -> [4]Field {
	return [4]Field {
		{name = "t", source = "t", kind = .Text, weight = 1, separator = ','},
		{name = "u", source = "u", kind = .Text, weight = 2, separator = ','},
		{name = "g", source = "g", kind = .Tag, weight = 1, separator = ',', index_missing = true},
		{name = "n", source = "n", kind = .Numeric, weight = 1, separator = ',', index_missing = true},
	}
}

upkeep_words :: proc(r: ^Rng, count: int) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for k in 0 ..< count {
		if k > 0 {
			strings.write_byte(&sb, ' ')
		}
		strings.write_string(&sb, UPKEEP_WORDS[rng_below(r, len(UPKEEP_WORDS))])
	}
	return strings.to_string(sb)
}

upkeep_doc :: proc(r: ^Rng) -> []Value {
	values := make([dynamic]Value, context.temp_allocator)
	append(&values, Value{"t", upkeep_words(r, 1 + rng_below(r, 4))})
	if rng_below(r, 3) != 0 {
		append(&values, Value{"u", upkeep_words(r, 1 + rng_below(r, 2))})
	}
	if rng_below(r, 4) != 0 {
		first := rng_below(r, len(UPKEEP_TAGS))
		tags := UPKEEP_TAGS[first]
		if rng_below(r, 3) == 0 {
			tags = fmt.tprintf("%s,%s", tags, UPKEEP_TAGS[(first + 1) % len(UPKEEP_TAGS)])
		}
		append(&values, Value{"g", tags})
	}
	if rng_below(r, 4) != 0 {
		append(&values, Value{"n", fmt.tprintf("%d", rng_below(r, 10))})
	}
	return values[:]
}

upkeep_same_replies :: proc(t: ^testing.T, a, b: ^Index, by_key: bool, step: int, reader: ^label.Visibility) -> bool {
	ia, ib := info(a), info(b)
	same := ia.num_docs == ib.num_docs && ia.num_terms == ib.num_terms && ia.num_records == ib.num_records && blocks(a) == blocks(b)
	if !by_key {
		same &&= ia.max_doc_id == ib.max_doc_id
	}
	testing.expectf(t, same, "step %d: figures differ: %v blocks %d, want %v blocks %d", step, ia, blocks(a), ib, blocks(b))
	for &s, i in a.slots {
		if s.tag != nil {
			va, vb := tagindex.value_count(&s.tag.values), tagindex.value_count(&b.slots[i].tag.values)
			testing.expectf(t, va == vb, "step %d: field %d holds %d tag values, want %d", step, i, va, vb)
			same &&= va == vb
		}
	}
	for word in UPKEEP_WORDS {
		ta, fa := termdict.lookup(&a.terms, word)
		tb, fb := termdict.lookup(&b.terms, word)
		ok := fa == fb && (by_key || ta == tb)
		testing.expectf(t, ok, "step %d: term %s is %v %v, want %v %v", step, word, ta, fa, tb, fb)
		same &&= ok
	}
	for visibility in ([]^label.Visibility{nil, reader}) {
		for query in UPKEEP_QUERIES {
			ra := run_query(t, a, query, Execute_Options{visibility = visibility})
			rb := run_query(t, b, query, Execute_Options{visibility = visibility})
			ok := ra.total == rb.total && len(ra.hits) == len(rb.hits)
			if ok {
				for h, i in ra.hits {
					other := rb.hits[i]
					if h.score != other.score || (by_key && doc_key(a, h.doc) != doc_key(b, other.doc)) || (!by_key && h.doc != other.doc) {
						ok = false
						break
					}
				}
			}
			testing.expectf(t, ok, "step %d: query %s (reader below top: %v): total %d and %d hits, want total %d and %d hits in the same order with the same scores", step, query, visibility != nil, ra.total, len(ra.hits), rb.total, len(rb.hits))
			same &&= ok
			result_destroy(&ra)
			result_destroy(&rb)
		}
	}
	return same
}

upkeep_postings_held :: proc(ix: ^Index) -> (held: int) {
	for l in ix.lists {
		if l != nil {
			held += postings.length(l)
		}
	}
	return
}

upkeep_same_lists :: proc(t: ^testing.T, a, b: ^Index) {
	testing.expect_value(t, a.postings, upkeep_postings_held(a))
	testing.expect_value(t, b.postings, upkeep_postings_held(b))
	for word in UPKEEP_WORDS {
		ta, fa := termdict.lookup(&a.terms, word)
		tb, fb := termdict.lookup(&b.terms, word)
		if !fa || !fb {
			continue
		}
		la, lb := a.lists[ta], b.lists[tb]
		testing.expectf(t, postings.length(la) == postings.length(lb), "term %s holds %d postings, want %d", word, postings.length(la), postings.length(lb))
		testing.expectf(t, a.term_fields[ta] == b.term_fields[tb], "term %s has fields %v, want %v", word, a.term_fields[ta], b.term_fields[tb])
		ca, cb: postings.Cursor
		postings.cursor_init(&ca, la, nil, 0, context.temp_allocator)
		postings.cursor_init(&cb, lb, nil, 0, context.temp_allocator)
		for {
			da, db := postings.next(&ca), postings.next(&cb)
			if da == postings.END || db == postings.END {
				testing.expectf(t, da == db, "term %s: one list ends early", word)
				break
			}
			ok := doc_key(a, da) == doc_key(b, db) && postings.frequency(&ca) == postings.frequency(&cb) && postings.fields_of(&ca) == postings.fields_of(&cb)
			testing.expectf(t, ok, "term %s: posting of %s differs from the posting of %s", word, doc_key(a, da), doc_key(b, db))
			if !ok {
				break
			}
		}
		postings.cursor_destroy(&ca)
		postings.cursor_destroy(&cb)
	}
}

@(test)
readers_are_blind_to_documents_waiting_for_collection :: proc(t: ^testing.T) {
	seed := u64(0x5EED_0124)
	fmt.printfln("upkeep reader seed %x", seed)
	r := Rng{seed}
	labels: Labelled_Index
	labelled_setup(&labels)
	defer labelled_teardown(&labels)
	fields := upkeep_fields()
	lazy, eager, fresh: Index
	testing.expect_value(t, init(&lazy, definition_default(fields[:]), scoped = true), Error.None)
	testing.expect_value(t, init(&eager, definition_default(fields[:]), scoped = true), Error.None)
	testing.expect_value(t, init(&fresh, definition_default(fields[:]), scoped = true), Error.None)
	defer destroy(&lazy)
	defer destroy(&eager)
	defer destroy(&fresh)
	model := make(map[string][]Value, context.temp_allocator)
	marks := make(map[string]label.Id, context.temp_allocator)
	hidden := 0
	keys: [48]string
	for &key, i in keys {
		key = fmt.tprintf("doc:%d", i)
	}
	waited, collections, partial_steps, taints := 0, 0, 0, 0
	for step in 0 ..< 1500 {
		key := keys[rng_below(&r, len(keys))]
		op := rng_below(&r, 10)
		if op < 7 {
			values := upkeep_doc(&r)
			mark := labels.open if rng_below(&r, 3) != 0 else labels.secret
			hidden += int(mark == labels.secret)
			for ix in ([]^Index{&lazy, &eager}) {
				res, e := add(ix, key, values, mark)
				testing.expect(t, e == .None && res.outcome == .Indexed)
			}
			model[key] = values
			marks[key] = mark
		} else if op < 9 {
			remove(&lazy, key)
			remove(&eager, key)
			delete_key(&model, key)
			delete_key(&marks, key)
		} else {
			to := keys[rng_below(&r, len(keys))]
			_, moved := rename(&lazy, key, to)
			_, also := rename(&eager, key, to)
			testing.expect_value(t, moved, also)
			if moved && key != to {
				model[to] = model[key]
				marks[to] = marks[key]
				delete_key(&model, key)
				delete_key(&marks, key)
			}
		}
		collect(&eager)
		if !lazy.sweep.active && collect_due(&lazy) {
			testing.expect_value(t, collect_begin(&lazy), Error.None)
		}
		if lazy.sweep.active {
			taints += int(lazy.sweep.partial && lazy.sweep.tainted)
			finished := lazy.upkeep.collections
			testing.expect_value(t, collect_step(&lazy, 7), Error.None)
			collections += lazy.upkeep.collections - finished
			partial_steps += int(lazy.sweep.partial)
		}
		waited = max(waited, pending(&lazy))
		testing.expect_value(t, lazy.postings, upkeep_postings_held(&lazy))
		if step % 7 == 0 || lazy.sweep.partial {
			if !upkeep_same_replies(t, &lazy, &eager, false, step, &labels.reader) {
				break
			}
		}
	}
	testing.expect(t, waited >= COLLECT_MINIMUM)
	testing.expectf(t, collections >= 2 && partial_steps > 20 && taints > 0, "%d passes finished, %d steps ended inside a list, %d steps began after a removal reached the list being rewritten", collections, partial_steps, taints)
	testing.expect(t, pending(&lazy) > 0)
	testing.expect(t, hidden > 100)
	upkeep_same_replies(t, &lazy, &eager, false, 1500, &labels.reader)
	_, e := collect(&lazy)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, pending(&lazy), 0)
	testing.expect(t, roaring.is_empty(&lazy.dirty))
	it: roaring.Iterator
	roaring.iterator_init(&it, &lazy.docs.live)
	for id, ok := roaring.next(&it); ok; id, ok = roaring.next(&it) {
		key := doc_key(&lazy, id)
		res, ae := add(&fresh, key, model[key], marks[key])
		testing.expect(t, ae == .None && res.outcome == .Indexed)
	}
	testing.expect_value(t, doctable.count(&fresh.docs), len(model))
	upkeep_same_replies(t, &lazy, &fresh, true, 1501, &labels.reader)
	upkeep_same_lists(t, &lazy, &fresh)
	upkeep_same_lists(t, &eager, &fresh)
	free_all(context.temp_allocator)
}

upkeep_write_work :: proc(t: ^testing.T, documents, writes: int, seed: u64, every_write := false) -> (postings_per_write, lists_per_write: f64, largest, allowed: int) {
	r := Rng{seed}
	fields := [?]Field{field_default("t", .Text)}
	ix: Index
	testing.expect_value(t, init(&ix, definition_default(fields[:]), scoped = !every_write), Error.None)
	defer destroy(&ix)
	for i in 0 ..< documents {
		_, e := add(&ix, fmt.tprintf("doc:%d", i), []Value{{"t", fmt.tprintf("common shared%d only%d", i % 50, i)}})
		testing.expect_value(t, e, Error.None)
		free_all(context.temp_allocator)
	}
	testing.expect_value(t, ix.upkeep.postings, 0)
	for _ in 0 ..< writes {
		i := rng_below(&r, documents)
		_, e := add(&ix, fmt.tprintf("doc:%d", i), []Value{{"t", fmt.tprintf("common shared%d only%d", i % 50, i)}})
		testing.expect_value(t, e, Error.None)
		walked := ix.upkeep.postings
		if every_write {
			collect(&ix)
		} else {
			_, ue := upkeep(&ix)
			testing.expect_value(t, ue, Error.None)
		}
		largest = max(largest, ix.upkeep.postings - walked)
		allowed = max(allowed, ix.sweep.budget)
		testing.expect(t, pending(&ix) < 2 * max(COLLECT_MINIMUM, documents / COLLECT_SHARE))
		free_all(context.temp_allocator)
	}
	testing.expect(t, ix.upkeep.collections >= 2)
	postings_per_write, lists_per_write = f64(ix.upkeep.postings) / f64(writes), f64(ix.upkeep.lists) / f64(writes)
	for round in 0 ..< 2 {
		figures := info(&ix)
		testing.expect_value(t, figures.num_docs, documents)
		testing.expect_value(t, figures.num_terms, documents + 51)
		testing.expect_value(t, figures.num_records, 3 * documents)
		common, found := termdict.lookup(&ix.terms, "common")
		testing.expect(t, found)
		testing.expect_value(t, termstats.term_total(&ix.stats, u32(common)), u64(documents))
		if round == 0 {
			collect(&ix)
			testing.expect_value(t, postings.length(ix.lists[common]), documents)
		}
	}
	return
}

@(test)
the_upkeep_of_a_write_does_not_grow_with_the_partition :: proc(t: ^testing.T) {
	seed := u64(0x5EED_0125)
	fmt.printfln("upkeep work seed %x", seed)
	small_postings, small_lists, small_largest, small_allowed := upkeep_write_work(t, 1000, 6000, seed)
	large_postings, large_lists, large_largest, large_allowed := upkeep_write_work(t, 8000, 6000, seed)
	fmt.printfln("postings rewritten per write: %.2f with 1000 documents, %.2f with 8000; lists per write: %.2f and %.2f; most in one write: %d and %d", small_postings, large_postings, small_lists, large_lists, small_largest, large_largest)
	testing.expectf(t, small_largest <= small_allowed && large_largest <= large_allowed, "one write rewrote %d and %d postings, more than the passes allowed, %d and %d", small_largest, large_largest, small_allowed, large_allowed)
	testing.expectf(t, small_allowed >= COLLECT_STEP && large_allowed <= 2 * small_allowed, "a pass allowed %d postings a write into 1000 documents and %d into 8000", small_allowed, large_allowed)
	bound := f64(3 * 2 * (COLLECT_SHARE + 1))
	testing.expectf(t, small_postings <= bound && large_postings <= bound, "a write rewrote %.2f and %.2f postings, more than %.0f", small_postings, large_postings, bound)
	testing.expectf(t, large_postings <= 1.5 * small_postings, "a write into 8000 documents rewrote %.2f postings, against %.2f into 1000", large_postings, small_postings)
	testing.expectf(t, large_lists <= 1.5 * small_lists + 1, "a write into 8000 documents rewrote %.2f lists, against %.2f into 1000", large_lists, small_lists)
	small_before, small_before_lists, small_before_largest, _ := upkeep_write_work(t, 1000, 200, seed, true)
	large_before, large_before_lists, large_before_largest, _ := upkeep_write_work(t, 8000, 200, seed, true)
	fmt.printfln("with a pass on every write: %.2f postings walked per write with 1000 documents, %.2f with 8000; lists per write: %.2f and %.2f; most in one write: %d and %d", small_before, large_before, small_before_lists, large_before_lists, small_before_largest, large_before_largest)
	testing.expectf(t, large_before >= 6 * small_before, "a pass on every write walked %.2f postings into 8000 documents, against %.2f into 1000", large_before, small_before)
	testing.expectf(t, large_postings * 100 <= large_before, "the deferred upkeep rewrote %.2f postings per write, against %.2f with a pass on every write", large_postings, large_before)
}

@(test)
a_write_carries_a_small_slice_of_a_pass :: proc(t: ^testing.T) {
	seed := u64(0x5EED_0126)
	fmt.printfln("upkeep slice seed %x", seed)
	per_write, _, largest, short_allowed := upkeep_write_work(t, 8000, 6000, seed)
	fmt.printfln("short documents: %.2f postings rewritten per write, most in one write %d of %d allowed", per_write, largest, short_allowed)
	testing.expectf(t, largest <= short_allowed && short_allowed <= 2 * COLLECT_STEP, "one write rewrote %d postings of short documents, more than %d, or a pass allowed more than %d", largest, short_allowed, 2 * COLLECT_STEP)
	r := Rng{seed}
	fields := [?]Field{field_default("t", .Text)}
	ix: Index
	testing.expect_value(t, init(&ix, definition_default(fields[:]), scoped = true), Error.None)
	defer destroy(&ix)
	documents :: 600
	words :: 40
	text :: proc(i, version: int) -> string {
		sb := strings.builder_make(context.temp_allocator)
		for w in 0 ..< words {
			fmt.sbprintf(&sb, "w%dx%dv%d ", i, w, version if w == 0 else 0)
		}
		return strings.to_string(sb)
	}
	for i in 0 ..< documents {
		_, e := add(&ix, fmt.tprintf("doc:%d", i), []Value{{"t", text(i, 0)}})
		testing.expect_value(t, e, Error.None)
		free_all(context.temp_allocator)
	}
	threshold := max(COLLECT_MINIMUM, documents / COLLECT_SHARE)
	needed := 2 * (words * documents + threshold) / threshold
	testing.expect(t, needed > COLLECT_STEP)
	widest, waited, allowed := 0, 0, 0
	for write in 0 ..< 4000 {
		i := rng_below(&r, documents)
		_, e := add(&ix, fmt.tprintf("doc:%d", i), []Value{{"t", text(i, write + 1)}})
		testing.expect_value(t, e, Error.None)
		walked := ix.upkeep.postings
		_, ue := upkeep(&ix)
		testing.expect_value(t, ue, Error.None)
		widest = max(widest, ix.upkeep.postings - walked)
		waited = max(waited, pending(&ix))
		allowed = max(allowed, ix.sweep.budget)
		free_all(context.temp_allocator)
	}
	fmt.printfln("long documents: most postings rewritten in one write %d, a pass needs %d to %d a write, most documents waiting %d of %d allowed, %d passes", widest, needed, allowed, waited, 2 * threshold, ix.upkeep.collections)
	testing.expectf(t, allowed >= needed && widest > COLLECT_STEP && widest <= allowed, "one write rewrote %d postings of long documents, outside %d to %d", widest, COLLECT_STEP, allowed)
	testing.expectf(t, waited < 2 * threshold, "%d documents waited for collection, the pass fell behind %d", waited, 2 * threshold)
	testing.expect(t, ix.upkeep.collections >= 10)
	_, ce := collect(&ix)
	testing.expect_value(t, ce, Error.None)
	testing.expect_value(t, pending(&ix), 0)
	testing.expect(t, roaring.is_empty(&ix.dirty))
	testing.expect_value(t, ix.postings, upkeep_postings_held(&ix))
	testing.expect_value(t, ix.postings, words * documents)
}

@(test)
an_index_can_be_dropped_in_the_middle_of_a_pass :: proc(t: ^testing.T) {
	fields := [?]Field{field_default("t", .Text)}
	for stop_while_freeing in ([]bool{false, true}) {
		ix: Index
		testing.expect_value(t, init(&ix, definition_default(fields[:]), scoped = true), Error.None)
		for i in 0 ..< 400 {
			_, e := add(&ix, fmt.tprintf("doc:%d", i), []Value{{"t", fmt.tprintf("common shared%d only%d", i % 5, i)}})
			testing.expect_value(t, e, Error.None)
		}
		for i in 0 ..< 150 {
			_, removed := remove(&ix, fmt.tprintf("doc:%d", 2 * i))
			testing.expect(t, removed)
		}
		testing.expect(t, collect_due(&ix))
		testing.expect_value(t, collect_begin(&ix), Error.None)
		testing.expect_value(t, collect_step(&ix, 850 if stop_while_freeing else 90), Error.None)
		testing.expect(t, ix.sweep.active)
		testing.expect_value(t, ix.sweep.freeing, stop_while_freeing)
		testing.expect_value(t, ix.sweep.partial, !stop_while_freeing)
		res := run_query(t, &ix, "common")
		testing.expect_value(t, res.total, 250)
		result_destroy(&res)
		destroy(&ix)
		free_all(context.temp_allocator)
	}
}

@(test)
a_partly_swept_term_can_be_dropped :: proc(t: ^testing.T) {
	fields := [?]Field{field_default("t", .Text)}
	ix: Index
	testing.expect_value(t, init(&ix, definition_default(fields[:]), scoped = true), Error.None)
	defer destroy(&ix)
	for i in 0 ..< 600 {
		text := fmt.tprintf("solo filler%d", i % 5) if i < 300 else fmt.tprintf("other filler%d", i % 5)
		_, e := add(&ix, fmt.tprintf("doc:%d", i), []Value{{"t", text}})
		testing.expect_value(t, e, Error.None)
	}
	solo, known := termdict.lookup(&ix.terms, "solo")
	testing.expect(t, known)
	testing.expect_value(t, u32(solo), u32(0))
	for i in 0 ..< 160 {
		_, removed := remove(&ix, fmt.tprintf("doc:%d", 300 + i))
		testing.expect(t, removed)
	}
	_, first := remove(&ix, "doc:0")
	testing.expect(t, first)
	testing.expect(t, collect_due(&ix))
	testing.expect_value(t, collect_begin(&ix), Error.None)
	testing.expect_value(t, collect_step(&ix, 50), Error.None)
	testing.expect(t, ix.sweep.partial)
	testing.expect_value(t, ix.sweep.term, u32(solo))
	testing.expect(t, ix.sweep.rows != nil && ix.sweep.rows.list == ix.lists[solo])
	for i in 1 ..< 300 {
		_, removed := remove(&ix, fmt.tprintf("doc:%d", i))
		testing.expect(t, removed)
	}
	_, still := termdict.lookup(&ix.terms, "solo")
	testing.expect(t, !still)
	testing.expect(t, !ix.sweep.partial)
	testing.expect(t, ix.sweep.rows != nil && ix.sweep.rows.list == nil)
	_, ce := collect(&ix)
	testing.expect_value(t, ce, Error.None)
	testing.expect_value(t, pending(&ix), 0)
	testing.expect(t, roaring.is_empty(&ix.dirty))
	testing.expect(t, ix.sweep.rows == nil)
	testing.expect_value(t, ix.postings, upkeep_postings_held(&ix))
	res := run_query(t, &ix, "other")
	testing.expect_value(t, res.total, 140)
	result_destroy(&res)
	free_all(context.temp_allocator)
}

@(test)
a_kept_cursor_with_large_scratch_is_released_after_its_step :: proc(t: ^testing.T) {
	fields := [?]Field{field_default("t", .Text)}
	ix: Index
	testing.expect_value(t, init(&ix, definition_default(fields[:]), scoped = true), Error.None)
	defer destroy(&ix)
	long := strings.repeat("echo ", 64, context.temp_allocator)
	for i in 0 ..< 400 {
		_, e := add(&ix, fmt.tprintf("doc:%d", i), []Value{{"t", fmt.tprintf("%sitem%d", long, i)}})
		testing.expect_value(t, e, Error.None)
	}
	for i in 0 ..< 130 {
		_, removed := remove(&ix, fmt.tprintf("doc:%d", 2 * i))
		testing.expect(t, removed)
	}
	testing.expect(t, collect_due(&ix))
	testing.expect_value(t, collect_begin(&ix), Error.None)
	testing.expect_value(t, collect_step(&ix, 200), Error.None)
	testing.expect(t, ix.sweep.partial)
	testing.expect(t, ix.sweep.rows == nil)
	_, ce := collect(&ix)
	testing.expect_value(t, ce, Error.None)
	testing.expect_value(t, pending(&ix), 0)
	testing.expect_value(t, ix.postings, upkeep_postings_held(&ix))
	res := run_query(t, &ix, "echo")
	testing.expect_value(t, res.total, 270)
	result_destroy(&res)
	free_all(context.temp_allocator)
}
