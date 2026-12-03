package vsettype

import "core:fmt"
import "core:log"
import "core:strings"
import "core:testing"
import "../hnsw"
import "../rax"

own_names_bytes :: proc(p: ^Part_Head) -> int {
	t := rax.create()
	defer rax.destroy(t)
	before := rax.memory(t)
	for i in 0 ..< p.count {
		rax.insert(t, part_element_name(p, p.order[i]), rawptr(uintptr(1)))
	}
	return rax.memory(t) - before
}

names_excess :: proc(s: Vset) -> int {
	real := rax.memory(s.names) - size_of(rax.Rax)
	allowed := 0
	parts := make([dynamic]^Part_Head, context.temp_allocator)
	set_parts(s, &parts)
	for p in parts {
		for i in 0 ..< p.count {
			allowed += NAME_INDEX_BYTES + int(p.elements[p.order[i]].len)
		}
	}
	if s.lab != nil && s.lab.owners != nil {
		idx := s.lab.owners
		real += idx.rax_bytes - int(idx.slot_len) * size_of(rax.Rax)
	}
	return max(real - allowed, 0)
}

set_parts :: proc(s: Vset, out: ^[dynamic]^Part_Head) {
	if s.lab == nil {
		return
	}
	for i in 0 ..< s.lab.sorted_len {
		append(out, &s.lab.sorted[i].head)
	}
	if idx := s.lab.owners; idx != nil {
		for i in 0 ..< idx.part_high {
			if p := idx.parts[i]; p != nil {
				append(out, p)
			}
		}
	}
}

sweep_name :: proc(r: ^Test_Rng, shape: int, i: int) -> string {
	switch shape {
	case 3:
		b := strings.builder_make(context.temp_allocator)
		for _ in 0 ..< test_below(r, 200) {
			strings.write_byte(&b, u8('a' + test_below(r, 26)))
		}
		return fmt.tprintf("%s%d", strings.to_string(b), i)
	case 1, 4:
		return fmt.tprintf("%d", i)
	}
	return fmt.tprintf("%s%d", strings.repeat("n", test_below(r, 6), context.temp_allocator), i)
}

