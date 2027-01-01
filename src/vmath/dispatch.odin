package vmath

import "base:intrinsics"

Level :: enum u8 {
	Base,
	Avx2,
	Avx_Vnni,
	Avx_Vnni_Int8,
}

Extension :: enum u8 {
	Avx512f,
	Avx512bw,
	Avx512_Vnni,
	Avx512_Vpopcntdq,
}

Extensions :: bit_set[Extension; u8]

Kernel_Group :: enum u8 {
	Float,
	Narrow,
	Dot,
	Hamming,
}

GROUP_EXTENSIONS :: [Kernel_Group]Extensions {
	.Float   = {.Avx512f},
	.Narrow  = {.Avx512f, .Avx512bw},
	.Dot     = {.Avx512f, .Avx512bw, .Avx512_Vnni},
	.Hamming = {.Avx512f, .Avx512_Vpopcntdq},
}

Cpu :: struct {
	avx:              bool,
	avx2:             bool,
	fma:              bool,
	popcnt:           bool,
	f16c:             bool,
	avx_vnni:         bool,
	avx_vnni_int8:    bool,
	avx_ne_convert:   bool,
	avx512f:          bool,
	avx512bw:         bool,
	avx512_vnni:      bool,
	avx512_vpopcntdq: bool,
}

Cpu_Words :: struct {
	ecx1:  u32,
	xcr0:  u32,
	ebx7:  u32,
	ecx7:  u32,
	eax71: u32,
	edx71: u32,
}

XCR0_AVX :: u32(0x06)
XCR0_AVX512 :: u32(0xE6)

Distance_Proc :: #type proc "contextless" (a: [^]u8, aux_a: f32, b: [^]u8, aux_b: f32, dim: int) -> f32
Score_Proc :: #type proc "contextless" (a: [^]u8, aux_a: f32, b: [^]u8, aux_b: f32, dim: int) -> f64
Batch_Proc :: #type proc "contextless" (a: ^Arena, q: ^Query, slots: []u32, out: []f32)
Span_Proc :: #type proc "contextless" (q: [^]u8, vectors: [^]u8, stride: int, n: int, dim: int, limit: f32, picks: [^]u32, dists: [^]f32) -> int
Dot_F32_Proc :: #type proc "contextless" (a: [^]f32, b: [^]f32, n: int) -> f32
Dot_I8_Proc :: #type proc "contextless" (a: [^]i8, b: [^]i8, n: int) -> i64
Dot_U8_Proc :: #type proc "contextless" (a: [^]u8, b: [^]u8, n: int) -> i64
Hamming_Proc :: #type proc "contextless" (a: [^]u64, b: [^]u64, n: int) -> u64

Kernels :: struct {
	distance:      [Elem][Metric]Distance_Proc,
	score:         [Elem][Metric]Score_Proc,
	batch:         [Elem][Metric]Batch_Proc,
	span:          [Elem][Metric]Span_Proc,
	dot_f32:       Dot_F32_Proc,
	dot_f32_exact: Dot_F32_Proc,
	dot_i8:        Dot_I8_Proc,
	dot_u8:        Dot_U8_Proc,
	hamming:       Hamming_Proc,
	level:         Level,
	extensions:    Extensions,
	family:        Family,
}

Kernel_Set :: [Family]Kernels

kernels: Kernels
search_kernels: Kernels
BASE_KERNELS: Kernels

cpu_read :: proc "contextless" () -> (w: Cpu_Words) {
	when ODIN_ARCH == .amd64 {
		top, _, _, _ := intrinsics.x86_cpuid(0, 0)
		if top < 1 {
			return
		}
		_, _, w.ecx1, _ = intrinsics.x86_cpuid(1, 0)
		if w.ecx1 & (1 << 27) != 0 {
			w.xcr0, _ = intrinsics.x86_xgetbv(0)
		}
		if top >= 7 {
			sub: u32
			sub, w.ebx7, w.ecx7, _ = intrinsics.x86_cpuid(7, 0)
			if sub >= 1 {
				w.eax71, _, _, w.edx71 = intrinsics.x86_cpuid(7, 1)
			}
		}
	}
	return
}

cpu_decode :: proc "contextless" (w: Cpu_Words) -> (cpu: Cpu) {
	cpu.popcnt = w.ecx1 & (1 << 23) != 0
	if w.ecx1 & (1 << 27) == 0 || w.ecx1 & (1 << 28) == 0 || w.xcr0 & XCR0_AVX != XCR0_AVX {
		return
	}
	cpu.avx = true
	cpu.fma = w.ecx1 & (1 << 12) != 0
	cpu.f16c = w.ecx1 & (1 << 29) != 0
	cpu.avx2 = w.ebx7 & (1 << 5) != 0
	cpu.avx_vnni = w.eax71 & (1 << 4) != 0
	cpu.avx_vnni_int8 = w.edx71 & (1 << 4) != 0
	cpu.avx_ne_convert = w.edx71 & (1 << 5) != 0
	if w.xcr0 & XCR0_AVX512 != XCR0_AVX512 {
		return
	}
	cpu.avx512f = w.ebx7 & (1 << 16) != 0
	cpu.avx512bw = w.ebx7 & (1 << 30) != 0
	cpu.avx512_vnni = w.ecx7 & (1 << 11) != 0
	cpu.avx512_vpopcntdq = w.ecx7 & (1 << 14) != 0
	return
}

