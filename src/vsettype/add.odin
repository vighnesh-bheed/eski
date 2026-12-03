package vsettype

import "../vmath"

project :: proc "contextless" (x: []f32, input: int, output: int, out: []f32) #no_bounds_check {
	scale := vmath.hadamard_scale(input)
	for j in 0 ..< output {
		acc: f32
		for i in 0 ..< input {
			acc = acc + vmath.hadamard_entry(j, i, scale) * x[i]
		}
		out[j] = acc
	}
}
