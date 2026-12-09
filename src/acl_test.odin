package main

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import lb "label"

@(private = "file")
Acl_Test :: struct {
	c:    Conn,
	seed: u64,
}

@(private = "file")
at_open :: proc(t: ^Acl_Test) {
	acl_init()
	t.c = Conn{fd = -1, resp = 2, wcap = 1 << 22}
	t.c.wbuf = cast([^]u8)runtime.heap_alloc(t.c.wcap)
	t.c.user = acl_default
	t.seed = 0x9E3779B97F4A7C15
}

@(private = "file")
at_close :: proc(t: ^Acl_Test) {
	runtime.heap_free(t.c.wbuf)
}

@(private = "file")
at_call :: proc(t: ^Acl_Test, args: []string) -> string {
	argv := make([][]u8, len(args), context.temp_allocator)
	for a, i in args {
		argv[i] = transmute([]u8)a
	}
	t.c.wlen = 0
	t.c.wpos = 0
	cmd_acl(&t.c, argv)
	return strings.clone(string(t.c.wbuf[:t.c.wlen]), context.temp_allocator)
}

@(private = "file")
at_run :: proc(t: ^Acl_Test, args: ..string) -> string {
	return at_call(t, args)
}

@(private = "file")
at_next :: proc(t: ^Acl_Test) -> u64 {
	t.seed ~= t.seed << 13
	t.seed ~= t.seed >> 7
	t.seed ~= t.seed << 17
	return t.seed
}

@(private = "file")
at_before :: proc(a, b: string) -> bool {
	for i in 0 ..< min(len(a), len(b)) {
		if a[i] != b[i] {
			return a[i] < b[i]
		}
	}
	return len(a) < len(b)
}

@(private = "file")
at_names :: proc(t: ^Acl_Test, count: int) -> []string {
	alphabet := "abzAZ09_-.:|~\x7f\x80\xe9\xff"
	seen := make(map[string]bool, allocator = context.temp_allocator)
	out := make([dynamic]string, context.temp_allocator)
	for n in ([]string{"a", "aa", "aaa", "ab", "a0", "A", "Aa", "b", "t1", "t10", "t100", "t2", "t20", "\xff", "\xff\xff", "defaul", "default0"}) {
		seen[n] = true
		append(&out, n)
	}
	lengths := [?]int{1, 2, 3, 4, 6, 9, 13, 20}
	for len(out) < count {
		b := make([]u8, lengths[at_next(t) % len(lengths)], context.temp_allocator)
		for &x in b {
			x = alphabet[at_next(t) % u64(len(alphabet))]
		}
		if string(b) in seen {
			continue
		}
		seen[string(b)] = true
		append(&out, string(b))
	}
	for i := len(out) - 1; i > 0; i -= 1 {
		j := int(at_next(t) % u64(i + 1))
		out[i], out[j] = out[j], out[i]
	}
	return out[:]
}

@(private = "file")
at_listed :: proc() -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	for s in acl_users.slots {
		if s.user != nil {
			append(&out, strings.clone(string(s.user.username), context.temp_allocator))
		}
	}
	return out
}

@(private = "file")
at_users_reply :: proc(names: []string) -> string {
	sorted := slice.clone(names, context.temp_allocator)
	slice.sort_by(sorted, at_before)
	b := make([dynamic]u8, context.temp_allocator)
	sb_byte(&b, '*')
	sb_int(&b, i64(len(sorted)))
	sb_str(&b, "\r\n")
	for n in sorted {
		sb_str(&b, at_bulk(n))
	}
	return string(b[:])
}

@(private = "file")
at_bulk :: proc(text: string) -> string {
	b := make([dynamic]u8, context.temp_allocator)
	sb_byte(&b, '$')
	sb_int(&b, i64(len(text)))
	sb_str(&b, "\r\n")
	sb_str(&b, text)
	sb_str(&b, "\r\n")
	return string(b[:])
}

@(private = "file")
at_index_sound :: proc(t: ^testing.T, index: ^Acl_Index) -> bool {
	size := len(index.slots)
	if !testing.expectf(t, size >= ACL_INDEX_MIN && size & (size - 1) == 0 && index.count * 4 <= size * 3, "%d users in %d slots", index.count, size) {
		return false
	}
	mask := u64(size - 1)
	seen := 0
	for s, i in index.slots {
		if s.user == nil {
			continue
		}
		seen += 1
		if !testing.expect_value(t, s.hash, hash_bytes_seeded(s.user.username, index.seed)) {
			return false
		}
		for j := s.hash & mask; j != u64(i); j = (j + 1) & mask {
			if !testing.expectf(t, index.slots[j].user != nil, "the probe chain of %q has a gap", string(s.user.username)) {
				return false
			}
		}
		if !testing.expect(t, acl_users_find(index, s.user.username) == s.user) {
			return false
		}
	}
	return testing.expect_value(t, seen, index.count)
}

