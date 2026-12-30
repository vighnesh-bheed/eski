package main

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import fi "ftindex"
import "numindex"
import ow "owner"

@(private = "file")
RANKED_KEYS :: 200

@(private = "file")
RANKED_QUERIES :: 110

@(private = "file")
RANKED_HELD :: 300

@(private = "file")
Ranked_Work :: struct {
	engine: [fi.Execute_Work]int,
	plain:  [Search_Plain_Work]int,
	search: [Search_Work_Kind]int,
}

@(private = "file")
Ranked_Sum :: struct {
	ordered: int,
	left:    int,
	mixed:   int,
	refused: int,
	redone:  int,
}

@(private = "file")
Ranked_Row :: struct {
	name:    string,
	value:   f64,
	present: bool,
}

@(private = "file")
Ranked_Shape :: struct {
	query:     string,
	direction: string,
	offset:    string,
	window:    int,
}

@(private = "file")
ranked_texts := [?]string{"*", "alpha", "@g:{t1}", "@n:[2 8]", "@m:[3 9] alpha", "-alpha", "alpha|delta", "@m:[(3 +inf]", "@g:{t2} @n:[-inf 5]", "nothing"}

@(private = "file")
ranked_fields := [?]string{"n", "m", "v"}

@(private = "file")
ranked_limits := [?][2]string{{"0", "10"}, {"5", "10"}, {"0", "1"}, {"37", "5"}, {"0", "400"}, {"190", "20"}, {"2", "3"}}

@(private = "file")
ranked_words := [?]string{"alpha", "alpha beta", "beta gamma", "delta", "alpha beta gamma delta"}

@(private = "file")
ranked_numbers := [?]string{"0", "-0.0", "1", "2", "3", "5", "8", "13", "2.5", "-7", "1e2", "9007199254740993"}

@(private = "file")
ranked_open :: proc(t: ^testing.T, s: ^Scoped_Test, mode: Scoped_Mode) -> bool {
	if !scoped_open(t, s, mode) {
		return false
	}
	lowest := scoped_places[mode][len(scoped_places[mode]) - 1]
	testing.expect_value(t, scoped_run(s, lowest, "FT.CREATE", "rh", "PREFIX", "1", "rh:", "SCHEMA", "t", "TEXT", "g", "TAG", "n", "NUMERIC", "SORTABLE", "m", "NUMERIC"), "+OK\r\n")
	testing.expect_value(t, scoped_run(s, lowest, "FT.CREATE", "rj", "ON", "JSON", "PREFIX", "1", "rj:", "SCHEMA", "$.t", "AS", "t", "TEXT", "$.g", "AS", "g", "TAG", "$.n", "AS", "n", "NUMERIC", "$.m", "AS", "m", "NUMERIC", "$.v[*]", "AS", "v", "NUMERIC"), "+OK\r\n")
	return true
}

@(private = "file")
ranked_close :: proc(s: ^Scoped_Test) {
	if s.opened {
		for name in ([]string{"rh", "rj"}) {
			if index := search_find(name, ow.SHARED_BOTTOM); index != nil {
				search_index_drop(index, false)
			}
		}
	}
	scoped_close(s)
}

@(private = "file")
ranked_ask :: proc(s: ^Scoped_Test, reader: Scoped_Place, args: []string, whole: bool) -> (reply: string, work: Ranked_Work) {
	saved := search_work_whole
	search_work_whole = whole
	search_work = {}
	search_plain_work = {}
	fi.execute_work = {}
	reply = scoped_run(s, reader, ..args)
	work = {fi.execute_work, search_plain_work, search_work}
	search_work_whole = saved
	search_work = {}
	search_plain_work = {}
	fi.execute_work = {}
	return
}

@(private = "file")
ranked_both :: proc(t: ^testing.T, s: ^Scoped_Test, reader: Scoped_Place, args: []string, loc := #caller_location) -> (reply: string, whole, part: Ranked_Work) {
	want: string
	want, whole = ranked_ask(s, reader, args, true)
	reply, part = ranked_ask(s, reader, args, false)
	if reply != want || len(reply) == 0 || reply[0] == '-' {
		testing.expectf(t, false, "seed %d, %v at %v: %v\nwhole: %q\nwalk:  %q", WALK_TEST_SEED, s.mode, reader, args, want, reply, loc = loc)
	}
	return
}

