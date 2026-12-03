package ftindex

import "core:fmt"
import "core:strings"
import "core:testing"
import "../postings"
import "../roaring"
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

upkeep_postings_held :: proc(ix: ^Index) -> (held: int) {
	for l in ix.lists {
		if l != nil {
			held += postings.length(l)
		}
	}
	return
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
