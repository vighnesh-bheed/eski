package vmath

import "core:log"
import "core:testing"

WORD_POPCNT :: u32(1) << 23
WORD_OSXSAVE :: u32(1) << 27
WORD_AVX :: u32(1) << 28
WORD_FMA :: u32(1) << 12
WORD_F16C :: u32(1) << 29
WORD_AVX2 :: u32(1) << 5
WORD_AVX512F :: u32(1) << 16
WORD_AVX512BW :: u32(1) << 30
WORD_AVX512_VNNI :: u32(1) << 11
WORD_AVX512_VPOPCNTDQ :: u32(1) << 14
WORD_AVX_VNNI :: u32(1) << 4
WORD_AVX_VNNI_INT8 :: u32(1) << 4

WORDS_AVX2 :: WORD_POPCNT | WORD_OSXSAVE | WORD_AVX | WORD_FMA | WORD_F16C

Processor_Row :: struct {
	name:       string,
	words:      Cpu_Words,
	level:      Level,
	extensions: Extensions,
}

@(test)
dispatch_picks_what_each_kind_of_processor_offers :: proc(t: ^testing.T) {
	rows := [?]Processor_Row {
		{"no AVX", {ecx1 = WORD_POPCNT}, .Base, {}},
		{"AVX2", {ecx1 = WORDS_AVX2, xcr0 = 0x07, ebx7 = WORD_AVX2}, .Avx2, {}},
		{"AVX2 and AVX-VNNI", {ecx1 = WORDS_AVX2, xcr0 = 0x07, ebx7 = WORD_AVX2, eax71 = WORD_AVX_VNNI}, .Avx_Vnni, {}},
		{"AVX-VNNI-INT8", {ecx1 = WORDS_AVX2, xcr0 = 0x07, ebx7 = WORD_AVX2, eax71 = WORD_AVX_VNNI, edx71 = WORD_AVX_VNNI_INT8}, .Avx_Vnni_Int8, {}},
		{"AVX-512 foundation only", {ecx1 = WORDS_AVX2, xcr0 = 0xE7, ebx7 = WORD_AVX2 | WORD_AVX512F}, .Avx2, {.Avx512f}},
		{"foundation and byte forms", {ecx1 = WORDS_AVX2, xcr0 = 0xE7, ebx7 = WORD_AVX2 | WORD_AVX512F | WORD_AVX512BW}, .Avx2, {.Avx512f, .Avx512bw}},
		{"foundation and population count", {ecx1 = WORDS_AVX2, xcr0 = 0xE7, ebx7 = WORD_AVX2 | WORD_AVX512F, ecx7 = WORD_AVX512_VPOPCNTDQ}, .Avx2, {.Avx512f, .Avx512_Vpopcntdq}},
		{"all of AVX-512, no AVX-VNNI", {ecx1 = WORDS_AVX2, xcr0 = 0x2E7, ebx7 = WORD_AVX2 | WORD_AVX512F | WORD_AVX512BW, ecx7 = WORD_AVX512_VNNI | WORD_AVX512_VPOPCNTDQ}, .Avx2, ALL_EXTENSIONS},
		{"all of AVX-512 and AVX-VNNI", {ecx1 = WORDS_AVX2, xcr0 = 0x2E7, ebx7 = WORD_AVX2 | WORD_AVX512F | WORD_AVX512BW, ecx7 = WORD_AVX512_VNNI | WORD_AVX512_VPOPCNTDQ, eax71 = WORD_AVX_VNNI}, .Avx_Vnni, ALL_EXTENSIONS},
		{"every feature", {ecx1 = WORDS_AVX2, xcr0 = 0x2E7, ebx7 = WORD_AVX2 | WORD_AVX512F | WORD_AVX512BW, ecx7 = WORD_AVX512_VNNI | WORD_AVX512_VPOPCNTDQ, eax71 = WORD_AVX_VNNI, edx71 = WORD_AVX_VNNI_INT8}, .Avx_Vnni_Int8, ALL_EXTENSIONS},
	}
	for row in rows {
		cpu := cpu_decode(row.words)
		testing.expectf(t, best_level(cpu) == row.level, "%s: level %v, expected %v", row.name, best_level(cpu), row.level)
		testing.expectf(t, extensions_supported(cpu) == row.extensions, "%s: extensions %v, expected %v", row.name, extensions_supported(cpu), row.extensions)
	}
}

