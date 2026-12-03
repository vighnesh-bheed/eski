package main

@(private = "file")
words :: proc(list: ..string) -> [][]u8 {
	out := make([][]u8, len(list), context.temp_allocator)
	for s, i in list {
		out[i] = transmute([]u8)s
	}
	return out
}
