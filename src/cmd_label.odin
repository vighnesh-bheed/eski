package main

import "core:sys/linux"
import lb "label"
import ow "owner"

LABEL_HANDLE_BYTES :: 16
LABEL_TOKEN_MAX :: 8192
LABEL_TOKEN_HEADER :: "eski-label-token 1"
LABEL_TOKEN_CACHE_MAX :: 4096
LABEL_TOKEN_KEYS_MAX :: 8

ERR_LABEL_CONTEXT_CAP :: "ERR this login already holds the maximum number of contexts"

Label_Context :: struct {
	handle:  [LABEL_HANDLE_BYTES]u8,
	login:   []u8,
	label:   lb.Label,
	owner:   ow.Owner,
	last_ms: i64,
	slot:    int,
}

@(private = "file")
Label_Token_Entry :: struct {
	label:       lb.Label,
	expires_ms:  i64,
	has_context: bool,
	handle:      [LABEL_HANDLE_BYTES]u8,
	owner_pick:  Owner_Pick,
	owner_len:   u8,
	owner_buf:   [ow.TEXT_MAX]u8,
}

label_contexts: [dynamic]^Label_Context

@(private = "file")
label_context_index: map[[LABEL_HANDLE_BYTES]u8]^Label_Context

@(private = "file")
label_context_cursor: int

@(private = "file")
label_token_cache: map[[32]u8]Label_Token_Entry

@(private = "file")
label_help_lines := [?]string {
	"LABEL <subcommand> [<arg> [value] [opt] ...]. Subcommands are:",
	"AS <marking> [TRUST <trust>] [CONTEXT <handle>] <command> [<arg> ...]",
	"    Run one command at the given label.",
	"AS CONTEXT <handle> <command> [<arg> ...]",
	"    Run one command at the label of a context.",
	"AS TOKEN <token> <command> [<arg> ...]",
	"    Run one command at the label of a signed label token.",
	"SESSION <marking> [TRUST <trust>]",
	"    Set the label of this connection's later commands.",
	"WHOAMI",
	"    Show the login, its clearance and the label of this command.",
	"OF <key> [<element>]",
	"    Show the label of the copy that a read of the key or element resolves to.",
	"DECLASSIFY <key> <marking> [TRUST <trust>] [ELEMENT <element>]",
	"    Move the copy at this command's label to a label it dominates.",
	"COPIES [<key>]",
	"    List the names held at more than one label, or every copy of a key.",
	"QUOTA <marking> [TRUST <trust>] [LIMIT <bytes>]",
	"    Show or set the memory quota of a label.",
	"HELP",
	"    Print this help.",
}

@(private = "file")
label_owner_help_lines := [?]string {
	"LABEL <subcommand> [<arg> [value] [opt] ...]. Subcommands are:",
	"AS <marking> [TRUST <trust>] [OWNER <id>|SHARED] [CONTEXT <handle>] <command> [<arg> ...]",
	"    Run one command at the given label, for the given owner.",
	"AS OWNER <id>|SHARED [CONTEXT <handle>] <command> [<arg> ...]",
	"    Run one command for the given owner at the session label.",
	"AS CONTEXT <handle> <command> [<arg> ...]",
	"    Run one command at the label and for the owner of a context.",
	"AS TOKEN <token> <command> [<arg> ...]",
	"    Run one command at the label and for the owner of a signed label token.",
	"SESSION <marking> [TRUST <trust>]",
	"    Set the label of this connection's later commands.",
	"WHOAMI",
	"    Show the login, its clearance, its owner rules and the label and owner of this command.",
	"OF <key> [<element>]",
	"    Show the label of the copy that a read of the key or element resolves to.",
	"DECLASSIFY <key> <marking> [TRUST <trust>] [ELEMENT <element>]",
	"    Move the copy at this command's label to a label it dominates.",
	"COPIES [<key>]",
	"    List the names held at more than one label, or every copy of a key.",
	"QUOTA <marking> [TRUST <trust>] [LIMIT <bytes>]",
	"    Show or set the memory quota of a label.",
	"HELP",
	"    Print this help.",
}

@(private = "file")
context_owner_help_lines := [?]string {
	"CONTEXT <subcommand> [<arg> [value] [opt] ...]. Subcommands are:",
	"CREATE [LEVEL <marking>] [TRUST <trust>] [OWNER <id>|SHARED]",
	"    Create a context with a fixed label and owner and return its handle.",
	"INFO <handle>",
	"    Show the marking, trust and owner of a context.",
	"DROP <handle>",
	"    End a context.",
	"HELP",
	"    Print this help.",
}