@(private = "file")
ranked_sees :: proc(s: ^Scoped_Test, reader: Scoped_Place, key: string) -> bool {
	return scoped_run(s, reader, "EXISTS", key) == ":1\r\n"
}

@(private = "file")
ranked_partitions :: proc(s: ^Scoped_Test, reader: Scoped_Place) -> (visible: int) {
	for _, at in scoped_places[s.mode] {
		visible += int(ranked_sees(s, reader, fmt.tprintf("rh:%d", at)))
	}
	return
}

@(private = "file")
ranked_names :: proc(reply: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	lines := strings.split(reply, "\r\n", context.temp_allocator)
	for at := 3; at < len(lines); at += 2 {
		append(&out, lines[at])
	}
	return out[:]
}

@(private = "file")
ranked_document :: proc(s: ^Scoped_Test, place: Scoped_Place, i: int) {
	text, group := ranked_words[walk_next(&s.random, len(ranked_words))], fmt.tprintf("t%d", i % 5)
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "HSET", fmt.tprintf("rh:%d", i), "t", text, "g", group)
	json := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&json, "{{\"t\":\"%s\",\"g\":\"%s\"", text, group)
	if walk_next(&s.random, 10) != 0 {
		number := ranked_numbers[walk_next(&s.random, len(ranked_numbers))]
		append(&args, "n", number)
		fmt.sbprintf(&json, ",\"n\":%s", number)
	}
	if walk_next(&s.random, 4) != 0 {
		number := fmt.tprintf("%d", walk_next(&s.random, 12))
		append(&args, "m", number)
		fmt.sbprintf(&json, ",\"m\":%s", number)
	}
	switch walk_next(&s.random, 60) {
	case 0:
		fmt.sbprintf(&json, ",\"v\":[%d,%d]", walk_next(&s.random, 20), walk_next(&s.random, 20))
	case 1 ..= 45:
		fmt.sbprintf(&json, ",\"v\":[%d]", walk_next(&s.random, 20))
	}
	strings.write_string(&json, "}")
	scoped_run(s, place, ..args[:])
	scoped_run(s, place, "JSON.SET", fmt.tprintf("rj:%d", i), "$", strings.to_string(json))
}

@(private = "file")
ranked_fill :: proc(s: ^Scoped_Test, i: int) {
	places := scoped_places[s.mode]
	hash, json := fmt.tprintf("rh:%d", i), fmt.tprintf("rj:%d", i)
	#reverse for place in places {
		scoped_run(s, place, "DEL", hash)
		scoped_run(s, place, "DEL", json)
	}
	for place, at in places {
		switch {
		case walk_next(&s.random, 10) == 0:
			scoped_run(s, place, "SET", hash, "shadow")
			scoped_run(s, place, "SET", json, "shadow")
		case at == len(places) - 1 || walk_next(&s.random, 3) == 0:
			ranked_document(s, place, i)
		}
	}
}

@(private = "file")
ranked_change :: proc(s: ^Scoped_Test, i: int) -> (lowered: bool) {
	places := scoped_places[s.mode]
	place := places[walk_next(&s.random, len(places))]
	hash, json := fmt.tprintf("rh:%d", i), fmt.tprintf("rj:%d", i)
	switch walk_next(&s.random, 9) {
	case 0:
		ranked_fill(s, i)
	case 1:
		scoped_run(s, place, "HDEL", hash, "n")
		scoped_run(s, place, "JSON.DEL", json, "$.n")
	case 2:
		scoped_run(s, place, "PEXPIRE", hash, "5000")
		scoped_run(s, place, "PEXPIRE", json, "5000")
	case 3:
		scoped_run(s, place, "HPEXPIRE", hash, "5000", "FIELDS", "1", "n")
	case 4:
		scoped_run(s, place, "HPEXPIRE", hash, "5000", "FIELDS", "1", "m")
		scoped_run(s, place, "HPEXPIRE", hash, "2000", "FIELDS", "1", "m")
	case 5:
		scoped_run(s, place, "DEL", hash)
		scoped_run(s, place, "DEL", json)
	case 6:
		#reverse for other in places {
			scoped_run(s, other, "DEL", hash)
			scoped_run(s, other, "DEL", json)
		}
		ranked_document(s, place, i)
		if s.mode != .Owners {
			lowered = scoped_run(s, place, "LABEL", "DECLASSIFY", hash, "U") == "+OK\r\n"
			scoped_run(s, place, "LABEL", "DECLASSIFY", json, "U")
		}
	}
	return
}