@(test)
dispatch_needs_every_part_of_the_register_state :: proc(t: ^testing.T) {
	full := Cpu_Words{ecx1 = WORDS_AVX2, ebx7 = WORD_AVX2 | WORD_AVX512F | WORD_AVX512BW, ecx7 = WORD_AVX512_VNNI | WORD_AVX512_VPOPCNTDQ, eax71 = WORD_AVX_VNNI}
	for state in 0 ..< u32(0x400) {
		words := full
		words.xcr0 = state
		cpu := cpu_decode(words)
		sse, ymm := state >> 1 & 1 != 0, state >> 2 & 1 != 0
		masks, upper, more := state >> 5 & 1 != 0, state >> 6 & 1 != 0, state >> 7 & 1 != 0
		wants_avx := sse && ymm
		wants_wide := wants_avx && masks && upper && more
		testing.expectf(t, best_level(cpu) == (.Avx_Vnni if wants_avx else .Base), "state %x gives %v", state, best_level(cpu))
		testing.expectf(t, extensions_supported(cpu) == (ALL_EXTENSIONS if wants_wide else {}), "state %x gives %v", state, extensions_supported(cpu))
		testing.expect_value(t, cpu.popcnt, true)
	}
	for missing in ([]u32{WORD_OSXSAVE, WORD_AVX}) {
		words := full
		words.xcr0 = 0x2E7
		words.ecx1 &~= missing
		cpu := cpu_decode(words)
		testing.expect_value(t, best_level(cpu), Level.Base)
		testing.expect_value(t, extensions_supported(cpu), Extensions{})
		testing.expect_value(t, cpu, Cpu{popcnt = true})
	}
}

@(test)
dispatch_reads_each_feature_by_itself :: proc(t: ^testing.T) {
	for bits in 0 ..< u32(1024) {
		on := proc(bits: u32, at: uint) -> u32 {
			return bits >> at & 1
		}
		words := Cpu_Words {
			ecx1  = WORD_OSXSAVE | WORD_AVX | on(bits, 0) << 23 | on(bits, 1) << 12 | on(bits, 2) << 29,
			xcr0  = 0xE7,
			ebx7  = on(bits, 3) << 5 | on(bits, 4) << 16 | on(bits, 5) << 30,
			ecx7  = on(bits, 6) << 11 | on(bits, 7) << 14,
			eax71 = on(bits, 8) << 4,
			edx71 = on(bits, 9) << 4,
		}
		cpu := cpu_decode(words)
		avx2 := bits & 0xF == 0xF
		level := Level.Base
		if avx2 {
			level = .Avx_Vnni_Int8 if on(bits, 9) != 0 else .Avx_Vnni if on(bits, 8) != 0 else .Avx2
		}
		extensions: Extensions
		if avx2 && on(bits, 4) != 0 {
			extensions = {.Avx512f}
			if on(bits, 5) != 0 {
				extensions += {.Avx512bw}
			}
			if on(bits, 6) != 0 {
				extensions += {.Avx512_Vnni}
			}
			if on(bits, 7) != 0 {
				extensions += {.Avx512_Vpopcntdq}
			}
		}
		testing.expectf(t, best_level(cpu) == level, "features %x: %v, expected %v", bits, best_level(cpu), level)
		testing.expectf(t, extensions_supported(cpu) == extensions, "features %x: %v, expected %v", bits, extensions_supported(cpu), extensions)
	}
}

@(test)
dispatch_changes_only_the_groups_a_processor_can_run :: proc(t: ^testing.T) {
	when WIDE_SUMS {
		return
	}
	wide := 0
	for level in Level {
		plain := kernel_set(level)
		for bits in 0 ..< 1 << uint(len(Extension)) {
			extensions := transmute(Extensions)u8(bits)
			set := kernel_set(level, extensions)
			f, bw := .Avx512f in extensions, .Avx512bw in extensions
			expect := [Kernel_Group]bool {
				.Float   = level != .Base && f,
				.Narrow  = level != .Base && f && bw,
				.Dot     = level != .Base && level != .Avx_Vnni_Int8 && f && bw && .Avx512_Vnni in extensions,
				.Hamming = level != .Base && f && .Avx512_Vpopcntdq in extensions,
			}
			when ODIN_ARCH != .amd64 {
				expect = {}
			}
			for group in Kernel_Group {
				when ODIN_ARCH == .amd64 {
					testing.expectf(t, group_is_wide(group, level, extensions) == expect[group], "%v %v %v", level, extensions, group)
					path := group_path(group, level, extensions)
					testing.expectf(t, (len(path) > 6 && path[:6] == "avx512") == expect[group], "%v %v %v is named %s", level, extensions, group, path)
				}
				wide += int(expect[group])
			}
			for family in Family {
				k, p := set[family], plain[family]
				testing.expect_value(t, k.level, level)
				testing.expect_value(t, k.extensions, extensions)
				testing.expectf(t, (k.dot_f32 != p.dot_f32) == expect[.Float] && (k.dot_f32_exact != p.dot_f32_exact) == expect[.Float], "%v %v f32 dot", level, extensions)
				testing.expectf(t, (k.dot_i8 != p.dot_i8) == expect[.Dot] && (k.dot_u8 != p.dot_u8) == expect[.Dot], "%v %v byte dot", level, extensions)
				testing.expectf(t, (k.hamming != p.hamming) == expect[.Hamming], "%v %v hamming", level, extensions)
				for elem in Elem {
					for metric in Metric {
						if !family_supports(family, elem, metric) {
							continue
						}
						group: Kernel_Group
						switch elem {
						case .F32, .F64:
							group = .Float
						case .F16, .BF16:
							group = .Narrow
						case .Int8, .U8:
							group = .Narrow if metric == .L2 else .Dot
						case .Bin:
							group = .Hamming
						}
						changed := expect[group]
						testing.expectf(t, (k.distance[elem][metric] != p.distance[elem][metric]) == changed, "%v %v %v %v %v distance", level, extensions, family, elem, metric)
						testing.expectf(t, (k.batch[elem][metric] != p.batch[elem][metric]) == changed, "%v %v %v %v %v batch", level, extensions, family, elem, metric)
						if p.score[elem][metric] != nil {
							testing.expectf(t, (k.score[elem][metric] != p.score[elem][metric]) == changed, "%v %v %v %v %v score", level, extensions, family, elem, metric)
						}
						has_span := p.span[elem][metric] != nil
						testing.expectf(t, (k.span[elem][metric] != nil) == has_span, "%v %v %v %v %v span", level, extensions, family, elem, metric)
						if has_span {
							testing.expectf(t, (k.span[elem][metric] != p.span[elem][metric]) == changed, "%v %v %v %v %v span", level, extensions, family, elem, metric)
						}
					}
				}
			}
		}
	}
	testing.expect(t, wide > 0)
}