@(private = "file")
context_help_lines := [?]string {
	"CONTEXT <subcommand> [<arg> [value] [opt] ...]. Subcommands are:",
	"CREATE [LEVEL <marking>] [TRUST <trust>]",
	"    Create a context with a fixed label and return its handle.",
	"INFO <handle>",
	"    Show the marking and trust of a context.",
	"DROP <handle>",
	"    End a context.",
	"HELP",
	"    Print this help.",
}

@(private = "file")
label_hex_value :: proc "contextless" (b: u8) -> int {
	switch {
	case b >= '0' && b <= '9':
		return int(b - '0')
	case b >= 'a' && b <= 'f':
		return int(b - 'a') + 10
	case b >= 'A' && b <= 'F':
		return int(b - 'A') + 10
	}
	return -1
}

label_hex_decode :: proc(text: []u8, out: []u8) -> bool {
	if len(text) != 2 * len(out) {
		return false
	}
	for i in 0 ..< len(out) {
		hi := label_hex_value(text[2 * i])
		lo := label_hex_value(text[2 * i + 1])
		if hi < 0 || lo < 0 {
			return false
		}
		out[i] = u8(hi << 4 | lo)
	}
	return true
}

label_hex_encode :: proc(b: ^[dynamic]u8, data: []u8) {
	hexd := "0123456789abcdef"
	for x in data {
		sb_byte(b, hexd[x >> 4])
		sb_byte(b, hexd[x & 15])
	}
}

label_handle_shaped :: proc(text: []u8) -> bool {
	h: [LABEL_HANDLE_BYTES]u8
	return label_hex_decode(text, h[:])
}

@(private = "file")
label_login_of :: proc(c: ^Conn) -> []u8 {
	if c.user == nil {
		return nil
	}
	return c.user.username
}

@(private = "file")
label_context_expired :: proc(x: ^Label_Context) -> bool {
	return srv.now_ms - x.last_ms >= label_context_idle * 1000
}

@(private = "file")
label_context_remove :: proc(x: ^Label_Context) {
	delete_key(&label_context_index, x.handle)
	last := label_contexts[len(label_contexts) - 1]
	label_contexts[x.slot] = last
	last.slot = x.slot
	pop(&label_contexts)
	delete(x.login)
	free(x)
}

label_context_find :: proc(c: ^Conn, text: []u8) -> ^Label_Context {
	h: [LABEL_HANDLE_BYTES]u8
	if !label_hex_decode(text, h[:]) {
		return nil
	}
	x := label_context_index[h]
	if x == nil {
		return nil
	}
	if label_context_expired(x) {
		label_context_remove(x)
		return nil
	}
	if !bytes_eq(x.login, label_login_of(c)) || c.user == nil {
		return nil
	}
	if !lb.ceiling_admits(access_ceiling(c.user), x.label) {
		return nil
	}
	x.last_ms = srv.now_ms
	return x
}

@(private = "file")
label_context_count :: proc(login: []u8) -> i64 {
	n: i64 = 0
	for x in label_contexts {
		if bytes_eq(x.login, login) && !label_context_expired(x) {
			n += 1
		}
	}
	return n
}

label_contexts_prune :: proc() {
	for i := len(label_contexts) - 1; i >= 0; i -= 1 {
		if i < len(label_contexts) && acl_user_find(label_contexts[i].login) == nil {
			label_context_remove(label_contexts[i])
		}
	}
}

label_contexts_drop_login :: proc(login: []u8) {
	for i := len(label_contexts) - 1; i >= 0; i -= 1 {
		if bytes_eq(label_contexts[i].login, login) {
			label_context_remove(label_contexts[i])
		}
	}
}

label_contexts_drop_owner :: proc(o: ow.Owner) -> int {
	n := 0
	for i := len(label_contexts) - 1; i >= 0; i -= 1 {
		if i < len(label_contexts) && label_contexts[i].owner == o {
			label_context_remove(label_contexts[i])
			n += 1
		}
	}
	return n
}

