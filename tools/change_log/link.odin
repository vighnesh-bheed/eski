package main

import "core:bytes"
import "core:fmt"
import "core:net"
import "core:sys/linux"

REPLY_MAX :: 65_536

DIRECT_BYTES :: 1 << 20

CONNECT_SECONDS :: 10

Reply_Kind :: enum {
	Text,
	Error,
	Number,
	Bulk,
	List,
}

Reply :: struct {
	kind: Reply_Kind,
	text: string,
	number: u64,
}

Link :: struct {
	fd: linux.Fd,
	open: bool,
	taken: int,
	input: [dynamic]u8,
	output: [dynamic]u8,
	reason: string,
}

reply_parse :: proc(data: []u8) -> (reply: Reply, size: int, ok: bool) {
	line_end := bytes.index(data[:min(len(data), REPLY_MAX)], {'\r', '\n'})
	if line_end < 0 {
		return {}, 0, len(data) < REPLY_MAX
	}
	line := string(data[min(line_end, 1):line_end])
	size = line_end + 2
	switch data[0] {
	case '+':
		return {kind = .Text, text = line}, size, true
	case '-':
		return {kind = .Error, text = line}, size, true
	case ':':
		reply.kind = .Number
	case '$':
		reply.kind = .Bulk
	case '*':
		reply.kind = .List
	case:
		return {}, 0, false
	}
	reply.number, ok = parse_position(line)
	if line != "0" && (!ok || line[0] == '0' || reply.number > u64(max(i64))) {
		return {}, 0, false
	}
	if reply.kind == .Bulk {
		if reply.number > REPLY_MAX {
			return {}, 0, false
		}
		text_end := size + int(reply.number)
		if len(data) < text_end + 2 {
			return {}, 0, true
		}
		if data[text_end] != '\r' || data[text_end + 1] != '\n' {
			return {}, 0, false
		}
		reply.text = string(data[size:text_end])
		size = text_end + 2
	}
	return reply, size, true
}

@(private = "file")
lost :: proc(link: ^Link, err: linux.Errno) -> bool {
	link.reason = "the standby closed the connection" if err == .NONE else fmt.tprintf("the connection to the standby failed with %v", err)
	return false
}

link_open :: proc(link: ^Link, host: string, port: u16) -> bool {
	address := net.parse_address(host)
	if address == nil {
		found, failed := net.resolve_ip4(host)
		if failed != nil {
			found, failed = net.resolve_ip6(host)
		}
		if failed != nil {
			link.reason = fmt.tprintf("the name %s has no address", host)
			return false
		}
		address = found.address
	}
	ip6, is_ip6 := address.(net.IP6_Address)
	fd, err := linux.socket(.INET6 if is_ip6 else .INET, .STREAM, {.CLOEXEC}, .TCP)
	if err != .NONE {
		return lost(link, err)
	}
	limit := linux.Time_Val{seconds = CONNECT_SECONDS}
	linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.SNDTIMEO, &limit)
	if is_ip6 {
		to := linux.Sock_Addr_In6{sin6_family = .INET6, sin6_port = u16be(port), sin6_addr = transmute([16]u8)ip6}
		err = linux.connect(fd, &to)
	} else {
		to := linux.Sock_Addr_In{sin_family = .INET, sin_port = u16be(port), sin_addr = cast([4]u8)address.(net.IP4_Address)}
		err = linux.connect(fd, &to)
	}
	if err != .NONE {
		linux.close(fd)
		return lost(link, .ETIMEDOUT if err == .EINPROGRESS else err)
	}
	limit = {}
	linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.SNDTIMEO, &limit)
	enable: i32 = 1
	linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.KEEPALIVE, &enable)
	tuning := [?]struct {
		option: linux.Socket_TCP_Option,
		value: i32,
	}{{.NODELAY, 1}, {.KEEPIDLE, 10}, {.KEEPINTVL, 5}, {.KEEPCNT, 3}, {.USER_TIMEOUT, 60_000}}
	for &one in tuning {
		linux.setsockopt(fd, linux.SOL_TCP, one.option, &one.value)
	}
	link.fd = fd
	link.open = true
	return true
}

link_close :: proc(link: ^Link) {
	if link.open {
		linux.close(link.fd)
	}
	link.open = false
	link.taken = 0
	clear(&link.input)
	clear(&link.output)
}

link_put :: proc(link: ^Link, count: int, words: ..string) {
	append(&link.output, fmt.tprintf("*%d\r\n", count))
	for word in words {
		append(&link.output, fmt.tprintf("$%d\r\n", len(word)))
		append(&link.output, word)
		append(&link.output, "\r\n")
	}
}

link_payload :: proc(link: ^Link, payload: []u8) -> bool {
	append(&link.output, fmt.tprintf("$%d\r\n", len(payload)))
	if len(payload) > DIRECT_BYTES {
		link_flush(link) or_return
		link_send(link, payload) or_return
	} else {
		append(&link.output, ..payload)
	}
	append(&link.output, "\r\n")
	return true
}

@(private = "file")
link_send :: proc(link: ^Link, data: []u8) -> bool {
	for done := 0; done < len(data); {
		count, err := linux.send(link.fd, data[done:], {.NOSIGNAL})
		if err == .EINTR {
			continue
		}
		if err != .NONE {
			return lost(link, err)
		}
		done += count
	}
	return true
}

link_flush :: proc(link: ^Link) -> bool {
	defer clear(&link.output)
	return link_send(link, link.output[:])
}

link_reply :: proc(link: ^Link) -> (Reply, bool) {
	for {
		reply, size, ok := reply_parse(link.input[link.taken:])
		if !ok {
			return {kind = .Error, text = "a reply this tool does not understand"}, true
		}
		if size > 0 {
			link.taken += size
			return reply, true
		}
		remove_range(&link.input, 0, link.taken)
		link.taken = 0
		filled := len(link.input)
		resize(&link.input, filled + 4096)
		count, err := linux.recv(link.fd, link.input[filled:], {})
		resize(&link.input, filled + max(count, 0))
		if err != .EINTR && count <= 0 {
			return {}, lost(link, err)
		}
	}
}

link_idle :: proc(link: ^Link, ms: i32) -> bool {
	fds := [1]linux.Poll_Fd{{fd = link.fd, events = {.IN}}}
	count, _ := linux.poll(fds[:], ms)
	return count <= 0 || lost(link, .NONE)
}
