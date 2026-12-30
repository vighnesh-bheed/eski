package main

import "core:encoding/hex"
import "core:fmt"
import "core:strings"
import "core:sys/linux"
import "core:time"
import "../../src/changelog"
import "../../src/seal"
import "ship"

WINDOW_RECORDS :: 64

WINDOW_BYTES :: 16 << 20

RETRY_MS :: 100

RETRY_MS_MAX :: 5_000

LOSSES_MAX :: 3

PASSWORD_MAX :: 4_096

@(private = "file")
Replay :: struct {
	path: string,
	user: string,
	password: string,
	poll_ms: i32,
	feed: ship.Feed,
	link: Link,
	reached: u64,
	ended: u64,
	losses: int,
}

password_read :: proc(path: string) -> (password, reason: string, err: linux.Errno) {
	text: [PASSWORD_MAX + 2]u8
	size: int
	size, reason, err = seal.secret_read(strings.clone_to_cstring(path, context.temp_allocator), text[:])
	line := strings.trim_suffix(string(text[:size]), "\n")
	if reason == "" && (line == "" || len(line) > PASSWORD_MAX) {
		reason = "must hold a password of 1 to 4096 bytes, optionally followed by one newline"
	}
	if reason != "" {
		return "", reason, err
	}
	return strings.clone(line), "", .NONE
}

@(private = "file")
refuse :: proc(text: string, position: u64) -> ! {
	if position != 0 {
		fmt.eprintf("position %d: ", position)
	}
	fmt.eprintfln("the standby answers: %s", text)
	linux.exit_group(1)
}

@(private = "file")
expect :: proc(link: ^Link, kind: Reply_Kind, position := u64(0)) -> (reply: Reply, ok: bool) {
	reply = link_reply(link) or_return
	if reply.kind == kind {
		return reply, true
	}
	if reply.kind != .Error {
		refuse("a reply of another kind", position)
	}
	for passing in ([?]string{"LOADING", "BUSY", "ERR this standby ", "ERR max number of clients"}) {
		if strings.has_prefix(reply.text, passing) {
			link.reason = fmt.tprintf("the standby answers: %s", reply.text)
			return reply, false
		}
	}
	refuse(reply.text, position)
}

@(private = "file")
log_in :: proc(r: ^Replay) -> bool {
	link := &r.link
	if r.password != "" {
		link_put(link, 3, "AUTH", r.user, r.password)
		link_flush(link) or_return
		_ = expect(link, .Text) or_return
	}
	link_put(link, 2, "CHANGELOG", "POSITION")
	link_flush(link) or_return
	cursor: changelog.Cursor
	for kind, i in ([5]Reply_Kind{.List, .Bulk, .Bulk, .Bulk, .Number}) {
		reply := expect(link, kind) or_return
		known := true
		switch i {
		case 0:
			known = reply.number == 4
		case 1:
			known = reply.text == "epoch"
		case 2:
			if known = len(reply.text) == 2 * len(cursor.epoch); known {
				_, known = hex.decode_into_buffer(transmute([]u8)reply.text, cursor.epoch[:])
			}
		case 3:
			known = reply.text == "next"
		case 4:
			cursor.position = reply.number
		}
		if !known {
			refuse("a position this tool does not understand", 0)
		}
	}
	fmt.eprintfln("the standby expects position %d of epoch %s", cursor.position, epoch_text(cursor.epoch))
	r.reached = cursor.position
	ship.feed_seek(&r.feed, cursor)
	return true
}

@(private = "file")
send_window :: proc(r: ^Replay) -> (count: int, status: changelog.Status) {
	link := &r.link
	for size := 0; count < WINDOW_RECORDS && size < WINDOW_BYTES; {
		record: changelog.Record
		if record, status = ship.feed_next(&r.feed); status != .Ok {
			break
		}
		count += 1
		size += len(record.payload)
		link_put(
			link,
			7,
			"CHANGELOG",
			"APPLY",
			epoch_text(record.cursor.epoch),
			fmt.tprint(record.cursor.position),
			fmt.tprint(record.db),
			fmt.tprint(changelog.crc32c(record.payload)),
		)
		if !link_payload(link, record.payload) {
			break
		}
	}
	return
}

@(private = "file")
take_replies :: proc(r: ^Replay, count: int) -> bool {
	for _ in 0 ..< count {
		reply := expect(&r.link, .Number, r.reached) or_return
		if reply.number != r.reached + 1 {
			refuse(fmt.tprint(reply.number), r.reached)
		}
		r.reached = reply.number
	}
	return true
}

@(private = "file")
wait_for_more :: proc(r: ^Replay, status: changelog.Status) -> bool {
	#partial switch status {
	case .End:
		return link_idle(&r.link, r.poll_ms)
	case .Stale, .Ended, .Wrong_Epoch:
		cursor := r.feed.cursor
		fmt.eprintfln("%v: the copy cannot go on from position %d of epoch %s, so the standby needs a new base", status, cursor.position, epoch_text(cursor.epoch))
		linux.exit_group(9)
	}
	if r.feed.fault == {} {
		copy_refuse(r.feed.target, r.path, status)
	}
	fail(status, string(ship.object_name(r.feed.fault)))
}

@(private = "file")
follow :: proc(r: ^Replay) {
	sent := false
	for {
		count, status := send_window(r)
		sent = sent || count > 0
		link_flush(&r.link)
		if !take_replies(r, count) || count == 0 && !wait_for_more(r, status) {
			break
		}
		free_all(context.temp_allocator)
	}
	if !sent {
		return
	}
	r.losses = 1 if r.reached > r.ended else r.losses + 1
	r.ended = r.reached
	if r.losses == LOSSES_MAX {
		fmt.eprintfln("%s %d times at position %d; its log and its limits proto-max-bulk-len and client-query-buffer-limit can tell why", r.link.reason, LOSSES_MAX, r.reached)
		linux.exit_group(1)
	}
}

run_replay :: proc(path, host, port: string, args: []string) {
	number, valid := parse_position(port)
	if !valid || number > u64(max(u16)) {
		usage()
	}
	r := Replay{path = path, user = "default", poll_ms = 100}
	key: ^seal.Key
	for i := 0; i < len(args); i += 2 {
		if i + 1 == len(args) {
			usage()
		}
		value := args[i + 1]
		switch args[i] {
		case "--user":
			r.user = value
		case "--password-file":
			password, reason, err := password_read(value)
			if reason != "" {
				secret_refuse(value, reason, err)
			}
			r.password = password
		case "--poll-ms":
			r.poll_ms = i32(min(option_number(value), POLL_MS_MAX))
		case "--seal-key-file":
			key = seal_key(value)
		case:
			usage()
		}
	}
	if r.user != "default" && r.password == "" {
		usage()
	}
	target := ship.Target{directory = open_directory(path), key = key}
	r.feed.target = &target
	wait := RETRY_MS
	told := false
	for {
		if link_open(&r.link, host, u16(number)) && log_in(&r) {
			wait = RETRY_MS
			told = false
			follow(&r)
		}
		link_close(&r.link)
		if !told {
			fmt.eprintfln("%s; trying again", r.link.reason)
			told = true
		}
		free_all(context.temp_allocator)
		time.sleep(time.Duration(wait) * time.Millisecond)
		wait = min(2 * wait, RETRY_MS_MAX)
	}
}
