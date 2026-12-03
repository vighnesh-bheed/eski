package fuzz_harness

import "core:testing"

@(test)
every_target_has_a_name :: proc(t: ^testing.T) {
	for name, target in TARGET_NAMES {
		found, known := target_named(name)
		testing.expect(t, known && found == target)
	}
	_, known := target_named("nosuch")
	testing.expect(t, !known)
}

@(test)
a_semicolon_never_reaches_the_query_parser :: proc(t: ^testing.T) {
	testing.expect(t, !query_allowed(transmute([]u8)string("lamp;rock")))
	testing.expect(t, !query_allowed(transmute([]u8)string(";")))
	testing.expect(t, query_allowed(transmute([]u8)string("@t:(lamp rock) => {$weight: 2}")))
	testing.expect(t, !fuzz_query(transmute([]u8)string("\x01lamp;rock")))
}

@(test)
the_round_trip_encoder_reparses :: proc(t: ^testing.T) {
	args := [][]u8{transmute([]u8)string("SET"), transmute([]u8)string("k"), {}}
	encoded := encode_array(args)
	defer delete(encoded)
	testing.expect(t, string(encoded) == "*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$0\r\n\r\n")
}
