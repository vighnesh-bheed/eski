package main

search_test_args :: proc(args: ..string) -> [][]u8 {
	slices := make([][]u8, len(args), context.temp_allocator)
	for arg, i in args {
		slices[i] = transmute([]u8)arg
	}
	return slices
}