@(private = "file")
at_hex :: proc(d: Acl_Digest) -> string {
	b := make([dynamic]u8, context.temp_allocator)
	digest := d
	label_hex_encode(&b, digest[:])
	return string(b[:])
}

@(private = "file")
at_pw :: proc(pw: string) -> string {
	return at_hex(acl_hash_password(transmute([]u8)pw))
}

@(private = "file")
at_find :: proc(name: string) -> ^Acl_User {
	return acl_user_find(transmute([]u8)name)
}

@(private = "file")
at_passwords :: proc(u: ^Acl_User) -> []string {
	out := make([]string, int(u.password_count), context.temp_allocator)
	for i in 0 ..< len(out) {
		out[i] = at_hex(u.password if i == 0 else u.more_passwords[i - 1])
	}
	return out
}

@(private = "file")
at_same :: proc(a, b: []string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for x, i in a {
		if x != b[i] {
			return false
		}
	}
	return true
}

@(test)
acl_users_list_in_byte_order_across_inserts_and_deletes :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	at: Acl_Test
	at_open(&at)
	defer at_close(&at)
	before := at_listed()
	names := at_names(&at, 700)
	for n in names {
		testing.expect_value(t, at_run(&at, "ACL", "SETUSER", n, "on", ">pw", "~*", "+get"), "+OK\r\n")
	}
	at_index_sound(t, &acl_users)
	size := ACL_INDEX_MIN
	for acl_users.count * 4 > size * 3 {
		size *= 2
	}
	testing.expect_value(t, len(acl_users.slots), size)
	everyone := make([dynamic]string, context.temp_allocator)
	append(&everyone, ..before[:])
	append(&everyone, ..names)
	testing.expect_value(t, at_run(&at, "ACL", "USERS"), at_users_reply(everyone[:]))
	doomed := make([dynamic]string, context.temp_allocator)
	kept := make([dynamic]string, context.temp_allocator)
	append(&kept, ..before[:])
	for n, i in names {
		append(&doomed if i % 3 != 1 else &kept, n)
	}
	for i := 0; i < len(doomed); i += 5 {
		chunk := doomed[i:min(i + 5, len(doomed))]
		args := make([dynamic]string, context.temp_allocator)
		append(&args, "ACL", "DELUSER")
		append(&args, ..chunk)
		append(&args, "no-such-login")
		want := make([dynamic]u8, context.temp_allocator)
		sb_byte(&want, ':')
		sb_int(&want, i64(len(chunk)))
		sb_str(&want, "\r\n")
		testing.expect_value(t, at_call(&at, args[:]), string(want[:]))
	}
	for n in doomed {
		testing.expectf(t, at_find(n) == nil, "%q is still found", n)
	}
	at_index_sound(t, &acl_users)
	testing.expect_value(t, len(acl_users.slots), size)
	testing.expect_value(t, at_run(&at, "ACL", "USERS"), at_users_reply(kept[:]))
	for n, i in doomed {
		if i % 2 == 0 {
			testing.expect_value(t, at_run(&at, "ACL", "SETUSER", n, "on", ">again"), "+OK\r\n")
			append(&kept, n)
		}
	}
	at_index_sound(t, &acl_users)
	testing.expect_value(t, at_run(&at, "ACL", "USERS"), at_users_reply(kept[:]))
	listing := at_run(&at, "ACL", "LIST")
	from := 0
	sorted := slice.clone(kept[:], context.temp_allocator)
	slice.sort_by(sorted, at_before)
	for n in sorted {
		found := strings.index(listing[from:], strings.concatenate({"\r\nuser ", n, " "}, context.temp_allocator))
		if !testing.expectf(t, found >= 0, "ACL LIST lost the order at %q", n) {
			break
		}
		from += found + 1
	}
	for n in names {
		if at_find(n) != nil {
			testing.expect_value(t, at_run(&at, "ACL", "DELUSER", n), ":1\r\n")
		}
	}
	testing.expect_value(t, at_run(&at, "ACL", "USERS"), at_users_reply(before[:]))
	at_index_sound(t, &acl_users)
}

