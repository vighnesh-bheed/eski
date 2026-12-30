package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:testing"

@(test)
replies_are_parsed_strictly :: proc(t: ^testing.T) {
	whole := [?]struct {
		text: string,
		reply: Reply,
	} {
		{"+OK\r\n", {.Text, "OK", 0}},
		{"+\r\n", {.Text, "", 0}},
		{"-ERR no\r\n", {.Error, "ERR no", 0}},
		{":0\r\n", {.Number, "", 0}},
		{":9223372036854775807\r\n", {.Number, "", 9223372036854775807}},
		{"$0\r\n\r\n", {.Bulk, "", 0}},
		{"$6\r\na\r\nbcd\r\n", {.Bulk, "a\r\nbcd", 6}},
		{"*4\r\n", {.List, "", 4}},
	}
	for one in whole {
		for cut in 0 ..< len(one.text) {
			_, size, ok := reply_parse(transmute([]u8)one.text[:cut])
			testing.expect(t, ok && size == 0, one.text)
		}
		more := fmt.tprintf("%s+next\r\n", one.text)
		reply, size, ok := reply_parse(transmute([]u8)more)
		testing.expect(t, ok, one.text)
		testing.expect_value(t, size, len(one.text))
		testing.expect_value(t, reply, one.reply)
	}
	broken := [?]string {
		"\r\n",
		"OK\r\n",
		"%2\r\n",
		":\r\n",
		":-1\r\n",
		":+1\r\n",
		":01\r\n",
		":1 \r\n",
		":9223372036854775808\r\n",
		"$-1\r\n",
		"$65537\r\n",
		"$1\r\nab\r\n",
		"$1\r\na\rb",
		"*-1\r\n",
	}
	for text in broken {
		_, _, ok := reply_parse(transmute([]u8)text)
		testing.expect(t, !ok, text)
	}
	endless := make([]u8, REPLY_MAX, context.temp_allocator)
	for &byte in endless {
		byte = '+'
	}
	_, size, ok := reply_parse(endless[1:])
	testing.expect(t, ok && size == 0)
	_, _, ok = reply_parse(endless)
	testing.expect(t, !ok)
}

@(test)
a_password_file_is_private_and_holds_one_password :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "eski-replay-*", context.allocator)
	if !testing.expect_value(t, err, nil) {
		return
	}
	defer {
		os.remove_all(root)
		delete(root)
	}
	file := fmt.tprintf("%s/password", root)
	file_name := strings.clone_to_cstring(file, context.temp_allocator)
	testing.expect(t, os.write_entire_file(file, "secret") == nil)
	longest := strings.repeat("a", PASSWORD_MAX, context.temp_allocator)
	cases := [?]struct {
		text: string,
		want: string,
		mode: linux.Mode,
	} {
		{"secret", "secret", {.IRUSR, .IWUSR}},
		{"secret\n", "secret", {.IRUSR}},
		{"two words\n\n", "two words\n", {.IRUSR, .IWUSR}},
		{fmt.tprintf("%s\n", longest), longest, {.IRUSR, .IWUSR}},
		{fmt.tprintf("%sa", longest), "", {.IRUSR, .IWUSR}},
		{"", "", {.IRUSR, .IWUSR}},
		{"\n", "", {.IRUSR, .IWUSR}},
		{"secret", "", {.IRUSR, .IWUSR, .IRGRP}},
		{"secret", "", {.IRUSR, .IWUSR, .IROTH}},
	}
	for one in cases {
		testing.expect_value(t, linux.chmod(file_name, {.IRUSR, .IWUSR}), linux.Errno.NONE)
		testing.expect(t, os.write_entire_file(file, one.text) == nil)
		testing.expect_value(t, linux.chmod(file_name, one.mode), linux.Errno.NONE)
		password, reason, failed := password_read(file)
		defer delete(password)
		testing.expect_value(t, password, one.want)
		testing.expect_value(t, reason == "", one.want != "")
		testing.expect_value(t, failed, linux.Errno.NONE)
	}
	_, reason, failed := password_read(root)
	testing.expect_value(t, reason, "is not a regular file")
	os.remove(file)
	_, _, failed = password_read(file)
	testing.expect_value(t, failed, linux.Errno.ENOENT)
}
