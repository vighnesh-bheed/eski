package main

import "base:intrinsics"
import "core:sys/linux"
import "sysclock"

mono_ticks_per_us: u64 = 1000
mono_mul: u64 = ((u64(1) << 32) + 999) / 1000
mono_info: string = "POSIX clock_gettime"

@(private = "file")
mono_info_buf: [40]u8

mono_init :: proc() {
	when ODIN_ARCH == .amd64 && !sysclock.SIMULATION {
		ticks := mono_calibrate()
		mono_ticks_per_us = ticks
		b: [dynamic]u8
		defer delete(b)
		sb_str(&b, "X86 TSC @ ")
		sb_int(&b, i64(ticks))
		sb_str(&b, " ticks/us")
		n := copy(mono_info_buf[:], b[:])
		mono_info = string(mono_info_buf[:n])
	}
	mono_mul = ((u64(1) << 32) + mono_ticks_per_us - 1) / mono_ticks_per_us
}

@(private = "file")
mono_pair :: proc() -> (ticks: u64, ns: u64) {
	width := max(u64)
	for _ in 0 ..< 5 {
		a := u64(intrinsics.read_cycle_counter())
		n := mono_posix_ns()
		b := u64(intrinsics.read_cycle_counter())
		if b >= a && b - a < width {
			width = b - a
			ticks = a + (b - a) / 2
			ns = n
		}
	}
	return
}

@(private = "file")
mono_calibrate :: proc() -> u64 {
	t0, n0 := mono_pair()
	ts := linux.Time_Spec {
		time_nsec = 10_000_000,
	}
	for linux.nanosleep(&ts, &ts) == .EINTR {
	}
	t1, n1 := mono_pair()
	if n1 <= n0 || t1 <= t0 {
		return 1000
	}
	return max((t1 - t0) * 1000 / (n1 - n0), 1)
}

@(cold)
mono_posix_ns :: #force_no_inline proc "contextless" () -> u64 {
	ts, _ := sysclock.monotonic()
	return u64(ts.time_sec) * 1_000_000_000 + u64(ts.time_nsec)
}

mono_now :: #force_inline proc "contextless" () -> u64 {
	when ODIN_ARCH == .amd64 && !sysclock.SIMULATION {
		return u64(intrinsics.read_cycle_counter())
	} else {
		return mono_posix_ns()
	}
}

mono_ticks_us :: #force_inline proc "contextless" (ticks: u64) -> u64 {
	return u64((u128(ticks) * u128(mono_mul)) >> 32)
}

mono_us :: #force_inline proc "contextless" () -> u64 {
	return mono_ticks_us(mono_now())
}
