package vsettype

FUZZ_ROUNDS :: #config(VSET_FUZZ_ROUNDS, 3000)

fuzz_edit :: proc(r: ^Test_Rng, src: []u8, out: ^[dynamic]u8) {
	clear(out)
	append(out, ..src)
	n := len(out)
	switch test_below(r, 7) {
	case 0:
		at := test_below(r, n)
		out[at] ~= u8(1) << uint(test_below(r, 8))
	case 1:
		for _ in 0 ..< 1 + test_below(r, 8) {
			out[test_below(r, n)] = u8(test_next(r))
		}
	case 2:
		specials := []u8{0, 1, 0x7F, 0x80, 0xFD, 0xFE, 0xFF}
		out[test_below(r, n)] = specials[test_below(r, len(specials))]
	case 3:
		at := test_below(r, n)
		inject_at(out, at, u8(test_next(r)))
	case 4:
		at := test_below(r, n)
		ordered_remove(out, at)
	case 5:
		at := test_below(r, n)
		span := 1 + test_below(r, 12)
		for i in at ..< min(len(out), at + span) {
			out[i] = 0xFF
		}
	case 6:
		a := test_below(r, n)
		b := test_below(r, n)
		out[a], out[b] = out[b], out[a]
	}
}
