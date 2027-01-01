#+build linux
package vmath

import "core:log"
import "core:slice"
import "core:sys/linux"
import "core:testing"

GUARD_PAGE :: 4096
BOUNDS_DIMS :: 336
BOUNDS_ROWS :: 9

Guarded :: struct {
	block: rawptr,
	total: uint,
	first: [^]u8,
	size:  int,
}

guarded_make :: proc(t: ^testing.T, bytes: int) -> (g: Guarded) {
	pages := (bytes + GUARD_PAGE - 1) / GUARD_PAGE
	g.size = pages * GUARD_PAGE
	g.total = uint(g.size + 2 * GUARD_PAGE)
	block, problem := linux.mmap(0, g.total, {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS})
	testing.expect_value(t, problem, linux.Errno.NONE)
	g.block = block
	g.first = ([^]u8)(block)[GUARD_PAGE:]
	testing.expect_value(t, linux.mprotect(block, GUARD_PAGE, {}), linux.Errno.NONE)
	testing.expect_value(t, linux.mprotect(rawptr(g.first[g.size:]), GUARD_PAGE, {}), linux.Errno.NONE)
	return
}

guarded_free :: proc(g: ^Guarded) {
	linux.munmap(g.block, g.total)
	g^ = {}
}

guarded_place :: proc(g: ^Guarded, data: []u8, shift: int) -> [^]u8 {
	at := g.size - len(data) - shift if shift >= 0 else -shift - 1
	copy(g.first[at:g.size], data)
	return g.first[at:]
}

Value_Kind :: enum u8 {
	Plain,
	Wide,
	Special,
}

bounds_values :: proc(r: ^Rng, elem: Elem, dim: int, kind: Value_Kind) -> []u8 {
	if elem == .Bin {
		out := make([]u8, elem_vector_bytes(elem, dim), context.temp_allocator)
		for &word in u64_view(out) {
			word = 0 if kind == .Special && rng_next(r) & 1 == 0 else max(u64) if kind == .Special else rng_next(r)
		}
		return out
	}
	out := search_random_blob(r, elem, dim, kind == .Wide)
	if kind != .Special {
		return out
	}
	for i in 0 ..< dim {
		x := rng_next(r)
		if x & 3 != 0 && elem != .Int8 && elem != .U8 {
			continue
		}
		pick := int(x >> 8) % 16
		switch elem {
		case .F32:
			values := [16]u32{0, 0x80000000, 1, 0x80000001, 0x007FFFFF, 0x00800000, 0x7F7FFFFF, 0xFF7FFFFF, 0x7F800000, 0xFF800000, 0x7FC00000, 0xFFC00000, 0x7F800001, 0xFFC12345, 0x3F800000, 0x5F000000}
			f32_view(out)[i] = transmute(f32)values[pick]
		case .F64:
			values := [16]u64{0, 1 << 63, 1, 1 << 63 | 1, 0x000FFFFFFFFFFFFF, 0x0010000000000000, 0x7FEFFFFFFFFFFFFF, 0xFFEFFFFFFFFFFFFF, 0x7FF0000000000000, 0xFFF0000000000000, 0x7FF8000000000000, 0xFFF8000000000000, 0x7FF0000000000001, 0xFFF8000000012345, 0x3FF0000000000000, 0x5FE0000000000000}
			f64_view(out)[i] = transmute(f64)values[pick]
		case .F16:
			values := [16]u16{0, 0x8000, 1, 0x8001, 0x03FF, 0x0400, 0x7BFF, 0xFBFF, 0x7C00, 0xFC00, 0x7E00, 0xFE00, 0x7C01, 0xFE55, 0x3C00, 0x7800}
			u16_view(out)[i] = values[pick]
		case .BF16:
			values := [16]u16{0, 0x8000, 1, 0x8001, 0x007F, 0x0080, 0x7F7F, 0xFF7F, 0x7F80, 0xFF80, 0x7FC0, 0xFFC0, 0x7F81, 0xFFC5, 0x3F80, 0x5F00}
			u16_view(out)[i] = values[pick]
		case .Int8, .U8:
			values := [8]u8{0x80, 0x80, 0x7F, 0xFF, 0, 1, 0x81, 0xFF}
			out[i] = values[pick & 7]
		case .Bin:
		}
	}
	return out
}

without_nan :: proc(data: []u8, elem: Elem) {
	#partial switch elem {
	case .F32:
		for &v in f32_view(data) {
			if !(abs(v) <= max(f32)) {
				v = 1
			}
		}
	}
}

