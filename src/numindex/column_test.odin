package numindex

import "base:intrinsics"
import "core:testing"

COLUMN_TEST_SEED :: 20261124

@(private = "file")
column_next :: proc(state: ^u64, bound: int) -> int {
	state^ = state^ * 6364136223846793005 + 1442695040888963407
	return int((state^ >> 33) % u64(bound))
}

@(test)
column_fill_gives_each_member_its_single_value :: proc(t: ^testing.T) {
	COUNT :: 3000
	ix: Index
	init(&ix)
	defer destroy(&ix)
	state := u64(COLUMN_TEST_SEED)
	expected := make([]f64, COUNT + 1)
	defer delete(expected)
	entries := make([]int, COUNT + 1)
	defer delete(entries)
	for doc in 1 ..= COUNT {
		if column_next(&state, 10) == 0 {
			continue
		}
		value := f64(column_next(&state, 500)) - 250
		if column_next(&state, 40) == 0 {
			value = -0.0
		}
		added, err := add(&ix, u32(doc), value)
		testing.expect(t, added && err == .None)
		expected[doc] = value
		entries[doc] = 1
		if column_next(&state, 15) == 0 {
			again, _ := add(&ix, u32(doc), value + 1000)
			entries[doc] += int(again)
		}
	}
	bases := [?]u32{1, 7, 640, 2999}
	for base in bases {
		span := COUNT + 1 - int(base)
		words := (span + 63) / 64
		members := make([]u64, words)
		defer delete(members)
		ranks := make([]u32, words)
		defer delete(ranks)
		for off in 0 ..< span {
			if column_next(&state, 3) != 0 {
				members[off >> 6] |= u64(1) << uint(off & 63)
			}
		}
		total := 0
		for word, at in members {
			ranks[at] = u32(total)
			total += int(intrinsics.count_ones(word))
		}
		values := make([]f64, total)
		defer delete(values)
		states := make([]u8, total)
		defer delete(states)
		visited := column_fill(&ix, base, members, ranks, values, states)
		testing.expect_value(t, visited, count(&ix))
		rank := 0
		for off in 0 ..< span {
			if members[off >> 6] & (u64(1) << uint(off & 63)) == 0 {
				continue
			}
			doc := int(base) + off
			want := COLUMN_ABSENT
			if entries[doc] == 1 {
				want = COLUMN_SINGLE
			} else if entries[doc] > 1 {
				want = COLUMN_SEVERAL
			}
			if states[rank] != want || (want == COLUMN_SINGLE && values[rank] != canonical(expected[doc])) {
				testing.expectf(t, false, "seed %d base %d: document %d has state %d and value %v, wanted state %d and value %v", COLUMN_TEST_SEED, base, doc, states[rank], values[rank], want, expected[doc])
				return
			}
			rank += 1
		}
		testing.expect_value(t, rank, total)
	}
	for limit in ([?]int{0, 1, 700, COUNT + 1, COUNT + 50}) {
		values := make([]f64, limit)
		defer delete(values)
		states := make([]u8, limit)
		defer delete(states)
		testing.expect_value(t, column_fill_dense(&ix, values, states), count(&ix))
		for doc in 1 ..< limit {
			want := COLUMN_ABSENT
			if doc <= COUNT && entries[doc] == 1 {
				want = COLUMN_SINGLE
			} else if doc <= COUNT && entries[doc] > 1 {
				want = COLUMN_SEVERAL
			}
			if states[doc] != want || (want == COLUMN_SINGLE && values[doc] != canonical(expected[doc])) {
				testing.expectf(t, false, "seed %d limit %d: document %d has state %d and value %v, wanted state %d", COLUMN_TEST_SEED, limit, doc, states[doc], values[doc], want)
				return
			}
		}
	}
	empty: Index
	init(&empty)
	defer destroy(&empty)
	testing.expect_value(t, column_fill(&empty, 1, nil, nil, nil, nil), 0)
	testing.expect_value(t, column_fill_dense(&empty, nil, nil), 0)
}
