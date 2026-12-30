package ftindex

import "core:fmt"
import "core:strings"
import "core:testing"
import "../doctable"
import "../text"
import vt "../vsettype"

SORTED_TEST_SEED :: 20261124

SORTED_FIXED_EXCESS :: 1024

Sorted_Model :: struct {
	g, s, n, k: string,
	has_g, has_s, has_n, has_k: bool,
}

sorted_fields :: proc() -> [5]Field {
	return [5]Field {
		{name = "t", source = "t", kind = .Text, weight = 1, separator = ','},
		{name = "g", source = "g", kind = .Tag, weight = 1, separator = ',', sortable = true},
		{name = "s", source = "s", kind = .Text, weight = 1, separator = ',', sortable = true, no_index = true},
		{name = "n", source = "n", kind = .Numeric, weight = 1, separator = ',', sortable = true},
		{name = "k", source = "k", kind = .Numeric, weight = 1, separator = ',', sortable = true, no_index = true},
	}
}

sorted_check :: proc(t: ^testing.T, ix: ^Index, model: ^map[string]Sorted_Model, loc := #caller_location) -> bool {
	live := doctable.count(&ix.docs)
	if !testing.expect_value(t, live, len(model), loc = loc) {
		return false
	}
	folded := make([dynamic]u8, context.temp_allocator)
	holders := make(map[string]int, context.temp_allocator)
	absent := 0
	long := 0
	for key, want in model {
		id, found := lookup(ix, key)
		if !testing.expectf(t, found, "seed %d: %s is not indexed", SORTED_TEST_SEED, key, loc = loc) {
			return false
		}
		texts := [2]struct{field: int, value: string, present: bool}{{1, want.g, want.has_g}, {2, want.s, want.has_s}}
		for item in texts {
			held := sorted_text(sorted_column(ix, item.field), id)
			if !item.present {
				absent += int(item.field == 1)
				if !testing.expectf(t, held == SORTED_ABSENT, "seed %d: %s field %d should be absent, state %d", SORTED_TEST_SEED, key, item.field, held, loc = loc) {
					return false
				}
				continue
			}
			if len(item.value) > SORTED_TEXT_MAX {
				long += int(item.field == 1)
				if !testing.expectf(t, held == SORTED_UNKNOWN, "seed %d: %s field %d is long and should be unknown, state %d", SORTED_TEST_SEED, key, item.field, held, loc = loc) {
					return false
				}
				continue
			}
			if !testing.expectf(t, held >= SORTED_FIRST, "seed %d: %s field %d has no value, state %d", SORTED_TEST_SEED, key, item.field, held, loc = loc) {
				return false
			}
			entry := sorted_entry(sorted_column(ix, item.field), held)
			clear(&folded)
			text.fold(transmute([]u8)item.value, nil, &folded)
			if !testing.expectf(t, entry.raw == item.value && entry.folded == string(folded[:]), "seed %d: %s field %d holds %q and %q for %q", SORTED_TEST_SEED, key, item.field, entry.raw, entry.folded, item.value, loc = loc) {
				return false
			}
			if item.field == 1 {
				holders[item.value] += 1
			}
		}
		numbers := [2]struct{field: int, value: string, present: bool}{{3, want.n, want.has_n}, {4, want.k, want.has_k}}
		for item in numbers {
			bits := sorted_number(sorted_column(ix, item.field), id)
			parsed, good := number_parse(item.value)
			expect := SORTED_NUMBER_ABSENT
			if item.present && good {
				expect = transmute(u64)parsed
			}
			if !testing.expectf(t, bits == expect, "seed %d: %s field %d holds %x, expected %x for %q", SORTED_TEST_SEED, key, item.field, bits, expect, item.value, loc = loc) {
				return false
			}
		}
	}
	tags := sorted_column(ix, 1)
	used := 0
	for &entry in tags.entries {
		if entry.refs == 0 {
			continue
		}
		used += 1
		if !testing.expectf(t, int(entry.refs) == holders[entry.raw], "seed %d: %q is held by %d documents, counted %d", SORTED_TEST_SEED, entry.raw, holders[entry.raw], entry.refs, loc = loc) {
			return false
		}
	}
	testing.expect_value(t, used, len(holders), loc = loc)
	testing.expect_value(t, len(tags.table), len(holders), loc = loc)
	testing.expect_value(t, tags.absent, absent, loc = loc)
	testing.expect_value(t, tags.known, live - long, loc = loc)
	testing.expect_value(t, sorted_complete(ix, tags), long == 0, loc = loc)
	testing.expect_value(t, sorted_complete(ix, sorted_column(ix, 3)), true, loc = loc)
	charged := 0
	for &c in ix.sorted.columns {
		for &entry in c.entries {
			if entry.refs != 0 {
				charged += 256 + 4 * len(entry.raw)
			}
		}
	}
	testing.expect_value(t, ix.sorted.values, charged, loc = loc)
	testing.expect_value(t, sorted_charge(ix, live), charged + 4 * 16 * live, loc = loc)
	return true
}