@(test)
acl_index_reseeds_when_the_server_seed_changes :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	at: Acl_Test
	at_open(&at)
	defer at_close(&at)
	saved := hash_seed
	defer hash_seed = saved
	hash_seed = saved ~ 0x5DEECE66D
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "reseeded", "on"), "+OK\r\n")
	testing.expect_value(t, acl_users.seed, hash_seed)
	at_index_sound(t, &acl_users)
	testing.expect(t, at_find("default") == acl_default && at_find("reseeded") != nil)
	hash_seed = saved
	testing.expect_value(t, at_run(&at, "ACL", "DELUSER", "reseeded"), ":1\r\n")
	testing.expect(t, at_find("reseeded") == nil && at_find("default") == acl_default)
	at_index_sound(t, &acl_users)
}

@(test)
acl_load_swaps_the_whole_set_and_a_failed_load_keeps_it :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	at: Acl_Test
	at_open(&at)
	defer at_close(&at)
	dir, found := os.lookup_env("TMPDIR", context.temp_allocator)
	if !found || dir == "" {
		dir = "/tmp"
	}
	digits: [24]u8
	n := format_i64(&digits[0], i64(os.get_pid()))
	path := strings.concatenate({dir, "/eski-acl-load-", string(digits[:n]), ".acl"})
	saved_file, saved_log := cfg.aclfile, cfg.acllog_max_len
	cfg.aclfile = path
	cfg.acllog_max_len = 0
	defer {
		cfg.aclfile, cfg.acllog_max_len = saved_file, saved_log
		os.remove(path)
		delete(path)
	}
	before := at_listed()
	keep_default := acl_default
	first := strings.concatenate({"user default on nopass ~* &* +@all\nuser zed on #", at_pw("one"), " #", at_pw("two"), " ~z:* +get (~q:* +set)\nuser amy off nopass\nuser bob on >bob ~* +@all\n"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(path, first) == nil)
	testing.expect_value(t, at_run(&at, "ACL", "LOAD"), "+OK\r\n")
	testing.expect(t, acl_default == keep_default && at_find("default") == keep_default)
	testing.expect_value(t, at_run(&at, "ACL", "USERS"), at_users_reply({"amy", "bob", "default", "zed"}))
	at_index_sound(t, &acl_users)
	for gone in before {
		if gone != "default" {
			testing.expectf(t, at_find(gone) == nil, "%q survived the load", gone)
		}
	}
	zed := at_find("zed")
	testing.expect(t, zed != nil && zed.password_count == 2 && len(zed.more_passwords) == 1 && len(zed.added_selectors) == 1)
	auth := [][]u8{transmute([]u8)string("AUTH")}
	testing.expect(t, acl_authenticate(&at.c, auth, transmute([]u8)string("zed"), transmute([]u8)string("two")))
	testing.expect(t, !acl_authenticate(&at.c, auth, transmute([]u8)string("zed"), transmute([]u8)string("three")))
	at.c.user = acl_default
	listing := at_run(&at, "ACL", "LIST")
	bob := at_find("bob")
	broken := "user default on nopass ~* &* +@all\nuser zed on >x +nosuch\nuser zed on >y\nuser q on (~x +get\nnotuser q\nuser r on #abc\n"
	testing.expect(t, os.write_entire_file(path, broken) == nil)
	reply := at_run(&at, "ACL", "LOAD")
	testing.expectf(t, strings.has_prefix(reply, "-ERR ") && strings.has_suffix(reply, "WARNING: ACL errors detected, no change to the previously active ACL rules was performed\r\n"), "%q", reply)
	testing.expect_value(t, at_run(&at, "ACL", "LIST"), listing)
	testing.expect(t, at_find("zed") == zed && at_find("bob") == bob && acl_default == keep_default)
	at_index_sound(t, &acl_users)
	testing.expect(t, os.write_entire_file(path, "user solo on >s ~* +@all\n") == nil)
	testing.expect_value(t, at_run(&at, "ACL", "LOAD"), "+OK\r\n")
	testing.expect_value(t, at_run(&at, "ACL", "USERS"), at_users_reply({"default", "solo"}))
	solo := strings.concatenate({"user solo on sanitize-payload #", at_pw("s"), " ~* resetchannels +@all"}, context.temp_allocator)
	testing.expect_value(t, at_run(&at, "ACL", "LIST"), strings.concatenate({"*2\r\n", at_bulk("user default on nopass sanitize-payload ~* &* +@all"), at_bulk(solo)}, context.temp_allocator))
	testing.expect(t, acl_default == keep_default)
	at_index_sound(t, &acl_users)
	testing.expect(t, os.write_entire_file(path, "user default on nopass ~* &* +@all\n") == nil)
	testing.expect_value(t, at_run(&at, "ACL", "LOAD"), "+OK\r\n")
	testing.expect_value(t, at_run(&at, "ACL", "USERS"), at_users_reply({"default"}))
	at_index_sound(t, &acl_users)
}

