package ftindex

import "core:fmt"

BENCH_ENV :: "ESKI_FTINDEX_BENCH"

BENCH_VOCABULARY :: 2000

bench_word :: proc(r: ^Rng) -> string {
	x := rng_below(r, BENCH_VOCABULARY)
	y := rng_below(r, BENCH_VOCABULARY)
	return fmt.tprintf("w%d", min(x, y))
}