label_token_cache_drop_owner :: proc(text: string) -> int {
	doomed := make([dynamic][32]u8, context.temp_allocator)
	for digest, &entry in label_token_cache {
		if entry.owner_pick == .Text && string(entry.owner_buf[:entry.owner_len]) == text {
			append(&doomed, digest)
		}
	}
	for digest in doomed {
		delete_key(&label_token_cache, digest)
	}
	return len(doomed)
}

label_context_cron :: proc() {
	if len(label_contexts) == 0 {
		return
	}
	for _ in 0 ..< 64 {
		if len(label_contexts) == 0 {
			return
		}
		if label_context_cursor >= len(label_contexts) {
			label_context_cursor = 0
		}
		x := label_contexts[label_context_cursor]
		if label_context_expired(x) {
			label_context_remove(x)
		} else {
			label_context_cursor += 1
		}
	}
}

@(private = "file")
label_random :: proc(out: []u8) -> bool {
	got := 0
	for got < len(out) {
		n, err := linux.getrandom(out[got:], {})
		if err == .EINTR {
			continue
		}
		if err != .NONE || n <= 0 {
			return false
		}
		got += n
	}
	return true
}

label_token_cache_clear :: proc() {
	clear(&label_token_cache)
}

@(private = "file")
label_parse_with_trust :: proc(marking: []u8, trust: []u8, has_trust: bool) -> (l: lb.Label, ok: bool) {
	parsed, f := lb.parse(&label_scheme, string(marking))
	if f.error != .None {
		return {}, false
	}
	if has_trust {
		for b in marking {
			if b == ';' {
				return {}, false
			}
		}
		t, found := lb.config_find_trust(&label_scheme, string(trust))
		if !found {
			return {}, false
		}
		parsed.trust = u8(t)
	}
	return parsed, true
}

@(private = "file")
label_token_field :: proc(line: []u8, key: string) -> ([]u8, bool) {
	if len(line) <= len(key) || string(line[:len(key)]) != key || line[len(key)] != ' ' {
		return nil, false
	}
	return line[len(key) + 1:], true
}

@(private = "file")
label_as_owner_only :: proc(c: ^Conn, args: [][]u8, at: int, out: ^lb.Label, ctx: ^^Label_Context, probe := false) -> (used: int, msg: string) {
	i := at
	if i + 2 < len(args) && eq_nocase(args[i], "context") && label_handle_shaped(args[i + 1]) {
		if c.user != nil && c.user.labels.require_token {
			return 0, ERR_LABEL_TOKEN_ONLY
		}
		if probe {
			return i + 2, ""
		}
		l := access_conn_session(c)
		x := label_context_find(c, args[i + 1])
		if x == nil {
			return 0, ERR_LABEL_CONTEXT
		}
		if x.label != l {
			return 0, ERR_LABEL_CONTEXT_MISMATCH
		}
		ctx^ = x
		out^ = l
		return i + 2, ""
	}
	if !probe {
		access_arrival.owner_only = true
	}
	return i, ""
}

@(private = "file")
label_reply_text :: proc(c: ^Conn, l: lb.Label, marking_only: bool) {
	b := make([dynamic]u8, context.temp_allocator)
	if marking_only {
		access_format_marking(&b, l)
	} else {
		access_format_label(&b, l)
	}
	reply_bulk(c, b[:])
}

@(private = "file")
acl_label_text :: proc(rule: []u8) -> []u8 {
	out := make([]u8, len(rule), context.temp_allocator)
	for b, i in rule {
		out[i] = ' ' if b == '+' else b
	}
	return out
}

@(private = "file")
acl_owner_rule :: proc(r: ^Acl_Label_Rules, rule: []u8) -> (e: Acl_Rule_Error, handled: bool) {
	any_rule := len(rule) >= 7 && eq_nocase(rule[:7], "owners:")
	fixed_rule := !any_rule && len(rule) >= 6 && eq_nocase(rule[:6], "owner:")
	flag_rule := eq_nocase(rule, "owner-shared") || eq_nocase(rule, "owner-operator")
	if !any_rule && !fixed_rule && !flag_rule {
		return .None, false
	}
	if !label_scheme_runtime {
		return .None, true
	}
	if !owners_on {
		return .Owners_Off, true
	}
	switch {
	case any_rule:
		if string(rule[7:]) != "*" {
			return .Bad_Owner, true
		}
		r.owners = .Any
		r.owner_len = 0
	case fixed_rule:
		id := rule[6:]
		if !ow.text_valid(id) {
			return .Bad_Owner, true
		}
		r.owners = .Fixed
		r.owner_len = u8(copy(r.owner_id[:], id))
	case eq_nocase(rule, "owner-shared"):
		r.owner_shared = true
	case:
		r.owner_operator = true
	}
	return .None, true
}

