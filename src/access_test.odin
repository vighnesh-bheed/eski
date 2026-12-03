package main

import "core:crypto/ed25519"
import "core:strings"
import "core:testing"
import lb "label"

@(private = "file")
Access_Fixture :: struct {
	c:    Conn,
	user: Acl_User,
	peer: Acl_User,
}

@(private = "file")
fixture_reply :: proc(f: ^Access_Fixture) -> string {
	out := strings.clone(string(f.c.wbuf[:f.c.wlen]), context.temp_allocator)
	f.c.wlen = 0
	f.c.wpos = 0
	return out
}

@(private = "file")
marking :: proc(t: ^testing.T, text: string) -> lb.Label {
	l, f := lb.parse(&label_scheme, text)
	testing.expectf(t, f.error == .None, "%s: %v", text, f.error)
	return l
}

@(private = "file")
signed :: proc(priv: ^ed25519.Private_Key, statement: string) -> []u8 {
	sig: [ed25519.SIGNATURE_SIZE]u8
	ed25519.sign(priv, transmute([]u8)statement, sig[:])
	b := make([dynamic]u8, context.temp_allocator)
	label_hex_encode(&b, transmute([]u8)statement)
	sb_byte(&b, '.')
	label_hex_encode(&b, sig[:])
	return b[:]
}