@(private = "file")
ranked_rounds :: proc(t: ^testing.T, s: ^Scoped_Test, sum: ^Ranked_Sum) {
	for _ in 0 ..< RANKED_QUERIES {
		json := walk_next(&s.random, 2) == 0
		args := make([dynamic]string, context.temp_allocator)
		append(&args, "FT.SEARCH", "rj" if json else "rh", ranked_texts[walk_next(&s.random, len(ranked_texts))])
		field := ranked_fields[walk_next(&s.random, len(ranked_fields) if json else 2)]
		append(&args, "SORTBY", field, "ASC" if walk_next(&s.random, 2) == 0 else "DESC")
		limit := ranked_limits[walk_next(&s.random, len(ranked_limits))]
		append(&args, "LIMIT", limit[0], limit[1], "DIALECT", "2")
		switch walk_next(&s.random, 4) {
		case 0:
			append(&args, "NOCONTENT")
		case 1:
			append(&args, "NOCONTENT", "WITHSORTKEYS")
		case 2:
			append(&args, "RETURN", "2", "n", "m")
		case:
			append(&args, "WITHSORTKEYS", "RETURN", "1", "m")
		}
		if walk_next(&s.random, 10) == 0 {
			prefix := "rj" if json else "rh"
			append(&args, "INKEYS", "3", fmt.tprintf("%s:%d", prefix, walk_next(&s.random, RANKED_KEYS)), fmt.tprintf("%s:%d", prefix, walk_next(&s.random, RANKED_KEYS)), "none")
		}
		s.conns[.Asker].resp = u8(2 + walk_next(&s.random, 2))
		reader := scoped_readers[s.mode][walk_next(&s.random, len(scoped_readers[s.mode]))]
		_, _, part := ranked_both(t, s, reader, args[:])
		sum.ordered += part.engine[.Ordered]
		sum.left += part.engine[.Unordered]
		sum.mixed += int(part.engine[.Ordered] > 0 && part.engine[.Unordered] > 0)
		sum.refused += part.plain[.Refused]
		sum.redone += part.plain[.Redone]
		free_all(context.temp_allocator)
	}
	s.conns[.Asker].resp = 2
}

@(test)
scoped_order_walk_answers_as_the_whole_sort :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in Scoped_Mode {
		s: Scoped_Test
		if ranked_open(t, &s, mode) {
			sum: Ranked_Sum
			for i in 0 ..< RANKED_KEYS {
				ranked_fill(&s, i)
				free_all(context.temp_allocator)
			}
			ranked_rounds(t, &s, &sum)
			lowered := 0
			for i in 0 ..< RANKED_KEYS {
				lowered += int(ranked_change(&s, i))
				free_all(context.temp_allocator)
			}
			ranked_rounds(t, &s, &sum)
			for _ in 0 ..< 2 {
				srv.now_ms += 3000
				ranked_rounds(t, &s, &sum)
			}
			fmt.printf("scoped order walk, seed %d, %v, %d queries: partitions ordered by the index %d, left to the row sort %d, pages with both %d, refused %d, keys declassified %d\n",
				WALK_TEST_SEED, mode, 4 * RANKED_QUERIES, sum.ordered, sum.left, sum.mixed, sum.refused, lowered)
			testing.expectf(t, sum.ordered > 100 && sum.left > 0 && sum.mixed > 0, "%v: %v", mode, sum)
			testing.expectf(t, sum.refused == sum.redone, "%v: %d pages were refused and %d done again", mode, sum.refused, sum.redone)
			testing.expectf(t, (lowered > 0) == (mode != .Owners), "%v: %d keys were declassified", mode, lowered)
		}
		ranked_close(&s)
	}
}