same_number32 :: proc(a: f32, b: f32) -> bool {
	if a != a && b != b {
		return transmute(u32)a >> 31 == transmute(u32)b >> 31
	}
	return transmute(u32)a == transmute(u32)b
}

same_number64 :: proc(a: f64, b: f64) -> bool {
	if a != a && b != b {
		return transmute(u64)a >> 63 == transmute(u64)b >> 63
	}
	return transmute(u64)a == transmute(u64)b
}

Bounds_Kernel :: struct {
	choice:   Choice,
	distance: Distance_Proc,
	score:    Score_Proc,
}

bounds_kernels :: proc(choices: []Choice, family: Family, elem: Elem, metric: Metric, out: ^[dynamic]Bounds_Kernel) {
	clear(out)
	for choice in choices {
		k := kernels_for(choice.level, family, choice.extensions)
		next := Bounds_Kernel{choice, k.distance[elem][metric], k.score[elem][metric]}
		known := false
		for old in out {
			known ||= old.distance == next.distance && old.score == next.score
		}
		if !known {
			append(out, next)
		}
	}
}

@(test)
kernels_agree_and_stay_inside_their_vectors :: proc(t: ^testing.T) {
	r: Rng
	rng_seed(&r, 512)
	choices := test_choices()
	defer delete(choices)
	left := guarded_make(t, BOUNDS_DIMS * size_of(f64) + 256)
	defer guarded_free(&left)
	right := guarded_make(t, BOUNDS_DIMS * size_of(f64) + 256)
	defer guarded_free(&right)
	list: [dynamic]Bounds_Kernel
	defer delete(list)
	calls, tested := 0, 0
	for family in Family {
		for elem in Elem {
			for metric in Metric {
				if !family_supports(family, elem, metric) {
					continue
				}
				bounds_kernels(choices, family, elem, metric, &list)
				tested += len(list)
				aux_a: f32 = 0.75 if family == .Vector_Set else 311.5
				aux_b: f32 = 1.25 if family == .Vector_Set else 97.25
				top := BOUNDS_DIMS if elem != .Bin else 64 * 40
				step := 1 if elem != .Bin else 31
				for dim := 1; dim <= top; dim += step {
					for kind in Value_Kind {
						a := bounds_values(&r, elem, dim, kind)
						b := bounds_values(&r, elem, dim, kind)
						if family == .Vector_Set {
							without_nan(a, elem)
							without_nan(b, elem)
						}
						want := list[0].distance(raw_data(a), aux_a, raw_data(b), aux_b, dim)
						fast := want
						traversal := family == .Vector_Set && elem == .F32
						for k, at in list {
							shift := (dim + at) % 6
							places := [4][2]int{{0, 0}, {-1, -1}, {shift, 5 - shift}, {-2 - shift, 0}}
							for place in places {
								x := guarded_place(&left, a, place[0])
								y := guarded_place(&right, b, place[1])
								got := k.distance(x, aux_a, y, aux_b, dim)
								calls += 1
								if traversal && at > 0 {
									if at == 1 && place == places[0] {
										fast = got
									}
									testing.expectf(t, transmute(u32)got == transmute(u32)fast || got != got && fast != fast, "%v %v %v dim %d %v at %v: %v, the narrower kernel gives %v", k.choice, family, elem, dim, kind, place, got, fast)
								} else {
									testing.expectf(t, same_number32(got, want), "%v %v %v %v dim %d %v at %v: %v, the scalar level gives %v", k.choice, family, elem, metric, dim, kind, place, got, want)
								}
								if k.score != nil {
									sw := list[0].score(raw_data(a), aux_a, raw_data(b), aux_b, dim)
									sg := k.score(x, aux_a, y, aux_b, dim)
									testing.expectf(t, same_number64(sg, sw) || traversal && sg != sg && sw != sw, "%v %v %v %v dim %d %v at %v: score %v, the scalar level gives %v", k.choice, family, elem, metric, dim, kind, place, sg, sw)
								}
							}
						}
					}
					free_all(context.temp_allocator)
				}
			}
		}
	}
	log.infof("%d kernels, %d calls beside unmapped pages", tested, calls)
	testing.expect(t, calls > 0)
}

byte_sums :: proc(a: []u8, b: []u8, signed: bool) -> (dot: i64, square: i64) {
	for i in 0 ..< len(a) {
		x := i64(i8(a[i])) if signed else i64(a[i])
		y := i64(i8(b[i])) if signed else i64(b[i])
		dot += x * y
		square += (x - y) * (x - y)
	}
	return
}

