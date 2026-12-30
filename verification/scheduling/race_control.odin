package main

import "base:intrinsics"
import "core:thread"
import "core:time"

written: u32
shared: int

wait_until_written :: proc(count: u32) {
	for intrinsics.atomic_load_explicit(&written, .Relaxed) < count { time.sleep(time.Millisecond) }
}

racer :: proc(data: rawptr) {
	wait_until_written(u32(uintptr(data)))
	shared += 1
	intrinsics.atomic_add_explicit(&written, 1, .Relaxed)
	wait_until_written(2)
}

main :: proc() {
	a := thread.create_and_start_with_data(nil, racer)
	b := thread.create_and_start_with_data(rawptr(uintptr(1)), racer)
	assert(a != nil && b != nil)
	thread.join(a); thread.join(b)
	thread.destroy(a); thread.destroy(b)
}