@(test)
scoped_order_walk_closes_ties_by_key_name :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in Scoped_Mode {
		s: Scoped_Test
		if ranked_open(t, &s, mode) {
			places := scoped_places[mode]
			for i in 0 ..< 240 {
				scoped_run(&s, places[i % len(places)], "HSET", fmt.tprintf("rh:%03d", 239 - i), "n", "0" if i % 2 == 0 else "-0", "m", "5")
			}
			for reader in scoped_readers[mode] {
				names := ranked_names(scoped_run(&s, reader, "FT.SEARCH", "rh", "*", "NOCONTENT", "LIMIT", "0", "400"))
				slice.sort(names)
				visible := 0
				for _, at in places {
					visible += int(ranked_sees(&s, reader, fmt.tprintf("rh:%03d", 239 - at)))
				}
				testing.expectf(t, len(names) == visible * 240 / len(places), "%v at %v: %d names in %d partitions", mode, reader, len(names), visible)
				for field in ([]string{"n", "m"}) {
					for direction in ([]string{"ASC", "DESC"}) {
						shown := make([dynamic]string, context.temp_allocator)
						for offset := 0; offset < len(names); offset += 7 {
							reply, _, part := ranked_both(t, &s, reader, []string{"FT.SEARCH", "rh", "*", "SORTBY", field, direction, "NOCONTENT", "LIMIT", fmt.tprintf("%d", offset), "7"})
							append(&shown, ..ranked_names(reply))
							testing.expectf(t, part.engine[.Ordered] == visible && part.engine[.Unordered] == 0 && part.plain[.Refused] == 0, "%v at %v, %s %s from %d: %v", mode, reader, field, direction, offset, part.engine)
							testing.expectf(t, direction == "ASC" || part.search[.Documents] <= visible * (offset + 7), "%v at %v, %s %s from %d read %d documents", mode, reader, field, direction, offset, part.search[.Documents])
						}
						testing.expectf(t, slice.equal(shown[:], names), "%v at %v, %s %s: %v instead of %v", mode, reader, field, direction, shown, names)
					}
				}
				free_all(context.temp_allocator)
			}
		}
		ranked_close(&s)
	}
}

@(test)
scoped_order_walk_merges_partitions_by_value_then_key :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	for mode in Scoped_Mode {
		s: Scoped_Test
		if ranked_open(t, &s, mode) {
			places := scoped_places[mode]
			for i in 0 ..< 300 {
				number := i * 7 % 300
				args := make([dynamic]string, context.temp_allocator)
				append(&args, "HSET", fmt.tprintf("rh:%03d", number), "t", "alpha")
				if number % 11 != 0 {
					append(&args, "m", fmt.tprintf("%d", number * number % 17))
				}
				scoped_run(&s, places[i % len(places)], ..args[:])
			}
			for reader in scoped_readers[mode] {
				names := ranked_names(scoped_run(&s, reader, "FT.SEARCH", "rh", "*", "NOCONTENT", "LIMIT", "0", "400"))
				for direction in ([]string{"ASC", "DESC"}) {
					rows := make([]Ranked_Row, len(names), context.temp_allocator)
					for name, at in names {
						number := int(name[3] - '0') * 100 + int(name[4] - '0') * 10 + int(name[5] - '0')
						value := f64(number * number % 17)
						rows[at] = {name, value if direction == "ASC" else -value, number % 11 != 0}
					}
					slice.sort_by(rows, proc(a, b: Ranked_Row) -> bool {
						if a.present != b.present {
							return a.present
						}
						if a.present && a.value != b.value {
							return a.value < b.value
						}
						return a.name < b.name
					})
					shown := make([dynamic]string, context.temp_allocator)
					ordered, left := 0, 0
					for offset := 0; offset < len(names); offset += 13 {
						reply, _, part := ranked_both(t, &s, reader, []string{"FT.SEARCH", "rh", "alpha", "SORTBY", "m", direction, "NOCONTENT", "LIMIT", fmt.tprintf("%d", offset), "13"})
						append(&shown, ..ranked_names(reply))
						ordered += part.engine[.Ordered]
						left += part.engine[.Unordered]
					}
					same := len(shown) == len(rows)
					for at := 0; same && at < len(rows); at += 1 {
						same = shown[at] == rows[at].name
					}
					testing.expectf(t, same, "%v at %v, %s: %v instead of %v", mode, reader, direction, shown, rows)
					testing.expectf(t, ordered > 0 && left > 0, "%v at %v, %s: %d partitions were ordered and %d left alone", mode, reader, direction, ordered, left)
				}
				free_all(context.temp_allocator)
			}
		}
		ranked_close(&s)
	}
}

