package vsettype

import "base:runtime"
import "core:fmt"
import "core:testing"

build_random_set :: proc(t: ^testing.T, r: ^Test_Rng, n: int, dim: int, quant: Quant, sc: ^Scratch, m := 0, seed: u64 = 0) -> Vset {
	s := new_set(t, dim, quant, m, 0, seed)
	x := make([]f32, dim)
	defer delete(x)
	for i in 0 ..< n {
		random_vector(r, x)
		name := fmt.tprintf("e%d", i)
		req := Add_Request{name = bytes_of(name), vector = x, quant = quant, m = m}
		_, f := add(s, &req, sc)
		testing.expect_value(t, f.err, Error.None)
	}
	return s
}

Failing_State :: struct {
	budget: int,
}

failing_allocator_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	st := (^Failing_State)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if st.budget <= 0 {
			return nil, .Out_Of_Memory
		}
		st.budget -= 1
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}
