package vsettype

Model_Element :: struct {
	name:     string,
	vector:   []f32,
	attr:     string,
	has_attr: bool,
	seq:      int,
}

random_name :: proc(r: ^Test_Rng) -> string {
	n := test_below(r, 4)
	buf := make([]u8, n)
	alphabet := "ab\x00\xffz"
	for &c in buf {
		c = alphabet[test_below(r, len(alphabet))]
	}
	return string(buf)
}

Truth_Row :: struct {
	name:  string,
	score: f64,
	seq:   int,
}

string_clone :: proc(s: string) -> string {
	out := make([]u8, len(s))
	copy(out, s)
	return string(out)
}

random_name_unique :: proc(r: ^Test_Rng) -> string {
	return random_name(r)
}
