package hashtype

import "core:fmt"
import "core:time"

CHARGE_SEED :: #config(CHARGE_SEED, 0)

@(private = "file")
Charge_Rng :: struct {
	state: u64,
}

@(private = "file")
charge_rng_make :: proc(name: string) -> Charge_Rng {
	seed := u64(CHARGE_SEED)
	if seed == 0 {
		seed = u64(time.now()._nsec) | 1
	}
	fmt.printfln("%s seed %d (rerun with -define:CHARGE_SEED=%d)", name, seed, seed)
	return Charge_Rng{seed}
}

@(private = "file")
charge_below :: proc(r: ^Charge_Rng, n: int) -> int {
	r.state ~= r.state << 13
	r.state ~= r.state >> 7
	r.state ~= r.state << 17
	return int(r.state % u64(n))
}

@(private = "file")
charge_text :: proc(r: ^Charge_Rng, buf: []u8) -> []u8 {
	widths := [?]int{0, 1, 7, 20, 63, 64, 65, 200}
	n := min(widths[charge_below(r, len(widths))], len(buf))
	for i in 0 ..< n {
		buf[i] = u8('a' + charge_below(r, 26))
	}
	return buf[:n]
}
