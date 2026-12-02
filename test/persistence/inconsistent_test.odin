package persistence

import "core:testing"
import "../../src/rdb"

Packed_Case :: struct {
	label: string,
	body:  string,
}

inconsistent_packed := [?]Packed_Case {
	{"hash listpack with a corrupt second entry", "1012120000000400816602837602812e020101ff"},
	{"set listpack counting more entries than it holds", "140a0a0000000200816102ff"},
	{"set listpack counting fewer entries than it holds", "140d0d0000000100816102816202ff"},
	{"set listpack entry with a wrong back length", "140a0a0000000100816105ff"},
	{"hash listpack with an odd number of entries", "1010100000000300816602817602816702ff"},
	{"hash listpack counting more entries than it holds", "100d0d0000000400816602817602ff"},
	{"hash listpack counting fewer entries than it holds", "1013130000000200816602817602816702817702ff"},
	{"sorted set listpack with an odd number of entries", "110f0f0000000300816d020101816e02ff"},
	{"sorted set listpack counting more entries than it holds", "110c0c0000000400816d020101ff"},
	{"sorted set listpack counting fewer entries than it holds", "1111110000000200816d020101816e020201ff"},
	{"list node counting more entries than it holds", "1201020d0d0000000500816102816202ff"},
	{"list node counting fewer entries than it holds", "12010210100000000100816102816202816302ff"},
	{"list node with an unknown entry tag", "1201020c0c0000000200816102f501ff"},
	{"field expiry listpack counting more entries than it holds", "1900000000000000000f0f00000006008166028176020001ff"},
	{"field expiry listpack whose entries are not rows of three", "190000000000000000121200000004008166028176020001816702ff"},
	{"field expiry listpack with a text deadline", "19000000000000000010100000000300816602817602817802ff"},
	{"field expiry listpack with a deadline after an open row", "1900000000000000001a1a00000006008166028176020001816702817702f200000504ff"},
	{"intset counting more members than it holds", "0b0c020000000300000001000200"},
	{"stream node counting more entries than it holds", "1501100000000000000001000000000000000126260000000f0005010001010181610200010201000100010101040102010001010102010401ff020102010100000200"},
	{"stream node counting no entries", "1501100000000000000001000000000000000126260000000f0000010001010181610200010201000100010101040102010001010102010401ff020102010100000200"},
	{"stream node counting a deletion it does not hold", "1501100000000000000001000000000000000126260000000f0002010101010181610200010201000100010101040102010001010102010401ff020102010100000200"},
}

@(test)
restore_refuses_inconsistent_packed_values :: proc(t: ^testing.T) {
	server_reset()
	defer server_reset()
	for mode in ([]string{"no", "yes"}) {
		expect_reply(t, cmd("CONFIG", "SET", "sanitize-dump-payload", mode), "+OK\r\n", mode)
		for c in inconsistent_packed {
			expect_reply(t, restore("bad", "0", frame(from_hex(c.body)), "REPLACE"), "-ERR Bad data format\r\n", c.label)
			expect_reply(t, cmd("EXISTS", "bad"), ":0\r\n", c.label)
		}
	}
}

@(test)
restore_keeps_consistent_packed_values_and_deep_checks :: proc(t: ^testing.T) {
	server_reset()
	defer server_reset()
	for mode in ([]string{"no", "yes"}) {
		expect_reply(t, cmd("CONFIG", "SET", "sanitize-dump-payload", mode), "+OK\r\n", mode)
		expect_reply(t, restore("ex", "0", frame(from_hex("1900000000000000000f0f00000003008166028176020001ff")), "REPLACE"), "+OK\r\n", "field expiry listpack")
		expect_reply(t, cmd("HGETALL", "ex"), "*2\r\n$1\r\nf\r\n$1\r\nv\r\n", "field expiry listpack read")
		expect_reply(t, restore("l", "0", frame(from_hex("12020207070000000000ff020a0a0000000100816102ff")), "REPLACE"), "+OK\r\n", "list with an empty node")
		expect_reply(t, cmd("LRANGE", "l", "0", "-1"), "*1\r\n$1\r\na\r\n", "list with an empty node read")
		expect_reply(t, restore("s", "0", frame(from_hex("1501100000000000000001000000000000000126260000000f0002010001010181610200010201000100010101040102010001010102010401ff020102010100000200")), "REPLACE"), "+OK\r\n", "stream")
		expect_reply(t, cmd("XLEN", "s"), ":2\r\n", "stream read")
	}
	cases := [?]Packed_Case {
		{"hash listpack with a repeated field", "1013130000000400816602817602816602817702ff"},
		{"intset out of order", "0b0c020000000200000005000200"},
	}
	for c in cases {
		expect_reply(t, cmd("CONFIG", "SET", "sanitize-dump-payload", "no"), "+OK\r\n", c.label)
		expect_reply(t, restore("d", "0", frame(from_hex(c.body)), "REPLACE"), "+OK\r\n", c.label)
		expect_reply(t, cmd("CONFIG", "SET", "sanitize-dump-payload", "yes"), "+OK\r\n", c.label)
		expect_reply(t, restore("d", "0", frame(from_hex(c.body)), "REPLACE"), "-ERR Bad data format\r\n", c.label)
	}
}

packed_image :: proc(body: []u8) -> []u8 {
	img: Image
	image_begin(&img)
	image_db(&img, 0, 1, 0)
	rdb.put_u8(&img.w, body[0])
	rdb.put_string(&img.w, transmute([]u8)string("k"))
	rdb.put_raw(&img.w, body[1:])
	return image_end(&img)
}

@(test)
snapshot_refuses_inconsistent_packed_values :: proc(t: ^testing.T) {
	server_reset()
	defer server_reset()
	for c in inconsistent_packed {
		expect_fatal(t, packed_image(from_hex(c.body)), c.label, 1, true)
	}
	expect_fatal(t, packed_image(from_hex("1900000000000000000f0f00000003008166028176020001ff")), "consistent field expiry listpack", 0, true)
	expect_fatal(t, packed_image(from_hex("140d0d0000000200816102816202ff")), "consistent set listpack", 0, true)
}