@(test)
scoped_order_walk_bounds_the_work_per_partition :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	shapes := [?]Ranked_Shape{{"*", "ASC", "0", 10}, {"*", "DESC", "20", 30}, {"@g:{t1}", "ASC", "0", 10}, {"@m:[40 +inf]", "ASC", "0", 10}, {"alpha", "DESC", "5", 15}}
	for mode in Scoped_Mode {
		for n in ([]int{400, 4000}) {
			s: Scoped_Test
			if ranked_open(t, &s, mode) {
				places := scoped_places[mode]
				for i in 0 ..< n {
					scoped_run(&s, places[i % len(places)], "HSET", fmt.tprintf("rh:%d", i), "t", "alpha" if i % 4 < 2 else "beta", "g", fmt.tprintf("t%d", i / len(places) % 5), "m", fmt.tprintf("%d", i))
					if i % 256 == 0 {
						free_all(context.temp_allocator)
					}
				}
				reader := scoped_readers[mode][0]
				visible := ranked_partitions(&s, reader)
				for shape in shapes {
					_, whole, part := ranked_both(t, &s, reader, []string{"FT.SEARCH", "rh", shape.query, "SORTBY", "m", shape.direction, "NOCONTENT", "LIMIT", shape.offset, "10", "TIMEOUT", "0"})
					read, walked := part.search[.Documents], part.engine[.Walked]
					fmt.printf("scoped order-walk %v %s sortby m %s limit %s 10 | documents %d in %d visible partitions | before: scored %d, documents read %d | after: scored %d, index entries walked %d, documents read %d\n",
						mode, shape.query, shape.direction, shape.offset, n, visible, whole.engine[.Scored], whole.search[.Documents], part.engine[.Scored], walked, read)
					testing.expectf(t, part.engine[.Ordered] == visible && part.engine[.Scored] == 0 && part.plain[.Refused] == 0, "%v of %d: %v", shape, n, part.engine)
					testing.expectf(t, shape.window <= read && read <= visible * shape.window, "%v of %d read %d documents", shape, n, read)
					testing.expectf(t, walked <= visible * 2 * numindex.LEAF_MAX, "%v of %d walked %d entries", shape, n, walked)
					testing.expectf(t, whole.search[.Documents] >= n * visible / len(places) / 6, "%v of %d: the whole sort read %d documents", shape, n, whole.search[.Documents])
				}
			}
			ranked_close(&s)
		}
	}
}

@(test)
scoped_order_walk_is_refused_when_a_row_disagrees :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	args := []string{"FT.SEARCH", "rh", "*", "SORTBY", "m", "ASC", "NOCONTENT", "WITHSORTKEYS", "LIMIT", "0", "10"}
	for mode in Scoped_Mode {
		s: Scoped_Test
		if ranked_open(t, &s, mode) {
			places := scoped_places[mode]
			for i in 0 ..< 120 {
				scoped_run(&s, places[i % len(places)], "HSET", fmt.tprintf("rh:%d", i), "t", "alpha", "m", fmt.tprintf("%d", 10 * i))
			}
			index := search_find("rh", ow.SHARED_BOTTOM)
			reader := scoped_readers[mode][0]
			visible := ranked_partitions(&s, reader)
			refused := 0
			for place, i in places {
				key, value := fmt.tprintf("rh:%d", i), f64(10 * i)
				seen := int(ranked_sees(&s, reader, key))
				numbers: ^numindex.Index
				id: u32
				for _, part in index.partitions {
					if held, found := fi.lookup(&part.data, key); found {
						numbers, id = part.data.slots[3].numbers, held
					}
				}
				if !testing.expectf(t, numbers != nil, "%v: %s is not indexed", mode, key) {
					continue
				}
				_, _, clean := ranked_both(t, &s, reader, args)
				testing.expectf(t, clean.engine[.Ordered] == visible && clean.plain[.Refused] == 0, "%v, %s: %v and %v", mode, key, clean.engine, clean.plain)
				testing.expect(t, numindex.remove(numbers, id, value))
				numindex.add(numbers, id, value + 0.5)
				_, _, bent := ranked_both(t, &s, reader, args)
				testing.expectf(t, bent.plain[.Refused] == seen && bent.plain[.Redone] == seen, "%v: a bent entry of %s at %v: %v", mode, key, place, bent.plain)
				testing.expect(t, numindex.remove(numbers, id, value + 0.5))
				numindex.add(numbers, id, value)
				scoped_run(&s, place, "HPEXPIRE", key, "5000", "FIELDS", "1", "m")
				scoped_run(&s, place, "HPEXPIRE", key, "2000", "FIELDS", "1", "m")
				srv.now_ms += 3000
				_, _, gone := ranked_both(t, &s, reader, args)
				testing.expectf(t, gone.plain[.Refused] == seen && gone.plain[.Redone] == seen, "%v: a lapsed field of %s at %v: %v", mode, key, place, gone.plain)
				refused += seen
				scoped_run(&s, place, "DEL", key)
				scoped_run(&s, place, "HSET", key, "t", "alpha", "m", fmt.tprintf("%d", 10 * i))
			}
			testing.expectf(t, refused == visible && visible >= 2 && visible < len(places), "%v: %d of %d partitions refused a row", mode, refused, visible)
		}
		ranked_close(&s)
	}
}

