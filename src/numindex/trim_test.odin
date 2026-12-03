package numindex

import "core:slice"
import "core:testing"

TRIM_TEST_SEED :: 0x7A11

trim_capacity :: proc(ix: ^Index) -> (entries, capacity: int) {
	for &leaf in ix.leaves {
		entries += len(leaf.entries)
		capacity += cap(leaf.entries)
	}
	return
}

trim_agrees :: proc(t: ^testing.T, r: ^Rng, ix: ^Index, shadow: []Pair) -> bool {
	for _ in 0 ..< 30 {
		lo, hi := random_bound(r), random_bound(r)
		want := make([dynamic]u32, context.temp_allocator)
		for p in shadow {
			if above_low(p.value, lo) && below_high(p.value, hi) {
				append(&want, p.doc)
			}
		}
		slice.sort(want[:])
		uniq := slice.unique(want[:])
		got := make([dynamic]u32, context.temp_allocator)
		testing.expect_value(t, range_docs(ix, lo, hi, &got), Error.None)
		if !testing.expectf(t, slice.equal(got[:], uniq), "seed %x: range %v %v", TRIM_TEST_SEED, lo, hi) {
			return false
		}
	}
	return true
}

@(test)
trimmed_leaves_hold_the_same_entries_and_grow_again :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r := Rng{TRIM_TEST_SEED}
	ix: Index
	init(&ix)
	defer destroy(&ix)
	shadow := make([dynamic]Pair)
	defer delete(shadow)
	for doc in 1 ..= 6000 {
		p := Pair{doc = u32(doc), value = random_value(&r)}
		added, err := add(&ix, p.doc, p.value)
		testing.expect(t, added && err == .None)
		append(&shadow, p)
	}
	entries, before := trim_capacity(&ix)
	testing.expect_value(t, entries, 6000)
	trim(&ix)
	kept, after := trim_capacity(&ix)
	testing.expect_value(t, kept, 6000)
	testing.expect(t, after < before && after <= 6000 + LEAF_TRIMMED * len(ix.leaves), "a trimmed leaf holds its entries and no spare room above the floor")
	testing.expect(t, trim_agrees(t, &r, &ix, shadow[:]))
	for doc in 6001 ..= 9000 {
		p := Pair{doc = u32(doc), value = random_value(&r)}
		added, err := add(&ix, p.doc, p.value)
		testing.expect(t, added && err == .None)
		append(&shadow, p)
	}
	for i := 0; i < len(shadow); i += 3 {
		testing.expect(t, remove(&ix, shadow[i].doc, shadow[i].value))
	}
	rest := make([dynamic]Pair, context.temp_allocator)
	for p, i in shadow {
		if i % 3 != 0 {
			append(&rest, p)
		}
	}
	testing.expect_value(t, count(&ix), len(rest))
	testing.expect(t, trim_agrees(t, &r, &ix, rest[:]))
	trim(&ix)
	testing.expect(t, trim_agrees(t, &r, &ix, rest[:]))
	for i in 1 ..< len(ix.firsts) {
		testing.expect(t, entry_less(ix.firsts[i - 1], ix.firsts[i]))
	}
	small: Index
	init(&small)
	defer destroy(&small)
	for doc in 1 ..= 40 {
		added, err := add(&small, u32(doc), f64(doc % 9))
		testing.expect(t, added && err == .None)
	}
	testing.expect_value(t, len(small.leaves), 1)
	testing.expectf(t, cap(small.leaves[0].entries) <= 2 * 40 + 8, "a lone leaf of 40 entries holds room for %d", cap(small.leaves[0].entries))
	trim(&small)
	testing.expect_value(t, cap(small.leaves[0].entries), 40)
	added, err := add(&small, 41, 3)
	testing.expect(t, added && err == .None)
	testing.expectf(t, cap(small.leaves[0].entries) <= 2 * 41 + 8, "a lone trimmed leaf regrew to room for %d", cap(small.leaves[0].entries))
}
