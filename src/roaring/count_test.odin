package roaring

import "core:testing"

COUNT_TEST_SEED :: 20261124

count_shape :: proc(r: ^Rng, b: ^Bitmap, shadow: ^map[u32]bool) {
	for key in 0 ..< 4 {
		base := u32(key) << 16
		switch rng_below(r, 5) {
		case 0:
			for _ in 0 ..< rng_below(r, 300) {
				x := base | u32(rng_below(r, 65536))
				add(b, x)
				shadow[x] = true
			}
		case 1:
			for _ in 0 ..< 6000 + rng_below(r, 20000) {
				x := base | u32(rng_below(r, 65536))
				add(b, x)
				shadow[x] = true
			}
		case 2:
			for _ in 0 ..< 1 + rng_below(r, 6) {
				start := rng_below(r, 60000)
				for x in start ..< start + 1 + rng_below(r, 5000) {
					add(b, base | u32(x))
					shadow[base | u32(x)] = true
				}
			}
		case 3:
			for x in 0 ..< 65536 {
				add(b, base | u32(x))
				shadow[base | u32(x)] = true
			}
		case:
		}
	}
	if rng_below(r, 2) == 0 {
		run_optimize(b)
	}
}

@(test)
intersection_count_and_word_fill_match_the_members :: proc(t: ^testing.T) {
	r := Rng{COUNT_TEST_SEED}
	kinds: [Kind][Kind]int
	for round in 0 ..< 60 {
		a, b: Bitmap
		init(&a)
		init(&b)
		defer destroy(&a)
		defer destroy(&b)
		in_a := make(map[u32]bool)
		in_b := make(map[u32]bool)
		defer delete(in_a)
		defer delete(in_b)
		count_shape(&r, &a, &in_a)
		count_shape(&r, &b, &in_b)
		want := 0
		for x in in_a {
			want += int(x in in_b)
		}
		testing.expectf(t, and_count(&a, &b) == want, "seed %d round %d: and_count %d, members in both %d", COUNT_TEST_SEED, round, and_count(&a, &b), want)
		testing.expect_value(t, and_count(&b, &a), want)
		testing.expect_value(t, and_count(&a, &a), len(in_a))
		for key, i in a.keys {
			if j, found := key_search(b.keys[:], key); found {
				kinds[a.containers[i].kind][b.containers[j].kind] += 1
			}
		}
		words := make([]u64, 3 * BITSET_WORDS)
		defer delete(words)
		fill_words(&a, words)
		inside := 0
		for x in in_a {
			if x < 3 << 16 {
				inside += 1
				testing.expect(t, words[x >> 6] >> (x & 63) & 1 == 1)
			}
		}
		testing.expect_value(t, words_count(words), inside)
	}
	for row in kinds {
		for seen in row {
			testing.expect(t, seen > 0, "every pair of container kinds is counted at least once")
		}
	}
}
