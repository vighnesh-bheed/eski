package main

import "core:slice"
import fi "ftindex"

Search_Work_Kind :: enum {
	Offered,
	Ordered,
	Compared,
	Rows,
	Documents,
	Paths,
	Deadline_Checks,
	Clock_Reads,
	Fields,
	Entries,
	Cell_Blocks,
	Tokens,
	Second_Passes,
	Page_Rejects,
	Keyed,
}

@(thread_local)
search_work: [Search_Work_Kind]int
search_work_whole: bool

search_work_note :: #force_inline proc "contextless" (kind: Search_Work_Kind, n := 1) {
	when ODIN_TEST {
		search_work[kind] += n
	}
}

Search_Walk_Work :: struct {
	walk:   fi.Walk_Work,
	search: [Search_Work_Kind]int,
	plain:  [Search_Plain_Work]int,
	live:   [Search_Live_Work]int,
	direct: [FT_Direct_Work]int,
}

search_walk_work_take :: proc "contextless" () -> (taken: Search_Walk_Work) {
	taken = Search_Walk_Work{fi.walk_work_take(), search_work, search_plain_work, search_live_work, ft_direct_work}
	search_work = {}
	search_plain_work = {}
	search_live_work = {}
	ft_direct_work = {}
	return
}

search_walk_work_carry :: proc "contextless" (w: Search_Walk_Work) {
	fi.walk_work_carry(w.walk)
	for n, kind in w.search {
		search_work[kind] += n
	}
	for n, kind in w.plain {
		search_plain_work[kind] += n
	}
	for n, kind in w.live {
		search_live_work[kind] += n
	}
	for n, kind in w.direct {
		ft_direct_work[kind] += n
	}
}

search_order_whole :: #force_inline proc "contextless" () -> bool {
	when ODIN_TEST {
		return search_work_whole
	} else {
		return false
	}
}

when ODIN_TEST {
	search_row_less :: proc(a, b: Search_Row, ctx: rawptr) -> bool {
		search_work[.Compared] += 1
		return search_row_before(a, b, ctx)
	}

	ft_row_less :: proc(a, b: FT_Row, ctx: rawptr) -> bool {
		search_work[.Compared] += 1
		return ft_row_before(a, b, ctx)
	}
} else {
	search_row_less :: search_row_before
	ft_row_less :: ft_row_before
}

Search_Deadline_Carry :: struct {
	armed:    bool,
	deadline: u64,
}

@(thread_local)
search_deadline_carry: Search_Deadline_Carry

@(thread_local)
search_deadline_seen: [2]u64

search_deadline_sampled :: proc(ctx: rawptr) -> bool {
	state := (^Search_Query_State)(ctx)
	search_work_note(.Deadline_Checks)
	if state.expired || state.deadline == 0 {
		return state.expired
	}
	due := state.checks % SEARCH_DEADLINE_STRIDE == 0
	state.checks += 1
	if due || search_order_whole() {
		if search_deadline_carry.armed {
			search_deadline_carry = {false, state.deadline}
			when ODIN_TEST {
				search_deadline_seen[0] = state.deadline
			}
		}
		return search_deadline_reached(ctx)
	}
	return false
}

search_window :: proc "contextless" (offset, count: int) -> int {
	if offset < 0 || count < 0 || offset > max(int) - count {
		return max(int)
	}
	return offset + count
}

rows_sift :: proc(h: []$T, at: int, less: proc(a, b: T, ctx: rawptr) -> bool, ctx: rawptr) {
	k := at
	n := len(h)
	x := h[k]
	for {
		child := 2 * k + 1
		if child >= n {
			break
		}
		if child + 1 < n && less(h[child], h[child + 1], ctx) {
			child += 1
		}
		if !less(x, h[child], ctx) {
			break
		}
		h[k] = h[child]
		k = child
	}
	h[k] = x
}

rows_in_order :: proc(rows: []$T, less: proc(a, b: T, ctx: rawptr) -> bool, ctx: rawptr) -> bool {
	for i in 1 ..< len(rows) {
		if less(rows[i], rows[i - 1], ctx) {
			return false
		}
	}
	return true
}