@(test)
acl_passwords_are_raw_digests_with_the_first_kept_inline :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	at: Acl_Test
	at_open(&at)
	defer at_close(&at)
	saved_log := cfg.acllog_max_len
	cfg.acllog_max_len = 0
	defer cfg.acllog_max_len = saved_log
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "pw-user", "on", ">alpha"), "+OK\r\n")
	u := at_find("pw-user")
	if !testing.expect(t, u != nil) {
		return
	}
	testing.expect(t, u.password_count == 1 && u.more_passwords == nil && u.password == acl_hash_password(transmute([]u8)string("alpha")))
	testing.expect(t, strings.contains(at_run(&at, "ACL", "GETUSER", "pw-user"), strings.concatenate({"$9\r\npasswords\r\n*1\r\n$64\r\n", at_pw("alpha"), "\r\n$8\r\ncommands\r\n"}, context.temp_allocator)))
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "pw-user", ">beta", ">gamma", strings.concatenate({"#", at_pw("delta")}, context.temp_allocator), ">beta"), "+OK\r\n")
	testing.expect(t, u.password_count == 4 && len(u.more_passwords) == 3)
	testing.expect(t, at_same(at_passwords(u), {at_pw("alpha"), at_pw("beta"), at_pw("gamma"), at_pw("delta")}))
	listed := strings.concatenate({"user pw-user on sanitize-payload #", at_pw("alpha"), " #", at_pw("beta"), " #", at_pw("gamma"), " #", at_pw("delta"), " resetchannels -@all"}, context.temp_allocator)
	testing.expect(t, strings.contains(at_run(&at, "ACL", "LIST"), listed))
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "pw-user", "<alpha"), "+OK\r\n")
	testing.expect(t, u.password_count == 3 && len(u.more_passwords) == 2 && at_same(at_passwords(u), {at_pw("beta"), at_pw("gamma"), at_pw("delta")}))
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "pw-user", strings.concatenate({"!", at_pw("gamma")}, context.temp_allocator)), "+OK\r\n")
	testing.expect(t, u.password_count == 2 && len(u.more_passwords) == 1 && at_same(at_passwords(u), {at_pw("beta"), at_pw("delta")}))
	auth := [][]u8{transmute([]u8)string("AUTH")}
	for pw in ([]string{"beta", "delta"}) {
		testing.expectf(t, acl_authenticate(&at.c, auth, transmute([]u8)string("pw-user"), transmute([]u8)pw), "%s refused", pw)
	}
	for pw in ([]string{"alpha", "gamma", ""}) {
		testing.expectf(t, !acl_authenticate(&at.c, auth, transmute([]u8)string("pw-user"), transmute([]u8)pw), "%s accepted", pw)
	}
	at.c.user = acl_default
	upper := strings.to_upper(at_pw("beta"), context.temp_allocator)
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "pw-user", strings.concatenate({"#", upper}, context.temp_allocator)), strings.concatenate({"-ERR Error in ACL SETUSER modifier '#", upper, "': The password hash must be exactly 64 characters and contain only lowercase hexadecimal characters\r\n"}, context.temp_allocator))
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "pw-user", strings.concatenate({"!", at_pw("absent")}, context.temp_allocator)), strings.concatenate({"-ERR Error in ACL SETUSER modifier '!", at_pw("absent"), "': The password you are trying to remove from the user does not exist\r\n"}, context.temp_allocator))
	testing.expect(t, at_same(at_passwords(u), {at_pw("beta"), at_pw("delta")}))
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "pw-user", "<beta", "<delta"), "+OK\r\n")
	testing.expect(t, u.password_count == 0 && u.more_passwords == nil && u.password == Acl_Digest{})
	many := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< 40 {
		b := make([dynamic]u8, context.temp_allocator)
		sb_str(&b, ">p")
		sb_int(&b, i64(i))
		append(&many, string(b[:]))
	}
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "ACL", "SETUSER", "pw-user")
	append(&args, ..many[:])
	testing.expect_value(t, at_call(&at, args[:]), "+OK\r\n")
	clear(&args)
	append(&args, "ACL", "SETUSER", "pw-user")
	want := make([dynamic]string, context.temp_allocator)
	for p, i in many {
		if i % 2 == 1 {
			append(&args, strings.concatenate({"<", p[1:]}, context.temp_allocator))
		} else {
			append(&want, at_pw(p[1:]))
		}
	}
	testing.expect_value(t, at_call(&at, args[:]), "+OK\r\n")
	testing.expect(t, u.password_count == 20 && len(u.more_passwords) == 19 && at_same(at_passwords(u), want[:]))
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "pw-user", "nopass"), "+OK\r\n")
	testing.expect(t, u.password_count == 0 && u.more_passwords == nil && .Nopass in u.attributes)
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "pw-user", ">solo", "resetpass", ">last"), "+OK\r\n")
	testing.expect(t, u.password_count == 1 && u.more_passwords == nil && at_same(at_passwords(u), {at_pw("last")}))
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "pw-user", "reset"), "+OK\r\n")
	testing.expect(t, u.password_count == 0 && u.more_passwords == nil && .Nopass not_in u.attributes)
	testing.expect_value(t, at_run(&at, "ACL", "DELUSER", "pw-user"), ":1\r\n")
}