@(test)
byte_kernels_do_not_overflow :: proc(t: ^testing.T) {
	choices := test_choices()
	defer delete(choices)
	a := make([]u8, DIM_MAX)
	defer delete(a)
	b := make([]u8, DIM_MAX)
	defer delete(b)
	dims := [?]int{255, 256, 257, 4096, I8_CHUNK - 65, I8_CHUNK - 64, I8_CHUNK - 1, I8_CHUNK, I8_CHUNK + 1, I8_CHUNK + 63, I8_CHUNK + 64, I8_CHUNK + 257, 2 * I8_CHUNK - 1, 2 * I8_CHUNK, 2 * I8_CHUNK + 31, DIM_MAX - 1, DIM_MAX}
	pairs := [?][2]u8{{0x80, 0x80}, {0x80, 0x7F}, {0x7F, 0x7F}, {0x7F, 0x80}, {0xFF, 0xFF}, {0xFF, 0}, {0, 0xFF}, {0, 0x80}, {0x80, 0}}
	dots: [dynamic]Dot_I8_Proc
	defer delete(dots)
	checked := 0
	for pair in pairs {
		for i in 0 ..< DIM_MAX {
			a[i], b[i] = pair[0], pair[1]
		}
		for dim in dims {
			for signed in ([]bool{true, false}) {
				dot, square := byte_sums(a[:dim], b[:dim], signed)
				elem := Elem.Int8 if signed else Elem.U8
				seen: [dynamic; len(Level) * len(EXTENSION_STEPS)]Kernels
				for choice in choices {
					k := kernels_for(choice.level, .Search, choice.extensions)
					known := false
					for old in seen {
						known ||= old.dot_i8 == k.dot_i8 && old.dot_u8 == k.dot_u8 && old.distance[elem][.L2] == k.distance[elem][.L2]
					}
					if known {
						continue
					}
					append(&seen, k)
					got := k.dot_i8(([^]i8)(raw_data(a)), ([^]i8)(raw_data(b)), dim) if signed else k.dot_u8(raw_data(a), raw_data(b), dim)
					testing.expectf(t, got == dot, "%v signed %v %x dim %d: dot %d, expected %d", choice, signed, pair, dim, got, dot)
					l2 := k.distance[elem][.L2](raw_data(a), 0, raw_data(b), 0, dim)
					testing.expectf(t, l2 == f32(square), "%v signed %v %x dim %d: square %v, expected %d", choice, signed, pair, dim, l2, square)
					ip := k.distance[elem][.IP](raw_data(a), 0, raw_data(b), 0, dim)
					testing.expectf(t, ip == f32(1 - dot), "%v signed %v %x dim %d: product %v, expected %d", choice, signed, pair, dim, ip, 1 - dot)
					checked += 1
				}
			}
		}
	}
	testing.expect(t, checked >= len(pairs) * len(dims) * 2)
}

@(test)
byte_sums_pass_32_bits_far_beyond_the_longest_vector :: proc(t: ^testing.T) {
	SIZE :: 1 << 22
	choices := test_choices()
	defer delete(choices)
	a := make([]u8, SIZE)
	defer delete(a)
	b := make([]u8, SIZE)
	defer delete(b)
	seen: [dynamic; len(Level) * len(EXTENSION_STEPS)]Kernels
	for choice in choices {
		k := kernels_for(choice.level, .Search, choice.extensions)
		known := false
		for old in seen {
			known ||= old.dot_i8 == k.dot_i8 && old.dot_u8 == k.dot_u8 && old.distance[.Int8][.L2] == k.distance[.Int8][.L2]
		}
		if !known {
			append(&seen, k)
		}
	}
	for pair in ([][2]u8{{0x7F, 0x80}, {0xFF, 0x00}, {0x7F, 0x7F}, {0xFF, 0xFF}}) {
		slice.fill(a, pair[0])
		slice.fill(b, pair[1])
		dot_i, square_i := byte_sums(a[:1], b[:1], true)
		dot_u, square_u := byte_sums(a[:1], b[:1], false)
		for k in seen {
			testing.expect_value(t, k.dot_i8(([^]i8)(raw_data(a)), ([^]i8)(raw_data(b)), SIZE), dot_i * SIZE)
			testing.expect_value(t, k.dot_u8(raw_data(a), raw_data(b), SIZE), dot_u * SIZE)
			testing.expect_value(t, k.distance[.Int8][.L2](raw_data(a), 0, raw_data(b), 0, SIZE), f32(square_i * SIZE))
			testing.expect_value(t, k.distance[.U8][.L2](raw_data(a), 0, raw_data(b), 0, SIZE), f32(square_u * SIZE))
		}
	}
}

