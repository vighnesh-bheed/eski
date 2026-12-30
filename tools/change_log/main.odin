package main

import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "../../src/changelog"
import "../../src/rdb"
import "ship"

parse_position :: proc(arg: string) -> (u64, bool) {
	position: u64
	for byte in transmute([]u8)arg {
		if byte < '0' || byte > '9' {
			return 0, false
		}
		digit := u64(byte - '0')
		if position > (max(u64) - digit) / 10 {
			return 0, false
		}
		position = position * 10 + digit
	}
	return position, position != 0
}

epoch_text :: proc(epoch: changelog.Epoch) -> string {
	id := epoch
	return string(hex.encode(id[:], context.temp_allocator))
}

fail :: proc(status: changelog.Status, what := "") -> ! {
	if what != "" {
		fmt.eprintf("%s: ", what)
	}
	fmt.eprintln(status)
	code := 1
	#partial switch status {
	case .End:
		code = 3
	case .Offline:
		code = 4
	case .Wrong_Epoch, .Stale, .Ahead:
		code = 5
	case .Unsupported:
		code = 6
	case .Ended:
		code = 7
	case .Claimed:
		code = 8
	}
	linux.exit_group(i32(code))
}

secret_refuse :: proc(path, reason: string, err: linux.Errno) -> ! {
	fmt.eprintf("%s %s", path, reason)
	if err != .NONE {
		fmt.eprint(err)
	}
	fmt.eprintln()
	linux.exit_group(1)
}

usage :: proc() -> ! {
	fmt.eprintln("usage: eski-change-log DIRECTORY first")
	fmt.eprintln("       eski-change-log DIRECTORY read EPOCH POSITION")
	fmt.eprintln("       eski-change-log DIRECTORY scope EPOCH POSITION")
	fmt.eprintln("       eski-change-log DIRECTORY export EPOCH POSITION [COUNT]")
	fmt.eprintln("       eski-change-log DIRECTORY continue EPOCH POSITION [COUNT]")
	fmt.eprintln("       eski-change-log SNAPSHOT anchor")
	fmt.eprintln("       eski-change-log DIRECTORY ship TARGET --aof-dir DIRECTORY [--aof-name NAME] [--poll-ms N]")
	fmt.eprintln("                       [--snapshot-after-bytes N] [--retain-bytes N] [--seal-key-file FILE]")
	fmt.eprintln("       eski-change-log TARGET restore OUT [--epoch EPOCH --position POSITION] [--snapshot-only]")
	fmt.eprintln("                       [--seal-key-file FILE]")
	fmt.eprintln("       eski-change-log TARGET status [--seal-key-file FILE]")
	fmt.eprintln("       eski-change-log TARGET verify [--seal-key-file FILE]")
	fmt.eprintln("       eski-change-log TARGET replay HOST PORT [--user NAME] [--password-file FILE] [--poll-ms N]")
	fmt.eprintln("                       [--seal-key-file FILE]")
	linux.exit_group(2)
}

parse_cursor :: proc(epoch, position: string) -> (cursor: changelog.Cursor) {
	if len(epoch) != 32 {
		fail(.Invalid)
	}
	if _, ok := hex.decode_into_buffer(transmute([]u8)epoch, cursor.epoch[:]); !ok {
		fail(.Invalid)
	}
	parsed: bool
	cursor.position, parsed = parse_position(position)
	if !parsed {
		fail(.Invalid)
	}
	return
}

write_out :: proc(data: []u8) {
	if status := ship.write_all(1, data); status != .Ok {
		fail(status)
	}
}

read_record :: proc(directory: ^changelog.Directory, cursor: changelog.Cursor) {
	buffer: [dynamic]u8
	defer delete(buffer)
	record, status := changelog.directory_read(directory, cursor, &buffer)
	if status != .Ok {
		fail(status)
	}
	write_out(record.payload)
	fmt.eprintfln("db=%d next=%d", record.db, record.cursor.position + 1)
}

