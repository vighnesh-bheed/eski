package main

import "core:testing"

@(test)
mono_ticks_follow_the_monotonic_clock :: proc(t: ^testing.T) {
	saved_ticks, saved_mul, saved_info := mono_ticks_per_us, mono_mul, mono_info
	defer {
		mono_ticks_per_us = saved_ticks
		mono_mul = saved_mul
		mono_info = saved_info
	}
	mono_init()
	t0 := mono_now()
	n0 := mono_posix_ns()
	for mono_posix_ns() - n0 < 50_000_000 {
	}
	t1 := mono_now()
	n1 := mono_posix_ns()
	measured := f64(mono_ticks_us(t1 - t0))
	elapsed := f64(n1 - n0) / 1000
	testing.expectf(t, measured >= elapsed * 0.999 && measured <= elapsed * 1.001, "%v us by the cycle counter against %v us by the monotonic clock (%s)", measured, elapsed, mono_info)
}