@(test)
partition_charges_cover_the_real_footprint :: proc(t: ^testing.T) {
	old := limits_set(64, 16)
	defer limits_restore(old)
	sc: Scratch
	scratch_init(&sc)
	defer scratch_destroy(&sc)
	l: Owner_Lattice
	owner_lattice_init(&l, {compartments_label(0), compartments_label(0, 0)})
	defer lattice_destroy(&l.lattice)
	worst := min(int)
	worst_shape := ""
	most := 0.0
	index_worst := 0.0
	most_shape := ""
	checked := 0
	set_closest := max(int)
	excess_most := 0
	kinds: [Part_Kind]int
	modes: [Part_Mode]int
	for q in Quant {
		for m in ([]int{4, 8, 16, 32, 64}) {
			for dim in ([]int{3, 64}) {
				for shape in 0 ..< 6 {
					if shape == 5 && (m != 16 || dim != 64) {
						continue
					}
					r := Test_Rng{state = 0x51 + u64(m) * 3 + u64(dim) + u64(shape) * 1000 + u64(q) * 77}
					x := make([]f32, dim)
					defer delete(x)
					sa := owner_access(&l, 0, SHARED)
					oa := owner_access(&l, 1, 1)
					req := Add_Request{vector = x, quant = q, m = m}
					s, _ := create_at(&req, &sa)
					n := 2500 if shape == 5 else 40 + test_below(&r, 700)
					for i in 0 ..< n {
						random_vector(&r, x)
						if shape == 2 && i % 3 == 0 {
							for k in 0 ..< dim {
								x[k] = 0.5
							}
						}
						a := &sa if i % 2 == 0 else &oa
						attr := fmt.tprintf(`{{"a":%d,"pad":"%s"}}`, i, strings.repeat("p", test_below(&r, 40), context.temp_allocator)) if test_below(&r, 3) == 0 else ""
						rq := Add_Request{name = bytes_of(sweep_name(&r, shape, i)), vector = x, quant = q, m = m, attr = bytes_of(attr), set_attr = attr != ""}
						add_at(s, a, &rq, &sc)
						if shape == 1 && test_below(&r, 3) == 0 {
							remove_at(s, a, bytes_of(fmt.tprintf("%d", test_below(&r, i + 1))), &sc)
						}
						free_all(context.temp_allocator)
					}
					if shape == 4 {
						for i in 0 ..< n {
							if i % 10 != 0 {
								remove_at(s, &sa if i % 2 == 0 else &oa, bytes_of(fmt.tprintf("%d", i)), &sc)
							}
							free_all(context.temp_allocator)
						}
					}
					parts := make([dynamic]^Part_Head, context.temp_allocator)
					set_parts(s, &parts)
					for p in parts {
						real := part_footprint(s, p)
						charge := part_content_bytes(s, p)
						gap := real - charge
						names_allow := 0
						for i in 0 ..< p.count {
							names_allow += NAME_INDEX_BYTES + int(p.elements[p.order[i]].len)
						}
						tree := own_names_bytes(p)
						index_worst = max(index_worst, f64(tree) / f64(max(names_allow, 1)))
						if gap > worst {
							worst = gap
							worst_shape = fmt.aprintf("%v m %d dim %d shape %d %v %v count %d", q, m, dim, shape, p.kind, p.mode, p.count)
						}
						if ratio := f64(charge - names_allow) / f64(real); p.count >= 100 && ratio > most {
							most = ratio
							delete(most_shape)
							most_shape = fmt.aprintf("%v m %d dim %d shape %d %v %v count %d cap %d", q, m, dim, shape, p.kind, p.mode, p.count, p.arena.cap)
						}
						testing.expectf(t, gap <= 0, "%v m %d dim %d shape %d %v %v count %d cap %d: footprint %d above the charge %d", q, m, dim, shape, p.kind, p.mode, p.count, p.arena.cap, real, charge)
						check_partition(t, s, p)
						kinds[p.kind] += 1
						modes[p.mode] += 1
						checked += 1
					}
					excess := names_excess(s)
					whole := charges_total(s) - memory_usage(s)
					testing.expectf(t, whole + excess >= 0, "%v m %d dim %d shape %d: the set holds %d bytes, %d of them in name trees beyond their allowance, and its parts are charged %d", q, m, dim, shape, memory_usage(s), excess, charges_total(s))
					testing.expectf(t, whole >= 0 || shape == 4, "%v m %d dim %d shape %d: a set whose names were not thinned holds %d bytes and its parts are charged %d", q, m, dim, shape, memory_usage(s), charges_total(s))
					set_closest = min(set_closest, whole)
					excess_most = max(excess_most, excess)
					destroy(s)
					free_all(context.temp_allocator)
				}
			}
		}
	}
	testing.expect(t, kinds[.Compact] > 0 && kinds[.Block] > 0 && modes[.Graph] > 0 && modes[.Flat] > 0)
	when .Address not_in ODIN_SANITIZER_FLAGS {
		testing.expectf(t, most < 1.3, "a charge without its name allowance exceeds its footprint by a factor of %.3f", most)
	}
	log.infof("charges: %d partitions; the footprint stays at least %d bytes below the charge (closest: %s); without the name allowance the largest charge of a partition with at least 100 elements is %.3f of its footprint (%s); a name tree of one partition's names alone takes up to %.3f of the name allowance; the sum of a set's charges less what the set holds is at least %d bytes, and the name trees of a set thinned by removals run up to %d bytes over their allowance", checked, -worst, worst_shape, most, most_shape, index_worst, set_closest, excess_most)
	delete(most_shape)
	delete(worst_shape)
}

Selection_Shape :: enum {
	Shared,
	Owned,
	Core,
}

