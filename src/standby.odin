package main

import "core:fmt"
import "core:sys/linux"
import "changelog"
import "rdb"

STANDBY_APPENDONLY :: "change-log-standby requires appendonly no"

STANDBY_CHANGE_LOG :: "change-log-standby is incompatible with change-log-dir"

STANDBY_MEMCACHED :: "change-log-standby is incompatible with memcached-port"

STANDBY_ANCHOR :: "change-log-standby needs a snapshot anchored to a change-log position; write one with eski-change-log restore --snapshot-only"

STANDBY_SETTING :: "a standby takes its data and label scheme from the change log it applies"

ERR_STANDBY :: "READONLY You can't write against a read only standby."

ERR_STANDBY_OFF :: "ERR CHANGELOG APPLY needs a server started with change-log-standby yes"

ERR_STANDBY_EPOCH :: "ERR this standby follows another change-log epoch"

ERR_STANDBY_CHECKSUM :: "ERR the record does not match its checksum"

standby_on: bool

standby_state: changelog.Anchor

standby_anchors: int

standby_config_startup :: proc() {
	switch {
	case !standby_on:
	case change_log_dir != "":
		config_fatal(0, "", STANDBY_CHANGE_LOG)
	case aof.wanted:
		config_fatal(0, "", STANDBY_APPENDONLY)
	case mc_port != 0:
		config_fatal(0, "", STANDBY_MEMCACHED)
	}
}

standby_anchor_read :: proc(value: []u8) {
	anchor, _ := changelog.anchor_decode(value)
	standby_state = {info = anchor.info, position = anchor.position}
	standby_anchors += 1
}

standby_anchor_usable :: proc() -> bool {
	return standby_anchors == 1 && standby_state.position != 0 && standby_state.info.flags == change_log_flags(access_server_mode())
}

standby_startup :: proc() {
	if !standby_on {
		return
	}
	if !standby_anchor_usable() {
		plog(LOG_WARNING, "Refusing to start: ", STANDBY_ANCHOR)
		linux.exit_group(1)
	}
	plog(LOG_NOTICE, "This server is a read-only standby; it expects change-log position ", fmt.tprintf("%d", standby_state.position))
}

standby_anchor_write :: proc(w: ^rdb.Writer) -> bool {
	record := make([dynamic]u8, context.temp_allocator)
	if status := change_log_anchor_encode(standby_state.info, standby_state.position, &record); status != .Ok {
		plog(LOG_WARNING, "Can't tie the snapshot to its change-log position: ", fmt.tprintf("%v", status))
		return false
	}
	rdb.put_aux(w, changelog.ANCHOR_FIELD, record[:])
	return true
}

@(private = "file")
standby_sets_quota :: proc(argv: [][]u8) -> bool {
	for i := 3; i + 1 < len(argv); i += 2 {
		if eq_nocase(argv[i], "limit") {
			return true
		}
	}
	return false
}

standby_refuses :: proc(cmd: ^Command, argv: [][]u8, write: bool) -> bool {
	if !standby_on || write {
		return standby_on
	}
	if cmd == nil || len(argv) < 2 {
		return false
	}
	switch cmd.name {
	case "label":
		return eq_nocase(argv[1], "declassify") || eq_nocase(argv[1], "quota") && standby_sets_quota(argv)
	case "owners":
		return aof_operator_record(argv)
	case "debug":
		return eq_nocase(argv[1], "populate") || eq_nocase(argv[1], "reload") || eq_nocase(argv[1], "loadaof")
	}
	return false
}

standby_refuses_setting :: proc(name: string, value: []u8) -> bool {
	if !standby_on || aof.loading {
		return false
	}
	switch name {
	case "label-levels", "label-compartments", "label-trust-levels", "owners":
		return true
	case "appendonly":
		return eq_nocase(value, "yes")
	}
	return false
}

standby_position :: proc() -> (next: changelog.Cursor, running: bool) {
	return {standby_state.info.epoch, standby_state.position}, standby_on
}

standby_info :: proc(b: ^[dynamic]u8) {
	next, running := standby_position()
	if !running {
		return
	}
	epoch := make([dynamic]u8, context.temp_allocator)
	label_hex_encode(&epoch, next.epoch[:])
	info_line_str(b, "change_log_standby_epoch", string(epoch[:]))
	info_line_int(b, "change_log_standby_next_position", i64(next.position))
}

@(private = "file")
standby_replay :: proc(c: ^Conn, db: ^Db, payload: []u8) {
	keyspace_fence()
	scope := access_resume_capture()
	saved_stat, saved_touch, saved_deny := stat_cur, store_no_touch, deny_blocking
	stat_cur, store_no_touch, deny_blocking = nil, false, true
	aof.loading, pst.loading = true, true
	name := fmt.tprintf("for change-log position %d", standby_state.position)
	if !aof_apply(name, db, payload) {
		plog(LOG_WARNING, "The change-log record at position ", fmt.tprintf("%d", standby_state.position), " cannot be applied, so this standby stops")
		linux.exit_group(1)
	}
	aof.loading, pst.loading = false, false
	stat_cur, store_no_touch, deny_blocking = saved_stat, saved_touch, saved_deny
	standby_state.position += 1
	db_cur = c.db
	if labels_on && access_resume_enter(scope) {
		access_resume_partition(c.db, false)
	}
}

standby_apply :: proc(c: ^Conn, argv: [][]u8) {
	next, running := standby_position()
	if !running {
		reply_error(c, ERR_STANDBY_OFF)
		return
	}
	epoch := make([dynamic]u8, context.temp_allocator)
	label_hex_encode(&epoch, next.epoch[:])
	if !bytes_eq(argv[2], epoch[:]) {
		reply_error(c, ERR_STANDBY_EPOCH)
		return
	}
	numbers: [3]i64
	for &number, i in numbers {
		parsed: bool
		if number, parsed = parse_i64(argv[3 + i]); !parsed {
			reply_error(c, ERR_NOT_INT)
			return
		}
	}
	position, db, checksum, payload := numbers[0], numbers[1], numbers[2], argv[6]
	switch {
	case position != i64(next.position):
		reply_error_parts(c, "ERR this standby expects position ", fmt.tprintf("%d", next.position))
	case db < -1 || db >= i64(len(dbs)):
		reply_error(c, ERR_DB_RANGE)
	case len(payload) == 0 || len(payload) > changelog.MAX_PAYLOAD:
		reply_error(c, ERR_SYNTAX)
	case checksum != i64(changelog.crc32c(payload)):
		reply_error(c, ERR_STANDBY_CHECKSUM)
	case:
		standby_replay(c, &dbs[max(db, 0)], payload)
		reply_int(c, i64(standby_state.position))
	}
}