cpu_detect :: proc "contextless" () -> Cpu {
	return cpu_decode(cpu_read())
}

level_supported :: proc "contextless" (level: Level, cpu: Cpu) -> bool {
	when ODIN_ARCH == .amd64 {
		avx2 := cpu.avx2 && cpu.fma && cpu.popcnt && cpu.f16c
		switch level {
		case .Base:
			return true
		case .Avx2:
			return avx2
		case .Avx_Vnni:
			return avx2 && cpu.avx_vnni
		case .Avx_Vnni_Int8:
			return avx2 && cpu.avx_vnni_int8
		}
		return false
	} else {
		return level == .Base
	}
}

best_level :: proc "contextless" (cpu: Cpu) -> Level {
	levels := [?]Level{.Avx_Vnni_Int8, .Avx_Vnni, .Avx2}
	for level in levels {
		if level_supported(level, cpu) {
			return level
		}
	}
	return .Base
}

extensions_supported :: proc "contextless" (cpu: Cpu) -> (extensions: Extensions) {
	if !level_supported(.Avx2, cpu) || !cpu.avx512f {
		return
	}
	extensions = {.Avx512f}
	if cpu.avx512bw {
		extensions += {.Avx512bw}
	}
	if cpu.avx512_vnni {
		extensions += {.Avx512_Vnni}
	}
	if cpu.avx512_vpopcntdq {
		extensions += {.Avx512_Vpopcntdq}
	}
	return
}

group_is_wide :: proc "contextless" (group: Kernel_Group, level: Level, extensions: Extensions) -> bool {
	if level == .Base || group == .Dot && level == .Avx_Vnni_Int8 {
		return false
	}
	needs := GROUP_EXTENSIONS
	return needs[group] <= extensions
}

group_path :: proc "contextless" (group: Kernel_Group, level: Level, extensions: Extensions) -> string {
	if group_is_wide(group, level, extensions) {
		switch group {
		case .Float:
			return "avx512f"
		case .Narrow:
			return "avx512bw"
		case .Dot:
			return "avx512vnni"
		case .Hamming:
			return "avx512vpopcntdq"
		}
	}
	switch level {
	case .Base:
		return "base"
	case .Avx2:
		return "avx2"
	case .Avx_Vnni:
		return "avxvnni" if group == .Dot else "avx2"
	case .Avx_Vnni_Int8:
		return "avxvnniint8" if group == .Dot else "avx2"
	}
	return ""
}

kernel_set :: proc "contextless" (level: Level, extensions := Extensions{}) -> (k: Kernel_Set) {
	base_kernels(&k)
	when ODIN_ARCH == .amd64 {
		if level >= .Avx2 {
			avx2_kernels(&k)
		}
		if level == .Avx_Vnni {
			vnni_kernels(&k)
		}
		if level == .Avx_Vnni_Int8 {
			vnni_int8_kernels(&k)
		}
		if group_is_wide(.Float, level, extensions) {
			avx512_float_kernels(&k)
		}
		if group_is_wide(.Narrow, level, extensions) {
			avx512_narrow_kernels(&k)
		}
		if group_is_wide(.Dot, level, extensions) {
			avx512_dot_kernels(&k)
		}
		if group_is_wide(.Hamming, level, extensions) {
			avx512_hamming_kernels(&k)
		}
	}
	when WIDE_SUMS {
		wide_kernels(&k)
	}
	for family in Family {
		k[family].level = level
		k[family].extensions = extensions
		k[family].family = family
	}
	return
}

kernels_for :: proc "contextless" (level: Level, family := Family.Vector_Set, extensions := Extensions{}) -> Kernels {
	set := kernel_set(level, extensions)
	return set[family]
}

family_kernels :: proc "contextless" (family: Family) -> ^Kernels {
	return &search_kernels if family == .Search else &kernels
}

use_level :: proc "contextless" (level: Level, extensions: Extensions) {
	set := kernel_set(level, extensions)
	kernels = set[.Vector_Set]
	search_kernels = set[.Search]
}

select_kernels :: proc "contextless" (level: Level, extensions: Extensions) -> bool {
	cpu := cpu_detect()
	if !level_supported(level, cpu) || !(extensions <= extensions_supported(cpu)) {
		return false
	}
	use_level(level, extensions)
	return true
}

@(init)
init_kernels :: proc "contextless" () {
	BASE_KERNELS = kernels_for(.Base)
	cpu := cpu_detect()
	use_level(best_level(cpu), extensions_supported(cpu))
}
