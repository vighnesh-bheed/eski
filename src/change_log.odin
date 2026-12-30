package main

import "core:fmt"
import "core:strings"
import "core:sys/linux"
import "changelog"
import "rdb"

CHANGE_LOG_APPENDONLY :: "change-log-dir requires appendonly yes"

CHANGE_LOG_ENCRYPTED :: "change-log-dir is incompatible with encrypted persistence"

CHANGE_LOG_MODE :: "a label scheme or owner mode cannot be turned on while change-log-dir is configured; set it in the configuration and restart"

CHANGE_LOG_DIRECTORY :: "dir cannot change while change-log-dir is configured"

ERR_CHANGE_LOG_RELOAD :: "ERR DEBUG reload is incompatible with change-log-dir"

CHANGE_LOG_DROPS :: 8

change_log_dir: string

change_log_limits: changelog.Limits

change_log_active: bool

@(private = "file")
change_log_state: changelog.Log

@(private = "file")
change_log_directory: changelog.Directory

@(private = "file")
change_log_db := i32(-1)

@(private = "file")
change_log_scope: [dynamic]u8

@(private = "file")
change_log_scope_next: [dynamic]u8

change_log_scope_waits: bool

@(private = "file")
change_log_scope_moved: bool

@(private = "file")
change_log_anchor: [dynamic]u8

@(private = "file")
change_log_anchor_taken: u64

@(private = "file")
change_log_anchor_installed: u64

change_log_config_startup :: proc() {
	if change_log_dir == "" {
		return
	}
	if encryption_key_file != "" || encryption_key_file_previous != "" || encryption_adopt_plain {
		config_fatal(0, "", CHANGE_LOG_ENCRYPTED)
	}
	if !aof.wanted {
		config_fatal(0, "", CHANGE_LOG_APPENDONLY)
	}
	if change_log_limits.retain_bytes < change_log_limits.segment_bytes {
		config_fatal(0, "", "change-log-retain-bytes must be at least change-log-segment-bytes")
	}
}

change_log_flags :: proc(mode: Access_Mode) -> (flags: u8) {
	if mode.labelled {
		flags |= changelog.SCOPE_LABELLED
	}
	if mode.owners {
		flags |= changelog.SCOPE_OWNERS
	}
	return
}

change_log_scope_encode :: proc(mode: Access_Mode, out: ^[dynamic]u8) -> changelog.Status {
	names: [Label_Name_Kind][dynamic]string
	for &list, kind in names {
		list = make([dynamic]string, context.temp_allocator)
		label_scheme_names(kind, &list)
	}
	scope := changelog.Scope {
		flags = change_log_flags(mode),
		forget = access_forget_seq if mode.owners else 0,
		names = {.Levels = names[.Level][:], .Compartments = names[.Compartment][:], .Trusts = names[.Trust][:]},
	}
	return changelog.scope_encode(scope, out)
}

change_log_scope_changed :: proc() {
	mode := access_server_mode()
	if !change_log_active || mode == {} {
		return
	}
	if status := change_log_scope_encode(mode, &change_log_scope_next); status != .Ok {
		change_log_stop(fmt.tprintf("%v", status))
		return
	}
	change_log_scope_waits = true
	if !aof.in_cmd && !aof.in_tx {
		change_log_scope_recorded()
	}
}

change_log_scope_recorded :: proc() {
	change_log_scope, change_log_scope_next = change_log_scope_next, change_log_scope
	change_log_scope_waits = false
	change_log_scope_moved = true
}

@(private = "file")
change_log_open :: proc() -> (status: changelog.Status) {
	changelog.close(&change_log_state)
	if status = changelog.directory_open(&change_log_directory, change_log_dir); status != .Ok {
		return
	}
	defer if status != .Ok {
		changelog.directory_close(&change_log_directory)
	}
	if status = changelog.directory_lock(&change_log_directory, true); status != .Ok {
		return
	}
	defer changelog.directory_unlock(&change_log_directory)
	if status = changelog.directory_claim(&change_log_directory); status != .Ok {
		return
	}
	disk := changelog.directory_disk(&change_log_directory)
	previous: changelog.Log
	defer changelog.close(&previous)
	if status = changelog.recover(&previous, disk, change_log_limits); status != .Ok && status != .Missing {
		return
	}
	epoch: changelog.Epoch
	if epoch, status = changelog.random_epoch(); status != .Ok {
		return
	}
	mode := access_server_mode()
	if mode == {} {
		return changelog.begin(&change_log_state, disk, epoch, change_log_limits, &previous)
	}
	if status = change_log_scope_encode(mode, &change_log_scope); status != .Ok {
		return
	}
	return changelog.begin_scoped(&change_log_state, disk, epoch, change_log_limits, change_log_scope[:], &previous)
}

change_log_startup :: proc() {
	if change_log_dir == "" {
		return
	}
	if status := change_log_open(); status != .Ok {
		plog(LOG_WARNING, "Can't open the change log: ", fmt.tprintf("%v", status))
		linux.exit_group(1)
	}
	change_log_active = true
	change_log_anchor_installed = 0
	if aof.preamble {
		aof.rewrite_scheduled = true
	}
}

change_log_detach :: proc() {
	changelog.directory_close(&change_log_directory)
	change_log_active = false
}