selection_slot :: proc(s: Vset, a: ^Access, name: []u8) -> u32 {
	one_own, one_other: Ref
	own, _ := writer_copies(s, a, name, &one_own, &one_other)
	return own[exact_copy(a, s, own)].slot
}

@(test)
level_selection_stays_inside_the_charge :: proc(t: ^testing.T) {
	old := limits_set(64, 16)
	defer limits_restore(old)
	sc: Scratch
	scratch_init(&sc)
	defer scratch_destroy(&sc)
	l: Owner_Lattice
	owner_lattice_init(&l, {compartments_label(0), compartments_label(0, 0)})
	defer lattice_destroy(&l.lattice)
	x := make([]f32, 3)
	defer delete(x)
	n :: 120
	for m in ([]int{4, 16, 64}) {
		for shape in Selection_Shape {
			r := Test_Rng{state = 0x99 + u64(m) + 1000 * u64(shape)}
			a := owner_access(&l, 0 if shape == .Core else 1, 7 if shape == .Owned else SHARED)
			req := Add_Request{vector = x, quant = .Q8, m = m}
			s: Vset
			if shape == .Core {
				s = new_set(t, 3, .Q8, m)
			} else {
				s, _ = create_at(&req, &a)
			}
			for i in 0 ..< n {
				random_vector(&r, x)
				if shape == .Core {
					add_values(t, s, fmt.tprintf("e%d", i), x, .Q8, "", false, &sc, m)
				} else {
					rq := Add_Request{name = bytes_of(fmt.tprintf("e%d", i)), vector = x, quant = .Q8, m = m}
					_, f := add_at(s, &a, &rq, &sc)
					testing.expect_value(t, f.err, Error.None)
				}
				free_all(context.temp_allocator)
			}
			testing.expect_value(t, s.lab == nil, shape == .Core)
			p := &s.core.head if s.lab == nil else part_at_scope(s, a.label, a.owner)
			g := part_graphed(p)
			if g == nil {
				testing.expectf(t, false, "m %d %v: the partition holds no graph", m, shape)
				destroy(s)
				continue
			}
			writes := 0
			packed := 0
			closest := max(int)
			high_water := 0
			for target in ([]int{1, 2, 3, 0} if m == 16 else []int{1, 2, 0, 1}) {
				for i in 0 ..< n {
					name := bytes_of(fmt.tprintf("e%d", i))
					for slot_levels(p, selection_slot(s, &a, name)) != target {
						random_vector(&r, x)
						rq := Add_Request{name = name, vector = x, quant = .Q8, m = m}
						before := g.upper_len
						_, f := add_at(s, &a, &rq, &sc)
						testing.expect_value(t, f.err, Error.None)
						writes += 1
						if g.upper_len < before {
							packed += 1
						}
						high_water = max(high_water, g.upper_cap)
						real := part_footprint(s, p)
						charge := part_content_bytes(s, p)
						closest = min(closest, charge - real)
						live := hnsw.upper_lists(g) * (g.m + 1)
						if real > charge || g.upper_len > hnsw.upper_room(g, live) || g.upper_cap > hnsw.upper_bound(g, live) {
							testing.expectf(t, false, "m %d %v after %d writes: footprint %d, charge %d, pool %d of %d words for %d live words", m, shape, writes, real, charge, g.upper_len, g.upper_cap, live)
							destroy(s)
							return
						}
					}
					free_all(context.temp_allocator)
				}
				testing.expectf(t, memory_usage(s) <= charges_total(s), "m %d %v with every element at level %d: the set holds %d and is charged %d", m, shape, target, memory_usage(s), charges_total(s))
				if shape != .Core {
					testing.expect(t, check_partition(t, s, p))
				}
			}
			testing.expectf(t, packed > 0, "m %d %v: %d writes that select levels never packed the pool", m, shape, writes)
			if shape != .Core {
				before := scope_charges_of(s)
				ctx: Save_Context
				saved: [dynamic]Saved_Part
				save_parts(s, &ctx, &saved)
				save_context_destroy(&ctx)
				loaded, err := load_parts(t, saved[:])
				saved_destroy(&saved)
				testing.expect_value(t, err, Decode_Error.None)
				if loaded != nil {
					after := scope_charges_of(loaded)
					for k, v in before {
						testing.expectf(t, after[k] == v, "m %d %v: charged %d running and %d after a reload", m, shape, v, after[k])
					}
					lp := part_at_scope(loaded, a.label, a.owner)
					testing.expect(t, lp != nil && part_footprint(loaded, lp) <= part_content_bytes(loaded, lp))
					destroy(loaded)
				}
			}
			log.infof("level selection m %d %v: %d writes, the pool was packed %d times and never held more than %d words; the footprint stayed at least %d bytes below the charge", m, shape, writes, packed, high_water, closest)
			destroy(s)
			free_all(context.temp_allocator)
		}
	}
}

