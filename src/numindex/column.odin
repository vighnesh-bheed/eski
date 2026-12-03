package numindex

import "base:intrinsics"

COLUMN_ABSENT :: u8(0)

COLUMN_SINGLE :: u8(1)

COLUMN_SEVERAL :: u8(2)

column_fill :: proc "contextless" (ix: ^Index, base: u32, members: []u64, ranks: []u32, values: []f64, states: []u8) -> (visited: int) #no_bounds_check {
	words := u64(len(members))
	for &leaf in ix.leaves {
		visited += len(leaf.entries)
		for e in leaf.entries {
			off := u64(e.doc) - u64(base)
			at := off >> 6
			if at >= words {
				continue
			}
			word := members[at]
			bit := u64(1) << (off & 63)
			if word & bit == 0 {
				continue
			}
			rank := int(ranks[at]) + int(intrinsics.count_ones(word & (bit - 1)))
			if states[rank] == COLUMN_ABSENT {
				values[rank] = e.value
				states[rank] = COLUMN_SINGLE
			} else {
				states[rank] = COLUMN_SEVERAL
			}
		}
	}
	return
}

column_fill_dense :: proc "contextless" (ix: ^Index, values: []f64, states: []u8) -> (visited: int) #no_bounds_check {
	limit := u64(len(states))
	for &leaf in ix.leaves {
		visited += len(leaf.entries)
		for e in leaf.entries {
			if u64(e.doc) >= limit {
				continue
			}
			if states[e.doc] == COLUMN_ABSENT {
				values[e.doc] = e.value
				states[e.doc] = COLUMN_SINGLE
			} else {
				states[e.doc] = COLUMN_SEVERAL
			}
		}
	}
	return
}