@(test)
sorted_store_follows_every_write :: proc(t: ^testing.T) {
	fields := sorted_fields()
	plain: Index
	testing.expect_value(t, init(&plain, definition_default(fields[:]), scoped = true), Error.None)
	testing.expect(t, plain.sorted == nil)
	destroy(&plain)
	bare := [1]Field{{name = "t", source = "t", kind = .Text, weight = 1, separator = ','}}
	none: Index
	testing.expect_value(t, init(&none, definition_default(bare[:]), scoped = true, sorted = context.allocator), Error.None)
	testing.expect(t, none.sorted == nil)
	destroy(&none)
	ix: Index
	testing.expect_value(t, init(&ix, definition_default(fields[:]), scoped = true, sorted = context.allocator), Error.None)
	defer destroy(&ix)
	testing.expect(t, ix.sorted != nil)
	testing.expect(t, sorted_column(&ix, 0) == nil)
	model := make(map[string]Sorted_Model, context.temp_allocator)
	r := Rng{SORTED_TEST_SEED}
	tags := [?]string{"red", "Red", "RED", "", "blue,green", " blue", "Straße", "ÉCOLE", "x"}
	numbers := [?]string{"0", "-0", "7", "1e2", "0x10", "inf", "-inf", "3.50", "12345678901234567890", ".5", "007"}
	odd := [?]string{"abc", "", "1e", "nan", "4"}
	long := strings.repeat("L", SORTED_TEXT_MAX + 1, context.temp_allocator)
	edge := strings.repeat("e", SORTED_TEXT_MAX, context.temp_allocator)
	for round in 0 ..< 6000 {
		key := fmt.tprintf("d:%d", rng_below(&r, 900))
		action := rng_below(&r, 10)
		if action < 2 {
			_, found := remove(&ix, key)
			_, modelled := model[key]
			testing.expect_value(t, found, modelled)
			delete_key(&model, key)
		} else if action == 2 {
			to := fmt.tprintf("d:%d", rng_below(&r, 900))
			if _, exists := model[key]; exists && to != key {
				_, renamed := rename(&ix, key, to)
				testing.expect(t, renamed)
				model[to] = model[key]
				delete_key(&model, key)
			}
		} else {
			want: Sorted_Model
			values := make([dynamic]Value, context.temp_allocator)
			append(&values, Value{"t", "alpha beta"})
			if rng_below(&r, 5) != 0 {
				want.g, want.has_g = tags[rng_below(&r, len(tags))], true
				if rng_below(&r, 40) == 0 {
					want.g = edge
				}
				append(&values, Value{"g", want.g})
			}
			if rng_below(&r, 4) != 0 {
				want.s, want.has_s = fmt.tprintf("Title %d", rng_below(&r, 300)), true
				append(&values, Value{"s", want.s})
			}
			if rng_below(&r, 6) != 0 {
				want.n, want.has_n = numbers[rng_below(&r, len(numbers))], true
				append(&values, Value{"n", want.n})
			}
			if rng_below(&r, 3) != 0 {
				want.k, want.has_k = odd[rng_below(&r, len(odd))], true
				append(&values, Value{"k", want.k})
			}
			added, err := add(&ix, key, values[:])
			testing.expect_value(t, err, Error.None)
			testing.expect_value(t, added.outcome, Outcome.Indexed)
			model[key] = want
		}
		if round % 500 == 499 {
			if !sorted_check(t, &ix, &model) {
				return
			}
			if round % 1000 == 999 {
				_, ce := collect(&ix)
				testing.expect_value(t, ce, Error.None)
				if !sorted_check(t, &ix, &model) {
					return
				}
			}
		}
	}
	values := [?]Value{{"t", "alpha"}, {"g", long}}
	_, err := add(&ix, "d:long", values[:])
	testing.expect_value(t, err, Error.None)
	model["d:long"] = {g = long, has_g = true}
	if !sorted_check(t, &ix, &model) {
		return
	}
	limited := [?]Value{{"t", "alpha"}, {"g", "red"}, {"n", "5"}}
	_, err = add(&ix, "d:limited", limited[:], field_limit = 2)
	testing.expect_value(t, err, Error.None)
	id, _ := lookup(&ix, "d:limited")
	testing.expect(t, sorted_text(sorted_column(&ix, 1), id) >= SORTED_FIRST)
	testing.expect_value(t, sorted_text(sorted_column(&ix, 2), id), SORTED_UNKNOWN)
	testing.expect_value(t, sorted_number(sorted_column(&ix, 3), id), SORTED_NUMBER_UNKNOWN)
	testing.expect_value(t, sorted_complete(&ix, sorted_column(&ix, 3)), false)
	remove(&ix, "d:limited")
	for key in model {
		remove(&ix, key)
	}
	clear(&model)
	if !sorted_check(t, &ix, &model) {
		return
	}
	for &c in ix.sorted.columns {
		testing.expect_value(t, c.known, 0)
		testing.expect_value(t, c.absent, 0)
		for &page in c.pages {
			testing.expect(t, page.data == nil && page.held == 0 && page.present == 0)
		}
		for &entry in c.entries {
			testing.expect_value(t, entry.refs, 0)
		}
		testing.expect_value(t, len(c.table), 0)
	}
	testing.expect_value(t, ix.sorted.values, 0)
	testing.expect_value(t, sorted_charge(&ix, 0), 0)
	pages, texts := sorted_bytes(&ix)
	testing.expect(t, pages >= 0 && texts >= 0)
}