@(test)
values_come_from_the_index_of_each_partition :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	args := []string{"FT.SEARCH", "rh", "*", "WITHSCORES", "SORTBY", "m", "DESC", "NOCONTENT", "LIMIT", "0", "10", "TIMEOUT", "0"}
	for mode in Scoped_Mode {
		s: Scoped_Test
		if ranked_open(t, &s, mode) {
			places := scoped_places[mode]
			for i in 0 ..< RANKED_HELD * len(places) {
				scoped_run(&s, places[i % len(places)], "HSET", fmt.tprintf("rh:%d", i), "t", "alpha", "m", fmt.tprintf("%d", 1 + i % 50))
				if i % 256 == 0 {
					free_all(context.temp_allocator)
				}
			}
			reader := scoped_readers[mode][0]
			visible := ranked_partitions(&s, reader)
			_, whole, clean := ranked_both(t, &s, reader, args)
			testing.expectf(t, whole.search[.Documents] == RANKED_HELD * visible && whole.search[.Entries] == 0, "%v: the whole sort read %d documents and %d entries", mode, whole.search[.Documents], whole.search[.Entries])
			testing.expectf(t, clean.search[.Documents] == SEARCH_SORT_READS * visible && clean.search[.Entries] == RANKED_HELD * visible, "%v: %d documents and %d entries were read", mode, clean.search[.Documents], clean.search[.Entries])
			for place, at in places {
				key := fmt.tprintf("rh:%d", at)
				switch {
				case place == scoped_hidden[mode]:
					testing.expect_value(t, scoped_run(&s, place, "PEXPIRE", key, "900000"), ":1\r\n")
					_, _, apart := ranked_both(t, &s, reader, args)
					testing.expectf(t, apart.search == clean.search && apart.engine == clean.engine, "%v: a deadline at %v moved the work of %v", mode, place, reader)
					scoped_run(&s, place, "PERSIST", key)
				case place == reader:
					testing.expect_value(t, scoped_run(&s, place, "PEXPIRE", key, "900000"), ":1\r\n")
					_, _, dated := ranked_both(t, &s, reader, args)
					testing.expectf(t, dated.search[.Documents] == RANKED_HELD + SEARCH_SORT_READS * (visible - 1) && dated.search[.Entries] == RANKED_HELD * (visible - 1), "%v: %d documents and %d entries were read with a key deadline", mode, dated.search[.Documents], dated.search[.Entries])
					scoped_run(&s, place, "PERSIST", key)
				case at == len(places) - 1:
					scoped_run(&s, place, "HPEXPIRE", key, "900000", "FIELDS", "1", "t")
					_, _, dated := ranked_both(t, &s, reader, args)
					testing.expectf(t, dated.search[.Documents] == RANKED_HELD + SEARCH_SORT_READS * (visible - 1) && dated.search[.Entries] == RANKED_HELD * (visible - 1), "%v: %d documents and %d entries were read with a field deadline", mode, dated.search[.Documents], dated.search[.Entries])
				}
			}
		}
		ranked_close(&s)
	}
}
