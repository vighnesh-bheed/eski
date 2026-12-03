package main

import "core:sys/linux"
import "core:testing"
import "seal"

@(private = "file")
manifest_fixture :: proc() -> (m: Aof_Manifest) {
	m.base = Aof_File {
		seq  = 3,
		kind = .Base,
	}
	append(&m.base.name, "appendonly.aof.3.base.rdb")
	m.has_base = true
	m.base_seq = 3
	f := Aof_File {
		seq  = 7,
		kind = .Incr,
	}
	append(&f.name, "appendonly.aof.7.incr.aof")
	append(&m.incr, f)
	g := Aof_File {
		seq  = 8,
		kind = .Incr,
	}
	append(&g.name, "appendonly.aof.8.incr.aof")
	append(&m.incr, g)
	m.incr_seq = 8
	return
}

@(test)
manifest_lines_carry_salt_and_size_only_for_sealed_files :: proc(t: ^testing.T) {
	saved := seal_on
	defer seal_on = saved
	m := manifest_fixture()
	defer aof_manifest_free(&m)
	text: [dynamic]u8
	defer delete(text)
	seal_on = false
	aof_manifest_text(&m, &text)
	plain := "file appendonly.aof.3.base.rdb seq 3 type b\nfile appendonly.aof.7.incr.aof seq 7 type i\nfile appendonly.aof.8.incr.aof seq 8 type i\n"
	testing.expect_value(t, string(text[:]), plain)
	for i in 0 ..< seal.SALT_SIZE {
		m.base.salt[i] = u8(i)
		m.incr[0].salt[i] = u8(0xa0 + i)
		m.incr[1].salt[i] = u8(0x10 + i)
	}
	m.base.sealed = true
	m.incr[0].sealed = true
	m.incr[0].has_size = true
	m.incr[0].size = 4242
	m.incr[1].sealed = true
	seal_on = true
	aof_manifest_text(&m, &text)
	sealed := "file appendonly.aof.3.base.rdb seq 3 type b salt 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\nfile appendonly.aof.7.incr.aof seq 7 type i salt a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebf size 4242\nfile appendonly.aof.8.incr.aof seq 8 type i salt 101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f\n"
	testing.expect_value(t, string(text[:]), sealed)
	back: Aof_Manifest
	ok, _ := aof_manifest_parse(text[:], &back)
	testing.expect(t, ok)
	testing.expect(t, back.base.sealed && back.base.salt == m.base.salt && !back.base.has_size)
	testing.expect(t, back.incr[0].sealed && back.incr[0].salt == m.incr[0].salt && back.incr[0].has_size && back.incr[0].size == 4242)
	testing.expect(t, back.incr[1].sealed && !back.incr[1].has_size)
	again: [dynamic]u8
	defer delete(again)
	aof_manifest_text(&back, &again)
	testing.expect_value(t, string(again[:]), sealed)
	aof_manifest_free(&back)
	bad := [?]string {
		"file a seq 1 type i salt 00\n",
		"file a seq 1 type i salt zz02030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\n",
		"file a seq 1 type i size -1\n",
		"file a seq 1 type i size x\n",
	}
	for b in bad {
		ok2, _ := aof_manifest_parse(transmute([]u8)b, &back)
		testing.expect(t, !ok2)
	}
	seal_on = false
	ok3, _ := aof_manifest_parse(transmute([]u8)string("file a seq 1 type i salt 00 size x\n"), &back)
	testing.expect(t, ok3)
	testing.expect(t, !back.incr[0].sealed && !back.incr[0].has_size)
	aof_manifest_free(&back)
}

@(test)
the_previous_key_opens_files_only_while_the_server_starts :: proc(t: ^testing.T) {
	saved_on, saved_keys, saved_phase := seal_on, seal_keys, seal_startup_phase
	defer {
		seal_on = saved_on
		seal_keys = saved_keys
		seal_startup_phase = saved_phase
	}
	keys: Seal_Keys
	for i in 0 ..< seal.KEY_SIZE {
		keys.current.bytes[i] = u8(i)
		keys.previous.bytes[i] = u8(i + 1)
	}
	seal.key_set_id(&keys.current)
	seal.key_set_id(&keys.previous)
	keys.has_previous = true
	seal_keys = &keys
	seal_on = true
	seal_startup_phase = true
	k, use := seal_key_for(keys.current.id)
	testing.expect(t, k == &keys.current && use == .Current)
	k, use = seal_key_for(keys.previous.id)
	testing.expect(t, k == &keys.previous && use == .Previous)
	seal_startup_phase = false
	k, use = seal_key_for(keys.previous.id)
	testing.expect(t, k == nil && use == .None)
	other: seal.Key
	seal.key_set_id(&other)
	k, use = seal_key_for(other.id)
	testing.expect(t, k == nil)
	seal_on = false
	k, use = seal_key_for(keys.current.id)
	testing.expect(t, k == nil)
	seal_keys = &keys
	seal_wipe_keys()
	testing.expect(t, keys.current.bytes == {} && keys.previous.bytes == {})
}

@(private = "file")
drain_pipe :: proc(fd: linux.Fd, out: ^[dynamic]u8) {
	chunk: [8192]u8
	for {
		n, err := linux.read(fd, chunk[:])
		if err != .NONE || n <= 0 {
			return
		}
		append(out, ..chunk[:n])
	}
}