acl_label_rules_reset :: proc(r: ^Acl_Label_Rules) {
	keys := r.keys
	clear(&keys)
	r^ = Acl_Label_Rules{keys = keys}
}

acl_label_rules_copy :: proc(dst, src: ^Acl_Label_Rules) {
	keys := dst.keys
	clear(&keys)
	append(&keys, ..src.keys[:])
	dst^ = src^
	dst.keys = keys
}

acl_label_rules_free :: proc(r: ^Acl_Label_Rules) {
	delete(r.keys)
	r.keys = nil
}

@(private = "file")
acl_label_rule_text :: proc(b: ^[dynamic]u8, text: string) {
	for i in 0 ..< len(text) {
		sb_byte(b, '+' if text[i] == ' ' else text[i])
	}
}

acl_label_describe :: proc(b: ^[dynamic]u8, r: ^Acl_Label_Rules) {
	if r.clearance_top {
		sb_str(b, "clearance:* ")
	} else if r.clearance_set {
		text := make([dynamic]u8, context.temp_allocator)
		access_format_marking(&text, r.clearance)
		sb_str(b, "clearance:")
		acl_label_rule_text(b, string(text[:]))
		sb_byte(b, ' ')
	}
	if r.trust_top {
		sb_str(b, "trust:* ")
	} else if r.trust_set {
		sb_str(b, "trust:")
		acl_label_rule_text(b, lb.config_trust_name(&label_scheme, int(r.trust)))
		sb_byte(b, ' ')
	}
	if r.per_command {
		sb_str(b, "label-per-command ")
	}
	if r.require_token {
		sb_str(b, "require-token ")
	}
	for &k in r.keys {
		sb_str(b, "token-key:")
		label_hex_encode(b, k[:])
		sb_byte(b, ' ')
	}
	switch r.owners {
	case .Any:
		sb_str(b, "owners:* ")
	case .Fixed:
		sb_str(b, "owner:")
		sb_bytes(b, access_fixed_id(r))
		sb_byte(b, ' ')
	case .None:
	}
	if r.owner_shared {
		sb_str(b, "owner-shared ")
	}
	if r.owner_operator {
		sb_str(b, "owner-operator ")
	}
}

acl_label_flag_count :: proc(r: ^Acl_Label_Rules) -> int {
	return int(r.per_command) + int(r.require_token) + int(r.owner_shared) + int(r.owner_operator)
}

acl_label_reply_flags :: proc(c: ^Conn, r: ^Acl_Label_Rules) {
	if r.per_command {
		reply_bulk_str(c, "label-per-command")
	}
	if r.require_token {
		reply_bulk_str(c, "require-token")
	}
	if r.owner_shared {
		reply_bulk_str(c, "owner-shared")
	}
	if r.owner_operator {
		reply_bulk_str(c, "owner-operator")
	}
}

acl_label_reply_fields :: proc(c: ^Conn, r: ^Acl_Label_Rules) {
	reply_bulk_str(c, "clearance")
	if r.clearance_top {
		reply_bulk_str(c, "*")
	} else if r.clearance_set {
		label_reply_text(c, r.clearance, true)
	} else {
		reply_bulk_str(c, "")
	}
	reply_bulk_str(c, "trust")
	if r.trust_top {
		reply_bulk_str(c, "*")
	} else if r.trust_set {
		reply_bulk_str(c, lb.config_trust_name(&label_scheme, int(r.trust)))
	} else {
		reply_bulk_str(c, "")
	}
	reply_bulk_str(c, "token-keys")
	reply_array(c, len(r.keys))
	for &k in r.keys {
		b := make([dynamic]u8, context.temp_allocator)
		label_hex_encode(&b, k[:])
		reply_bulk(c, b[:])
	}
	if !owners_on {
		return
	}
	reply_bulk_str(c, "owners")
	switch r.owners {
	case .Any:
		reply_bulk_str(c, "*")
	case .Fixed:
		reply_bulk(c, access_fixed_id(r))
	case .None:
		reply_bulk_str(c, "")
	}
}
