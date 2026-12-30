package main

import "base:intrinsics"
import "core:c/libc"
import "core:fmt"
import "core:strings"
import "core:sys/linux"
import "core:time"
import "../../src/changelog"
import "../../src/seal"
import "ship"

POLL_MS_MAX :: 60_000

stopping: bool

stop :: proc "c" (signal: i32) {
	intrinsics.volatile_store(&stopping, true)
}

option_number :: proc(text: string) -> i64 {
	value, ok := parse_position(text)
	if !ok || value > u64(max(i64)) {
		usage()
	}
	return i64(value)
}

run_ship :: proc(source, target: string, args: []string) {
	poll_ms := i64(100)
	aof_dir: string
	key: ^seal.Key
	options := ship.Options {
		aof_name = "appendonly.aof",
		snapshot_after_bytes = 1 << 30,
		retain_bytes = 8 << 30,
		say = proc(line: string) {
			fmt.eprintln(line)
		},
	}
	for i := 0; i < len(args); i += 2 {
		if i + 1 == len(args) {
			usage()
		}
		value := args[i + 1]
		switch args[i] {
		case "--aof-dir":
			aof_dir = value
		case "--aof-name":
			options.aof_name = value
		case "--poll-ms":
			poll_ms = min(option_number(value), POLL_MS_MAX)
		case "--snapshot-after-bytes":
			options.snapshot_after_bytes = option_number(value)
		case "--retain-bytes":
			options.retain_bytes = option_number(value)
		case "--seal-key-file":
			key = seal_key(value)
		case:
			usage()
		}
	}
	if aof_dir == "" {
		usage()
	}
	options.step = time.Duration(poll_ms) * time.Millisecond
	s := ship.Shipper {
		options = options,
		source = open_directory(source),
		target = {directory = open_directory(target), key = key},
	}
	if status := changelog.directory_claim(&s.target.directory, ship.LOCK_NAME); status != .Ok {
		fail(status, target)
	}
	err: linux.Errno
	s.aof, err = linux.open(strings.clone_to_cstring(aof_dir, context.temp_allocator), {.DIRECTORY, .CLOEXEC})
	if err != .NONE {
		fail(changelog.os_status(err), aof_dir)
	}
	status := ship.shipper_start(&s)
	if s.target.refusal != "" {
		copy_refuse(&s.target, target, status)
	}
	libc.signal(libc.SIGINT, stop)
	libc.signal(libc.SIGTERM, stop)
	for status == .Ok && !intrinsics.volatile_load(&stopping) {
		more: bool
		more, status = ship.shipper_step(&s)
		free_all(context.temp_allocator)
		if !more && status == .Ok {
			linux.poll({}, i32(poll_ms))
		}
	}
	if status != .Ok {
		fail(status)
	}
	ship.shipper_stop(&s)
}