rows_first :: proc(rows: []$T, keep: int, less: proc(a, b: T, ctx: rawptr) -> bool, ctx: rawptr, ordered := true) {
	n := len(rows)
	search_work_note(.Offered, n)
	if search_order_whole() {
		slice.sort_by_with_data(rows, less, ctx)
		search_work_note(.Ordered, n)
		return
	}
	k := min(keep, n)
	if k <= 0 || (k == n && !ordered) {
		return
	}
	if ordered && k > n / 2 {
		if !rows_in_order(rows, less, ctx) {
			slice.sort_by_with_data(rows, less, ctx)
			search_work_note(.Ordered, n)
		}
		return
	}
	heap := rows[:k]
	for at := k / 2 - 1; at >= 0; at -= 1 {
		rows_sift(heap, at, less, ctx)
	}
	for i in k ..< n {
		if less(rows[i], heap[0], ctx) {
			rows[i], heap[0] = heap[0], rows[i]
			rows_sift(heap, 0, less, ctx)
		}
	}
	if !ordered {
		return
	}
	for end := k - 1; end > 0; end -= 1 {
		heap[0], heap[end] = heap[end], heap[0]
		rows_sift(heap[:end], 0, less, ctx)
	}
	search_work_note(.Ordered, k)
}

search_rows_first :: proc(rows: []Search_Row, keep: int, sort: ^Search_Sort, ordered := true) {
	rows_first(rows, keep, search_row_less, sort, ordered)
}

ft_order_class :: proc "contextless" (value: FT_Value) -> int {
	switch _ in value {
	case string:
		return 1
	case f64, i64, FT_Json_Double:
		return 2
	case []FT_Value, FT_Object:
		return 3
	}
	return 0
}

ft_order_total :: proc(rows: []FT_Row, order: []FT_Order) -> bool {
	for column in order {
		seen := 0
		for &row in rows {
			value, _ := ft_cell_get(row.cells[:], column.name)
			class := ft_order_class(value)
			if class == 0 {
				continue
			}
			if class == 3 || (seen != 0 && class != seen) {
				return false
			}
			seen = class
		}
	}
	return true
}

FT_KEYED_SORT_ROWS :: 16

FT_Order_Keys :: struct {
	orders:  []FT_Order,
	values:  []FT_Value,
	held:    []bool,
	ids:     []u32,
	places:  []int,
	width:   int,
	numeric: bool,
}

ft_key_before :: proc(a, b: u32, ctx: rawptr) -> bool {
	keys := (^FT_Order_Keys)(ctx)
	search_work_note(.Compared)
	if keys.numeric {
		left, right := keys.values[a].(f64), keys.values[b].(f64)
		if left != right {
			return left > right if keys.orders[0].desc else left < right
		}
	} else {
		x, y := int(a) * keys.width, int(b) * keys.width
		for order, j in keys.orders {
			has_left, has_right := keys.held[x + j], keys.held[y + j]
			if has_left != has_right {
				return has_left
			}
			if cmp := ft_compare(keys.values[x + j], keys.values[y + j]); cmp != 0 {
				return cmp > 0 if order.desc else cmp < 0
			}
		}
	}
	if labels_on {
		return keys.places[a] < keys.places[b]
	}
	if len(keys.orders) != 0 && keys.ids[a] != keys.ids[b] {
		return keys.ids[a] > keys.ids[b] if keys.orders[0].desc else keys.ids[a] < keys.ids[b]
	}
	return keys.places[a] < keys.places[b]
}

ft_rows_keyed_sort :: proc(rows: []FT_Row, order: []FT_Order) {
	a := context.temp_allocator
	n, width := len(rows), len(order)
	keys := FT_Order_Keys{orders = order, width = width, numeric = width == 1 && !labels_on}
	keys.values = make([]FT_Value, n * width, a)
	keys.held = make([]bool, n * width, a)
	keys.ids = make([]u32, n, a)
	keys.places = make([]int, n, a)
	turn := make([]u32, n, a)
	for &row, i in rows {
		for column, j in order {
			keys.values[i * width + j], keys.held[i * width + j] = ft_cell_get(row.cells[:], column.name)
		}
		if keys.numeric {
			value, ok := keys.values[i].(f64)
			keys.numeric = keys.held[i] && ok && value == value
		}
		keys.ids[i] = row.doc.id
		keys.places[i] = row.order
		turn[i] = u32(i)
	}
	search_work_note(.Offered, n)
	sorted := true
	for i in 1 ..< n {
		if ft_key_before(turn[i], turn[i - 1], &keys) {
			sorted = false
			break
		}
	}
	if sorted {
		return
	}
	if keys.numeric {
		search_work_note(.Keyed)
	}
	slice.sort_by_with_data(turn, ft_key_before, &keys)
	search_work_note(.Ordered, n)
	for start in 0 ..< n {
		if int(turn[start]) == start {
			continue
		}
		held := rows[start]
		at := start
		for {
			from := int(turn[at])
			turn[at] = u32(at)
			if from == start {
				rows[at] = held
				break
			}
			rows[at] = rows[from]
			at = from
		}
	}
}