@(test)
dispatch_refuses_what_the_processor_lacks :: proc(t: ^testing.T) {
	saved := kernels_in_use()
	defer use_choice(saved)
	cpu := cpu_detect()
	has := extensions_supported(cpu)
	for level in Level {
		for bits in 0 ..< 1 << uint(len(Extension)) {
			extensions := transmute(Extensions)u8(bits)
			before := kernels_in_use()
			able := level_supported(level, cpu) && extensions <= has
			testing.expectf(t, select_kernels(level, extensions) == able, "%v %v", level, extensions)
			testing.expect_value(t, kernels_in_use(), Choice{level, extensions} if able else before)
		}
	}
	log.infof("this processor runs %v with %v", best_level(cpu), has)
}

@(test)
dispatch_never_takes_the_comparison_sums :: proc(t: ^testing.T) {
	when !WIDE_SUMS {
		sums: Kernel_Set
		wide_kernels(&sums)
		compared := 0
		for level in Level {
			for bits in 0 ..< 1 << uint(len(Extension)) {
				set := kernel_set(level, transmute(Extensions)u8(bits))
				for elem in SEARCH_ELEMS {
					for metric in Metric {
						if sums[.Search].distance[elem][metric] == nil {
							continue
						}
						compared += 1
						testing.expect(t, set[.Search].distance[elem][metric] != sums[.Search].distance[elem][metric])
						testing.expect(t, set[.Search].batch[elem][metric] != sums[.Search].batch[elem][metric])
						if elem == .F64 {
							testing.expect(t, set[.Search].score[elem][metric] != sums[.Search].score[elem][metric])
						}
					}
				}
			}
		}
		testing.expect_value(t, compared, len(Level) * 16 * 4 * len(Metric))
	}
}

@(test)
search_sums_keep_the_eight_lane_order :: proc(t: ^testing.T) {
	when !WIDE_SUMS {
		sums: Kernel_Set
		wide_kernels(&sums)
		base := kernel_set(.Base)
		choices := test_choices()
		defer delete(choices)
		r: Rng
		rng_seed(&r, 97)
		apart: [Elem]int
		for elem in SEARCH_ELEMS {
			for metric in ([]Metric{.L2, .IP}) {
				if sums[.Search].distance[elem][metric] == nil {
					continue
				}
				for dim in ([]int{33, 48, 100, 300, 768}) {
					for _ in 0 ..< 8 {
						a := search_random_blob(&r, elem, dim, true)
						b := search_random_blob(&r, elem, dim, true)
						want := base[.Search].distance[elem][metric](raw_data(a), 0, raw_data(b), 0, dim)
						other := sums[.Search].distance[elem][metric](raw_data(a), 0, raw_data(b), 0, dim)
						apart[elem] += int(transmute(u32)want != transmute(u32)other)
						for choice in choices {
							set := kernel_set(choice.level, choice.extensions)
							got := set[.Search].distance[elem][metric](raw_data(a), 0, raw_data(b), 0, dim)
							testing.expectf(t, transmute(u32)got == transmute(u32)want, "%v %v %v dim %d: %v, the scalar level gives %v and sixteen lanes %v", choice, elem, metric, dim, got, want, other)
						}
					}
					free_all(context.temp_allocator)
				}
			}
		}
		testing.expectf(t, apart[.F32] > 0 && apart[.F16] > 0 && apart[.BF16] > 0, "the vectors do not tell the two orders apart: %v", apart)
	}
}
