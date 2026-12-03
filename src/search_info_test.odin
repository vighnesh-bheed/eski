package main

import "base:runtime"
import "core:strings"
import "core:testing"
import ow "owner"
import vt "vsettype"

@(private = "file")
ft_info_twin_reply :: proc(c: ^Conn, index: ^Search_Index) -> string {
	c.wlen = 0
	c.wpos = 0
	search_reply_info(c, index)
	return strings.clone(string(c.wbuf[:c.wlen]), context.temp_allocator)
}

@(private = "file")
ft_info_twin_total :: proc(reply: string) -> string {
	key :: "+total_index_memory_sz_mb\r\n"
	at := strings.index(reply, key)
	if at < 0 {
		return ""
	}
	rest := reply[at + len(key):]
	head := strings.index(rest, "\r\n")
	if head < 0 {
		return ""
	}
	rest = rest[head + 2:]
	tail := strings.index(rest, "\r\n")
	if tail < 0 {
		return ""
	}
	return rest[:tail]
}

@(private = "file")
ft_info_twin_widen :: proc(index: ^Search_Index) {
	allocator := vt.charge_allocator(&index.real)
	n := len(index.spec.attributes)
	wider := make([]Search_Attribute, 16 * n, allocator)
	copy(wider, index.spec.attributes)
	delete(index.spec.attributes, allocator)
	index.spec.attributes = wider[:n]
}

@(test)
ft_info_sizes_follow_content_for_owner_scoped_callers :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	saved_labels, saved_owners, saved_access := labels_on, owners_on, access
	defer {
		labels_on, owners_on, access = saved_labels, saved_owners, saved_access
	}
	labels_on, owners_on = true, true
	holder := ow.Owner(7)
	access = Access{top = true, label_top = true, operator = true, owner = holder}
	create_words := []string{"FT.CREATE", "twin", "ON", "HASH", "PREFIX", "1", "doc:", "SCHEMA", "public", "TEXT"}
	argv := make([][]u8, len(create_words), context.temp_allocator)
	for word, i in create_words {
		argv[i] = transmute([]u8)word
	}
	spec, err := search_create_parse(argv)
	testing.expect_value(t, err, "")
	if err != "" {
		return
	}
	index := search_index_create("twin", ow.Scope{access.id, holder}, spec, false)
	c := Conn{fd = -1, resp = 2, wcap = 1 << 16}
	c.wbuf = cast([^]u8)runtime.heap_alloc(c.wcap)
	defer runtime.heap_free(c.wbuf)
	scoped := ft_info_twin_reply(&c, index)
	access.owner = ow.SHARED
	operator := ft_info_twin_reply(&c, index)
	access = Access{owner = holder}
	owner_only := ft_info_twin_reply(&c, index)
	before := index.real.bytes
	ft_info_twin_widen(index)
	testing.expect(t, index.real.bytes > before, "the widened block is larger")
	widened_owner_only := ft_info_twin_reply(&c, index)
	access = Access{top = true, label_top = true, operator = true, owner = ow.SHARED}
	widened_operator := ft_info_twin_reply(&c, index)
	access.owner = holder
	widened_scoped := ft_info_twin_reply(&c, index)
	testing.expect(t, ft_info_twin_total(scoped) != "", "the reply carries the total size")
	testing.expect_value(t, widened_scoped, scoped)
	testing.expect_value(t, widened_owner_only, owner_only)
	testing.expect_value(t, ft_info_twin_total(scoped), ft_info_twin_total(owner_only))
	testing.expect(t, ft_info_twin_total(scoped) != ft_info_twin_total(operator), "an owner-scoped caller is not shown allocator sizes")
	testing.expect(t, ft_info_twin_total(widened_operator) != ft_info_twin_total(operator), "the operator keeps the allocator sizes")
	search_index_drop(index, false)
}