ft_rows_first :: proc(rows: []FT_Row, keep: int, order: []FT_Order) {
	local := order
	wanted := keep
	total, judged := false, false
	if wanted < len(rows) && !search_order_whole() {
		total, judged = ft_order_total(rows, order), true
		if !total {
			wanted = len(rows)
		}
	}
	n := len(rows)
	if !search_order_whole() && len(order) != 0 && n >= FT_KEYED_SORT_ROWS && n <= int(max(u32)) && min(wanted, n) > n / 2 {
		if !judged {
			total = ft_order_total(rows, order)
		}
		if total {
			ft_rows_keyed_sort(rows, order)
			return
		}
	}
	rows_first(rows, wanted, ft_row_less, &local)
}

SEARCH_RADIX_BITS :: 11
SEARCH_RADIX_SMALL :: 64

search_hits_by_id :: proc(hits: []fi.Hit) {
	n := len(hits)
	top: u32
	sorted := true
	for hit, i in hits {
		top = max(top, hit.doc)
		sorted = sorted && (i == 0 || hits[i - 1].doc <= hit.doc)
	}
	if sorted {
		return
	}
	if n < SEARCH_RADIX_SMALL {
		slice.sort_by(hits, proc(a, b: fi.Hit) -> bool {
			return a.doc < b.doc
		})
		return
	}
	scratch := make([]fi.Hit, n, context.temp_allocator)
	from, to := hits, scratch
	mask := (u32(1) << SEARCH_RADIX_BITS) - 1
	for shift: uint = 0; shift < 32 && (top >> shift) != 0; shift += SEARCH_RADIX_BITS {
		counts: [1 << SEARCH_RADIX_BITS]int
		for hit in from {
			counts[(hit.doc >> shift) & mask] += 1
		}
		at := 0
		for &count in counts {
			count, at = at, at + count
		}
		for hit in from {
			slot := (hit.doc >> shift) & mask
			to[counts[slot]] = hit
			counts[slot] += 1
		}
		from, to = to, from
	}
	if raw_data(from) != raw_data(hits) {
		copy(hits, from)
	}
}

Search_Pick :: struct {
	sort:   ^Search_Sort,
	keep:   int,
	now:    u64,
	source: Search_Json_Source,
	heaped: bool,
}

search_rows_wanted :: proc(kept: []Search_Row, row: ^Search_Row, pick: ^Search_Pick) -> bool {
	search_work_note(.Offered)
	if len(kept) < pick.keep {
		return true
	}
	if pick.keep <= 0 {
		return false
	}
	if !pick.heaped {
		for at := len(kept) / 2 - 1; at >= 0; at -= 1 {
			rows_sift(kept, at, search_row_less, pick.sort)
		}
		pick.heaped = true
	}
	return search_row_less(row^, kept[0], pick.sort)
}

search_rows_place :: proc(kept: ^[dynamic]Search_Row, row: Search_Row, pick: ^Search_Pick) {
	if len(kept) < pick.keep {
		search_work_note(.Rows)
		append(kept, row)
		return
	}
	kept[0] = row
	rows_sift(kept[:], 0, search_row_less, pick.sort)
}

search_rows_settle :: proc(kept: []Search_Row, pick: ^Search_Pick) {
	if pick.heaped {
		for end := len(kept) - 1; end > 0; end -= 1 {
			kept[0], kept[end] = kept[end], kept[0]
			rows_sift(kept[:end], 0, search_row_less, pick.sort)
		}
		search_work_note(.Ordered, len(kept))
	} else if search_order_whole() || !rows_in_order(kept, search_row_less, pick.sort) {
		slice.sort_by_with_data(kept, search_row_less, pick.sort)
		search_work_note(.Ordered, len(kept))
	}
}