@(test)
dot_f32_keeps_the_sign_of_a_vanishing_sum :: proc(t: ^testing.T) {
	choices := test_choices()
	defer delete(choices)
	a, b: [200]f32
	for i in 0 ..< len(a) {
		a[i], b[i] = -1e-30, 1e-30
	}
	for n in 64 ..= len(a) {
		for choice in choices {
			if choice.level == .Base {
				continue
			}
			narrow := kernels_for(choice.level).dot_f32(raw_data(a[:]), raw_data(b[:]), n)
			got := kernels_for(choice.level, .Vector_Set, choice.extensions).dot_f32(raw_data(a[:]), raw_data(b[:]), n)
			testing.expectf(t, transmute(u32)got == transmute(u32)narrow, "%v length %d: %v, the narrower kernel gives %v", choice, n, got, narrow)
		}
	}
}

@(test)
hamming_kernels_count_every_bit :: proc(t: ^testing.T) {
	a := make([]u64, bin_words(DIM_MAX))
	defer delete(a)
	b := make([]u64, bin_words(DIM_MAX))
	defer delete(b)
	for &word in b {
		word = max(u64)
	}
	for k in hamming_kernels() {
		for words in 0 ..= 70 {
			testing.expect_value(t, k(raw_data(a), raw_data(b), words), u64(words) * 64)
			testing.expect_value(t, k(raw_data(b), raw_data(b), words), u64(0))
		}
		testing.expect_value(t, k(raw_data(a), raw_data(b), len(a)), u64(DIM_MAX))
	}
}

@(test)
spans_agree_and_stay_inside_their_rows :: proc(t: ^testing.T) {
	when WIDE_SUMS {
		return
	}
	r: Rng
	rng_seed(&r, 513)
	choices := test_choices()
	defer delete(choices)
	query := guarded_make(t, 300 * size_of(f32))
	defer guarded_free(&query)
	block := guarded_make(t, BOUNDS_ROWS * 300 * size_of(f32))
	defer guarded_free(&block)
	rejected, passed := 0, 0
	for metric in ([]Metric{.L2, .IP}) {
		spans: [dynamic; len(Level) * len(EXTENSION_STEPS)]Span_Proc
		for choice in choices {
			set := kernel_set(choice.level, choice.extensions)
			span := set[.Search].span[.F32][metric]
			known := false
			for old in spans {
				known ||= old == span
			}
			if !known {
				append(&spans, span)
			}
		}
		for dim in 1 ..= 300 {
			for kind in Value_Kind {
				stride := elem_vector_bytes(.F32, dim)
				q := guarded_place(&query, bounds_values(&r, .F32, dim, kind), dim & 3)
				rows := guarded_place(&block, bounds_values(&r, .F32, dim * BOUNDS_ROWS, kind), 0)
				plain := kernel_set(.Base)
				limits := [4]f32{max(f32), 0, 0, 0}
				for &limit, i in limits[1:] {
					limit = plain[.Search].distance[.F32][metric](q, 0, rows[i * 3 * stride:], 0, dim)
				}
				for limit in limits {
					want_picks, picks: [BOUNDS_ROWS]u32
					want_dists, dists: [BOUNDS_ROWS]f32
					want := spans[0](q, rows, stride, BOUNDS_ROWS, dim, limit, &want_picks[0], &want_dists[0])
					passed += want
					rejected += BOUNDS_ROWS - want
					for span in spans[1:] {
						n := span(q, rows, stride, BOUNDS_ROWS, dim, limit, &picks[0], &dists[0])
						if !testing.expectf(t, n == want, "%v dim %d %v limit %v: %d rows, the scalar level passes %d", metric, dim, kind, limit, n, want) {
							continue
						}
						for i in 0 ..< n {
							testing.expectf(t, picks[i] == want_picks[i] && same_number32(dists[i], want_dists[i]), "%v dim %d %v limit %v: row %d at %v, the scalar level gives row %d at %v", metric, dim, kind, limit, picks[i], dists[i], want_picks[i], want_dists[i])
						}
					}
				}
			}
			free_all(context.temp_allocator)
		}
		testing.expect(t, len(spans) > 0)
	}
	testing.expect(t, rejected > 0 && passed > 0)
}