Sorted_Shape :: struct {
	name:    string,
	kind:    Field_Kind,
	fields:  int,
	docs:    int,
	covered: int,
	value:   proc(i: int) -> string,
}

sorted_shape_short :: proc(i: int) -> string {
	return fmt.tprintf("A%X", i)
}

sorted_shape_long :: proc(i: int) -> string {
	return fmt.tprintf("%s%08d", strings.repeat("\u023a", (SORTED_TEXT_MAX - 8) / 2, context.temp_allocator), i)
}

sorted_shape_shared :: proc(i: int) -> string {
	return "Red"
}

sorted_shape_number :: proc(i: int) -> string {
	return fmt.tprintf("%d", i)
}

sorted_shape_follow :: proc(t: ^testing.T, shape: ^Sorted_Shape) {
	names := make([]string, shape.fields)
	fields := make([]Field, shape.fields)
	values := make([]Value, shape.fields)
	defer {
		for name in names {
			delete(name)
		}
		delete(names)
		delete(fields)
		delete(values)
	}
	for &name, i in names {
		name = fmt.aprintf("f%d", i)
		fields[i] = field_default(name, shape.kind)
		fields[i].sortable, fields[i].no_index = true, true
	}
	ledger: vt.Ledger
	charge := vt.Charge{root = &ledger}
	ix: Index
	if !testing.expectf(t, init(&ix, definition_default(fields), scoped = true, sorted = vt.charge_allocator(&charge)) == .None, "%s: the index was not made", shape.name) {
		return
	}
	for i in 0 ..< shape.docs {
		held := shape.value(i) if shape.value != nil else ""
		for &value, at in values {
			value = {names[at], held}
		}
		_, err := add(&ix, fmt.tprintf("d:%d", i), values if shape.value != nil else nil)
		if !testing.expectf(t, err == .None, "%s: document %d answered %v", shape.name, i, err) {
			break
		}
		real := charge.bytes - vt.usable_size(ix.sorted) - vt.usable_size(raw_data(ix.sorted.fold))
		excess := real - sorted_charge(&ix, i + 1)
		allowed := shape.fields * SORTED_FIXED_EXCESS if i + 1 < shape.covered else 0
		if !testing.expectf(t, excess <= allowed, "%s: %d documents hold %d bytes, %d above the charge", shape.name, i + 1, real, excess) {
			break
		}
		free_all(context.temp_allocator)
	}
	destroy(&ix)
	testing.expect_value(t, charge.bytes, 0)
}

@(test)
sorted_charge_covers_a_dense_store :: proc(t: ^testing.T) {
	shapes := [?]Sorted_Shape {
		{"short values", .Tag, 1, 4200, 16, sorted_shape_short},
		{"long values", .Text, 1, 1100, 16, sorted_shape_long},
		{"one value", .Tag, 1, 4200, 128, sorted_shape_shared},
		{"no value", .Text, 1, 4200, 128, nil},
		{"numbers", .Numeric, 1, 4200, 640, sorted_shape_number},
		{"many tag fields", .Tag, 60, 400, 16, sorted_shape_short},
		{"many number fields", .Numeric, 60, 700, 640, sorted_shape_number},
	}
	for &shape in shapes {
		sorted_shape_follow(t, &shape)
	}
}