@(test)
acl_static_command_and_category_names_are_borrowed :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	at: Acl_Test
	at_open(&at)
	defer at_close(&at)
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "names", "on", "-keys", "-@Dangerous", "-VADD", "+set|X", "+@HASH", "-Config|Get", "~k:*", "%R~r:*", "&c:*"), "+OK\r\n")
	u := at_find("names")
	if !testing.expect(t, u != nil) {
		return
	}
	for round in 0 ..< 2 {
		r := u.root
		testing.expect(t, len(r.command_rules) == 6 && len(r.key_patterns) == 2 && len(r.channel_patterns) == 1 && len(r.first_args) == 1 && len(r.first_args[0].args) == 1)
		if len(r.command_rules) != 6 {
			return
		}
		subjects := [6]string{"keys", "@dangerous", "vadd", "set|x", "@hash", "config|get"}
		statics := [6]string{cmd_docs[acl_command_id("keys")].name, acl_names[.Dangerous], "", "", acl_names[.Hash], cmd_docs[acl_command_id("config|get")].name}
		for rule, i in r.command_rules {
			testing.expectf(t, string(rule.subject) == subjects[i], "round %d rule %d is %q", round, i, string(rule.subject))
			if statics[i] == "" {
				testing.expectf(t, rule.owned, "round %d: %q must own its copy", round, subjects[i])
			} else {
				testing.expectf(t, !rule.owned && raw_data(rule.subject) == raw_data(statics[i]), "round %d: %q must borrow the static name", round, subjects[i])
			}
		}
		testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "names", "+ping", "-ping"), "+OK\r\n")
		testing.expect_value(t, len(u.root.command_rules), 7)
		testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "names", "+@all", "-keys", "-@dangerous", "-vadd", "+set|x", "+@hash", "-config|get", "-@all", "-keys", "-@Dangerous", "-VADD", "+set|X", "+@HASH", "-Config|Get"), "+OK\r\n")
	}
	for cat in Acl_Cat {
		typed := strings.to_upper(acl_names[cat], context.temp_allocator)
		testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "names", strings.concatenate({"-", typed}, context.temp_allocator)), "+OK\r\n")
		rules := u.root.command_rules
		last := rules[len(rules) - 1]
		testing.expectf(t, !last.owned && raw_data(last.subject) == raw_data(acl_names[cat]), "%s is not borrowed", acl_names[cat])
	}
	testing.expect_value(t, at_run(&at, "ACL", "DELUSER", "names"), ":1\r\n")
}

@(private = "file")
at_scheme_open :: proc(t: ^testing.T) {
	access_init()
	lb.config_destroy(&label_scheme)
	lb.table_destroy(&label_table)
	lb.config_init(&label_scheme)
	for name in ([]string{"U", "C", "S"}) {
		testing.expect_value(t, lb.config_add_level(&label_scheme, name), lb.Config_Error.None)
	}
	for name in ([]string{"A", "B"}) {
		testing.expect_value(t, lb.config_add_compartment(&label_scheme, name), lb.Config_Error.None)
	}
	lb.table_init(&label_table)
	access_scheme_changed()
	labels_on = true
	label_scheme_runtime = true
}