@(test)
small_sets_are_charged_their_own_header :: proc(t: ^testing.T) {
	sc: Scratch
	scratch_init(&sc)
	defer scratch_destroy(&sc)
	l: Owner_Lattice
	owner_lattice_init(&l, {compartments_label(0), compartments_label(0, 0)})
	defer lattice_destroy(&l.lattice)
	held := 0
	charged := 0
	closest := max(int)
	sets := 0
	r := Test_Rng{state = 0x5E7}
	for q in Quant {
		for dim in ([]int{3, 64}) {
			x := make([]f32, dim)
			defer delete(x)
			for owner in ([]Owner{SHARED, 5}) {
				for plain in ([]bool{false, true}) {
					if plain && owner != SHARED {
						continue
					}
					for round in 0 ..< 250 {
						a := owner_access(&l, 0 if plain else 1, owner)
						req := Add_Request{vector = x, quant = q, m = 16}
						s: Vset
						if plain {
							s = new_set(t, dim, q)
						} else {
							s, _ = create_at(&req, &a)
						}
						count := 1 if round % 5 != 0 else 2 + test_below(&r, 6)
						for i in 0 ..< count {
							random_vector(&r, x)
							name := fmt.tprintf("%s%d", strings.repeat("n", test_below(&r, 1 + round % 90), context.temp_allocator), i)
							attr := fmt.tprintf(`{{"a":%d}}`, i) if round % 7 == 0 else ""
							if plain && i == 0 {
								add_values(t, s, name, x, q, attr, attr != "", &sc)
								continue
							}
							rq := Add_Request{name = bytes_of(name), vector = x, quant = q, m = 16, attr = bytes_of(attr), set_attr = attr != ""}
							_, f := add_at(s, &a, &rq, &sc)
							testing.expect_value(t, f.err, Error.None)
						}
						testing.expect_value(t, s.lab == nil, plain)
						real := memory_usage(s)
						charge := charges_total(s)
						testing.expectf(t, real <= charge, "%v dim %d owner %d plain %v with %d elements: the set holds %d and is charged %d", q, dim, owner, plain, count, real, charge)
						closest = min(closest, charge - real)
						held += real
						charged += charge
						sets += 1
						destroy(s)
					}
					free_all(context.temp_allocator)
				}
			}
		}
	}
	testing.expect(t, sets == 4500 && held <= charged)
	log.infof("small sets: %d sets of one to seven elements hold %d bytes and are charged %d; the closest set stays %d bytes below its charge", sets, held, charged, closest)
}

scope_charges_of :: proc(s: Vset) -> map[Scope]int {
	out := make(map[Scope]int, context.temp_allocator)
	if s == nil {
		return out
	}
	parts := make([dynamic]^Part_Head, context.temp_allocator)
	set_parts(s, &parts)
	for p in parts {
		out[Scope{label = p.label, owner = p.owner}] = scope_charge(s, p.label, p.owner)
	}
	return out
}