print_settings :: proc(info: changelog.Epoch_Info, record: []u8, place := "") {
	scope: changelog.Scope
	names: [dynamic]string
	defer delete(names)
	if info.version == .Scoped {
		if status := changelog.scope_decode(record, &scope, &names); status != .Ok {
			fail(status)
		}
	}
	owners := scope.flags & changelog.SCOPE_OWNERS != 0
	fmt.printfln("version=%d labelled=%d owners=%d forget=%d%s", int(info.version), int(scope.flags & changelog.SCOPE_LABELLED), int(owners), scope.forget, place)
	settings := [changelog.Scope_List]string {
		.Levels       = "label-levels",
		.Compartments = "label-compartments",
		.Trusts       = "label-trust-levels",
	}
	for list, kind in scope.names {
		if len(list) > 0 {
			joined := strings.join(list, ",", context.temp_allocator)
			fmt.printfln("%s \"%s\"", settings[kind], joined)
		}
	}
	if owners {
		fmt.println("owners yes")
	}
}

print_scope :: proc(directory: ^changelog.Directory, cursor: changelog.Cursor) {
	record: [dynamic]u8
	defer delete(record)
	info, status := changelog.directory_read_scope(directory, cursor, &record)
	if status != .Ok {
		fail(status)
	}
	print_settings(info, record[:])
}

print_anchor :: proc(path: string) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd, err := linux.open(cpath, {.NONBLOCK, .CLOEXEC})
	if err != .NONE {
		fail(.Missing if err == .ENOENT else .IO)
	}
	defer linux.close(fd)
	reader: rdb.Reader
	rdb.reader_init_file(&reader, fd, false)
	defer rdb.reader_destroy(&reader)
	record: [dynamic]u8
	defer delete(record)
	anchor, status := ship.read_anchor(&reader, &record)
	if status == .Missing {
		fmt.eprintln("No_Anchor")
		linux.exit_group(1)
	}
	if status != .Ok {
		fail(status)
	}
	print_settings(anchor.info, anchor.scope, fmt.tprintf(" epoch=%s position=%d", epoch_text(anchor.info.epoch), anchor.position))
}

export_records :: proc(directory: ^changelog.Directory, cursor: changelog.Cursor, limit: u64, fresh: bool) {
	reader: changelog.Reader
	defer changelog.reader_close(&reader)
	if status := changelog.directory_reader_open(directory, &reader, cursor); status != .Ok {
		fail(status)
	}
	if fresh {
		write_out(transmute([]u8)changelog.access_marker(reader.info.flags))
	}
	status := ship.stream(1, &reader, directory, limit)
	#partial switch status {
	case .Ok:
		fmt.eprintfln("next=%d", reader.cursor.position)
	case .End, .Offline, .Incomplete, .Ended:
		fmt.eprintfln("next=%d %v", reader.cursor.position, status)
	case:
		fail(status)
	}
}

main :: proc() {
	args := os.args
	command := args[2] if len(args) > 2 else ""
	switch command {
	case "first", "anchor":
		if len(args) != 3 {
			usage()
		}
	case "status", "verify":
		if len(args) != 3 && (len(args) != 5 || args[3] != "--seal-key-file") {
			usage()
		}
	case "read", "scope":
		if len(args) != 5 {
			usage()
		}
	case "export", "continue":
		if len(args) != 5 && len(args) != 6 {
			usage()
		}
	case "ship", "restore":
		if len(args) < 4 {
			usage()
		}
	case "replay":
		if len(args) < 5 {
			usage()
		}
	case:
		usage()
	}
	switch command {
	case "anchor":
		print_anchor(args[1])
		return
	case "ship":
		run_ship(args[1], args[3], args[4:])
		return
	case "restore":
		run_restore(args[1], args[3], args[4:])
		return
	case "replay":
		run_replay(args[1], args[3], args[4], args[5:])
		return
	case "status":
		run_status(args[1], seal_key(args[4]) if len(args) == 5 else nil)
		return
	case "verify":
		run_verify(args[1], seal_key(args[4]) if len(args) == 5 else nil)
		return
	}
	directory: changelog.Directory
	if status := changelog.directory_open(&directory, args[1]); status != .Ok {
		fail(status)
	}
	defer changelog.directory_close(&directory)
	if command == "first" {
		cursor, status := changelog.directory_first(&directory)
		if status != .Ok {
			fail(status)
		}
		fmt.printfln("%s %d", epoch_text(cursor.epoch), cursor.position)
		return
	}
	cursor := parse_cursor(args[3], args[4])
	switch command {
	case "read":
		read_record(&directory, cursor)
	case "scope":
		print_scope(&directory, cursor)
	case:
		limit := max(u64)
		if len(args) == 6 {
			parsed: bool
			if limit, parsed = parse_position(args[5]); !parsed {
				fail(.Invalid)
			}
		}
		export_records(&directory, cursor, limit, command == "export")
	}
}