@(private = "file")
at_scheme_close :: proc() {
	labels_on = false
	owners_on = false
	lb.config_destroy(&label_scheme)
	lb.table_destroy(&label_table)
	lb.config_default(&label_scheme)
	lb.table_init(&label_table)
	access_scheme_changed()
}

@(test)
acl_label_and_owner_rules_exist_only_while_a_login_carries_them :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	at: Acl_Test
	at_open(&at)
	defer at_close(&at)
	saved_runtime, saved_labels, saved_owners := label_scheme_runtime, labels_on, owners_on
	at_scheme_open(t)
	defer {
		at_scheme_close()
		label_scheme_runtime, labels_on, owners_on = saved_runtime, saved_labels, saved_owners
	}
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "on", "nopass"), "+OK\r\n")
	u := at_find("lr")
	if !testing.expect(t, u != nil) {
		return
	}
	bare := at_run(&at, "ACL", "GETUSER", "lr")
	testing.expect_value(t, bare, "*18\r\n$5\r\nflags\r\n*3\r\n$2\r\non\r\n$6\r\nnopass\r\n$16\r\nsanitize-payload\r\n$9\r\npasswords\r\n*0\r\n$8\r\ncommands\r\n$5\r\n-@all\r\n$4\r\nkeys\r\n$0\r\n\r\n$8\r\nchannels\r\n$0\r\n\r\n$9\r\nselectors\r\n*0\r\n$9\r\nclearance\r\n$0\r\n\r\n$5\r\ntrust\r\n$0\r\n\r\n$10\r\ntoken-keys\r\n*0\r\n")
	testing.expect(t, u.labels == nil && acl_label_rules_of(u) == &acl_label_rules_none)
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "label-per-session", "token-optional", "reset-token-keys"), "+OK\r\n")
	testing.expect(t, u.labels == nil)
	key := "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c"
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", strings.concatenate({"token-key:", key}, context.temp_allocator)), "+OK\r\n")
	testing.expect(t, u.labels != nil && len(u.labels.keys) == 1)
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "reset-token-keys"), "+OK\r\n")
	testing.expect(t, u.labels == nil)
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "clearance:S//A", "label-per-command"), "+OK\r\n")
	testing.expect(t, u.labels != nil && u.labels.clearance_set && u.labels.per_command)
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "+get", "clearance:NOPE"), "-ERR Error in ACL SETUSER modifier 'clearance:NOPE': Invalid label rule\r\n")
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "+get"), "+OK\r\n")
	testing.expect(t, u.labels != nil && u.labels.clearance_set && u.labels.per_command)
	testing.expect(t, strings.contains(at_run(&at, "ACL", "LIST"), "user lr on nopass sanitize-payload clearance:S//A label-per-command resetchannels -@all +get\r\n"))
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "label-per-session", "clearance:*"), "+OK\r\n")
	testing.expect(t, u.labels != nil && u.labels.clearance_top && !u.labels.per_command)
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "reset", "on", "nopass"), "+OK\r\n")
	testing.expect(t, u.labels == nil)
	testing.expect_value(t, at_run(&at, "ACL", "GETUSER", "lr"), bare)
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "owner:abc"), "-ERR Error in ACL SETUSER modifier 'owner:abc': Owners are not enabled on this server\r\n")
	testing.expect(t, u.labels == nil)
	owners_on = true
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "owner:abc"), "+OK\r\n")
	testing.expect(t, u.labels != nil && u.labels.owners == .Fixed && string(access_fixed_id(u.labels)) == "abc")
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "owner:a b"), "-ERR Error in ACL SETUSER modifier 'owner:a b': Invalid owner rule\r\n")
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "owners:*", "owner-shared"), "+OK\r\n")
	testing.expect(t, u.labels != nil && u.labels.owners == .Any && u.labels.owner_shared)
	testing.expect(t, strings.contains(at_run(&at, "ACL", "LIST"), "user lr on nopass sanitize-payload owners:* owner-shared resetchannels -@all\r\n"))
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "lr", "reset"), "+OK\r\n")
	testing.expect(t, u.labels == nil)
	testing.expect_value(t, at_run(&at, "ACL", "SETUSER", "fresh", "owner-operator"), "+OK\r\n")
	fresh := at_find("fresh")
	testing.expect(t, fresh != nil && fresh.labels != nil && fresh.labels.owner_operator)
	testing.expect_value(t, at_run(&at, "ACL", "DELUSER", "lr", "fresh"), ":2\r\n")
}