change_log_stop :: proc(reason: string) {
	plog(LOG_WARNING, "Change log stopped; its current epoch will no longer accept records: ", reason)
	change_log_detach()
	change_log_forget_warn()
}

change_log_forgotten :: proc() -> u64 {
	return change_log_state.segments[0].forget if len(change_log_state.segments) > 0 else 0
}

@(private = "file")
change_log_forget_warn :: proc() {
	if owners_on && change_log_forgotten() < access_forget_seq {
		plog(LOG_WARNING, "The change log in ", change_log_dir, " can still hold data that OWNERS FORGET removed, up to forget sequence ", fmt.tprintf("%d", access_forget_seq), "; the next start with this change-log-dir removes it, or delete the files")
	}
}

change_log_forget_noted :: proc() {
	if change_log_active {
		change_log_scope_changed()
	} else if change_log_dir != "" && !aof.loading {
		change_log_forget_warn()
	}
}

@(private = "file")
change_log_drop_forgotten :: proc(most: int) {
	if !change_log_active || len(change_log_state.segments) < 2 || change_log_forgotten() >= access_forget_in_aof {
		return
	}
	status := changelog.directory_lock(&change_log_directory, true)
	if status == .Ok {
		status = changelog.drop_forgotten(&change_log_state, access_forget_in_aof, most)
	}
	if status != .Ok {
		change_log_stop(fmt.tprintf("%v", status))
		return
	}
	changelog.directory_unlock(&change_log_directory)
	if change_log_forgotten() >= access_forget_in_aof {
		plog(LOG_NOTICE, "The change log no longer holds records from before OWNERS FORGET, up to forget sequence ", fmt.tprintf("%d", access_forget_in_aof))
	}
}

change_log_cron :: proc() {
	change_log_drop_forgotten(CHANGE_LOG_DROPS)
}

change_log_shutdown :: proc() {
	if change_log_dir == "" || pst.loading {
		return
	}
	change_log_drop_forgotten(max(int))
	change_log_forget_warn()
}

change_log_payload :: proc(flags: u8, db: i32, batch: []u8) -> []u8 {
	if flags == 0 || db != -1 {
		return batch
	}
	return transmute([]u8)strings.trim_prefix(string(batch), changelog.access_marker(flags))
}

change_log_capture :: proc(log: ^changelog.Log, db: i32, batch: []u8) -> changelog.Status {
	payload := change_log_payload(log.info.flags, db, batch)
	if len(payload) > 0 {
		changelog.append_record(log, db, payload) or_return
	}
	if !change_log_scope_moved {
		return .Ok
	}
	change_log_scope_moved = false
	return changelog.set_scope(log, change_log_scope[:])
}

change_log_aof_written :: proc() {
	if seal_on || aof.state != .Enabled || change_log_flags(access_server_mode()) != change_log_state.info.flags {
		change_log_stop("incompatible persistence mode")
		return
	}
	status := changelog.directory_lock(&change_log_directory, true)
	if status == .Ok {
		status = change_log_capture(&change_log_state, change_log_db, aof.buf[:])
		if status == .Ok {
			change_log_db = i32(aof.selected_db)
			changelog.directory_unlock(&change_log_directory)
			return
		}
	}
	change_log_stop(fmt.tprintf("%v", status))
}

change_log_aof_switched :: proc() {
	change_log_db = -1
}

change_log_anchor_encode :: proc(info: changelog.Epoch_Info, position: u64, out: ^[dynamic]u8) -> changelog.Status {
	scope := make([dynamic]u8, context.temp_allocator)
	if mode := access_server_mode(); mode != {} {
		change_log_scope_encode(mode, &scope) or_return
	}
	return changelog.anchor_encode({info, position, scope[:]}, out)
}

change_log_anchor_take :: proc() {
	clear(&change_log_anchor)
	change_log_anchor_taken = 0
	if !change_log_active || !aof.preamble {
		return
	}
	position := change_log_state.next.position
	if status := change_log_anchor_encode(change_log_state.info, position, &change_log_anchor); status != .Ok {
		clear(&change_log_anchor)
		plog(LOG_WARNING, "Can't tie the append-only base to its change-log position: ", fmt.tprintf("%v", status))
		return
	}
	change_log_anchor_taken = position
}

change_log_anchor_write :: proc(w: ^rdb.Writer) {
	if len(change_log_anchor) > 0 {
		rdb.put_aux(w, changelog.ANCHOR_FIELD, change_log_anchor[:])
	}
}

change_log_base_installed :: proc() {
	change_log_anchor_installed = change_log_anchor_taken
}

change_log_position :: proc() -> (next: changelog.Cursor, running: bool) {
	return change_log_state.next, change_log_active
}

change_log_info :: proc(b: ^[dynamic]u8) {
	next, running := change_log_position()
	if next == {} {
		return
	}
	epoch := make([dynamic]u8, context.temp_allocator)
	label_hex_encode(&epoch, next.epoch[:])
	info_line_str(b, "change_log_status", "ok" if running else "stopped")
	info_line_str(b, "change_log_epoch", string(epoch[:]))
	info_line_int(b, "change_log_next_position", i64(next.position))
	info_line_int(b, "change_log_anchor_position", i64(change_log_anchor_installed))
}
