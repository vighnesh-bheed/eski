package main

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import "changelog"
import lb "label"
import "rdb"

@(private = "file")
Log_Fixture :: struct {
	path: string,
	directory: changelog.Directory,
	epoch: changelog.Epoch,
	dir: string,
	limits: changelog.Limits,
	buf: [dynamic]u8,
	selected_db: int,
	enabled: bool,
	forget_seq: u64,
	forget_in_aof: u64,
	preamble: bool,
	rewrite_scheduled: bool,
}

@(private = "file")
log_open :: proc(t: ^testing.T, f: ^Log_Fixture, levels: []string, owners := false) -> bool {
	path, err := os.make_directory_temp("", "eski-change-log-*", context.allocator)
	if !testing.expect_value(t, err, nil) {
		return false
	}
	f.path = path
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	testing.expect_value(t, linux.chmod(cpath, {.IRUSR, .IWUSR, .IXUSR}), linux.Errno.NONE)
	f.dir, f.limits = change_log_dir, change_log_limits
	f.buf, f.selected_db = aof.buf, aof.selected_db
	f.enabled = aof.state == .Enabled
	lb.config_destroy(&label_scheme)
	lb.config_init(&label_scheme)
	for name in levels {
		testing.expect_value(t, lb.config_add_level(&label_scheme, name), lb.Config_Error.None)
	}
	label_scheme_labelled = lb.config_labelled(&label_scheme)
	labels_on = label_scheme_labelled || owners
	owners_on = owners
	f.forget_seq, f.forget_in_aof = access_forget_seq, access_forget_in_aof
	access_forget_seq = 4 if owners else 0
	access_forget_in_aof = access_forget_seq
	f.preamble, f.rewrite_scheduled = aof.preamble, aof.rewrite_scheduled
	aof.preamble, aof.rewrite_scheduled = true, false
	aof.buf = {}
	aof.state = .Enabled
	aof.selected_db = -1
	change_log_dir = path
	change_log_limits = {1 << 20, 1 << 24}
	change_log_aof_switched()
	change_log_startup()
	if !testing.expect(t, change_log_active) || !testing.expect_value(t, changelog.directory_open(&f.directory, path), changelog.Status.Ok) {
		log_close(f)
		return false
	}
	first, status := changelog.directory_first(&f.directory)
	testing.expect_value(t, status, changelog.Status.Ok)
	f.epoch = first.epoch
	return true
}

@(private = "file")
log_close :: proc(f: ^Log_Fixture) {
	if change_log_active {
		change_log_stop("the test is over")
	}
	changelog.directory_close(&f.directory)
	delete(aof.buf)
	aof.buf, aof.selected_db = f.buf, f.selected_db
	aof.state = .Enabled if f.enabled else .Disabled
	aof.preamble, aof.rewrite_scheduled = f.preamble, f.rewrite_scheduled
	change_log_dir, change_log_limits = f.dir, f.limits
	access_forget_seq, access_forget_in_aof = f.forget_seq, f.forget_in_aof
	labels_on = false
	owners_on = false
	label_scheme_labelled = false
	lb.config_destroy(&label_scheme)
	lb.config_default(&label_scheme)
	os.remove_all(f.path)
	delete(f.path)
}

@(private = "file")
write_batch :: proc(batch: string, db_after: int) {
	clear(&aof.buf)
	append(&aof.buf, batch)
	aof.selected_db = db_after
	change_log_aof_written()
}

@(private = "file")
expect_record :: proc(t: ^testing.T, f: ^Log_Fixture, position: u64, db: i32, payload: string) {
	buffer: [dynamic]u8
	defer delete(buffer)
	record, status := changelog.directory_read(&f.directory, {f.epoch, position}, &buffer)
	testing.expect_value(t, status, changelog.Status.Ok)
	testing.expect_value(t, record.db, db)
	testing.expect_value(t, string(record.payload), payload)
}

@(private = "file")
expect_end :: proc(t: ^testing.T, f: ^Log_Fixture, position: u64, want := changelog.Status.End) {
	buffer: [dynamic]u8
	defer delete(buffer)
	_, status := changelog.directory_read(&f.directory, {f.epoch, position}, &buffer)
	testing.expect_value(t, status, want)
}

@(private = "file")
expect_compartments :: proc(t: ^testing.T, f: ^Log_Fixture, position: u64, want: ..string) {
	record: [dynamic]u8
	defer delete(record)
	info, status := changelog.directory_read_scope(&f.directory, {f.epoch, position}, &record)
	testing.expect_value(t, status, changelog.Status.Ok)
	testing.expect_value(t, info.flags, changelog.SCOPE_LABELLED)
	scope: changelog.Scope
	names: [dynamic]string
	defer delete(names)
	testing.expect_value(t, changelog.scope_decode(record[:], &scope, &names), changelog.Status.Ok)
	testing.expect_value(t, strings.join(scope.names[.Compartments], ",", context.temp_allocator), strings.join(want, ",", context.temp_allocator))
	testing.expect_value(t, strings.join(scope.names[.Levels], ",", context.temp_allocator), "U,S")
}

@(private = "file")
expect_forget :: proc(t: ^testing.T, f: ^Log_Fixture, position, want: u64) {
	record: [dynamic]u8
	defer delete(record)
	_, status := changelog.directory_read_scope(&f.directory, {f.epoch, position}, &record)
	testing.expect_value(t, status, changelog.Status.Ok)
	scope: changelog.Scope
	testing.expect_value(t, changelog.scope_decode(record[:], &scope, nil), changelog.Status.Ok)
	testing.expect_value(t, scope.forget, want)
}

@(private = "file")
forget :: proc() {
	access_forget_seq += 1
	change_log_forget_noted()
}

@(private = "file")
add_compartment :: proc(t: ^testing.T, name: string) {
	testing.expect_value(t, lb.config_add_compartment(&label_scheme, name), lb.Config_Error.None)
}

@(test)
a_plain_log_takes_every_batch_unchanged :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Log_Fixture
	if !log_open(t, &f, {lb.DEFAULT_LEVEL}) {
		return
	}
	defer log_close(&f)
	opening := changelog.access_marker(changelog.SCOPE_LABELLED)
	write_batch(opening, -1)
	write_batch("one", 0)
	write_batch("two", 3)
	change_log_scope_changed()
	change_log_aof_switched()
	write_batch("three", 1)
	expect_record(t, &f, 1, -1, opening)
	expect_record(t, &f, 2, -1, "one")
	expect_record(t, &f, 3, 0, "two")
	expect_record(t, &f, 4, -1, "three")
	expect_end(t, &f, 5)
	record: [dynamic]u8
	defer delete(record)
	info, status := changelog.directory_read_scope(&f.directory, {f.epoch, 4}, &record)
	testing.expect_value(t, status, changelog.Status.Ok)
	testing.expect_value(t, info.version, changelog.Version.Plain)
}

@(test)
the_marker_is_left_out_at_the_head_of_a_log_file_alone :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Log_Fixture
	if !log_open(t, &f, {"U", "S"}) {
		return
	}
	defer log_close(&f)
	marker: [dynamic]u8
	defer delete(marker)
	aof_marker_into(&marker)
	opening := string(marker[:])
	testing.expect_value(t, opening, changelog.access_marker(changelog.SCOPE_LABELLED))
	joined :: proc(parts: ..string) -> string {
		return strings.concatenate(parts, context.temp_allocator)
	}
	write_batch(opening, -1)
	expect_end(t, &f, 1)
	write_batch("one", 0)
	write_batch(joined(opening, "two"), 2)
	change_log_aof_switched()
	write_batch(joined(opening, "seed", "three"), 0)
	change_log_aof_switched()
	other := joined(changelog.access_marker(changelog.SCOPE_OWNERS), "four")
	write_batch(other, 0)
	expect_record(t, &f, 1, -1, "one")
	expect_record(t, &f, 2, 0, joined(opening, "two"))
	expect_record(t, &f, 3, -1, "seedthree")
	expect_record(t, &f, 4, -1, other)
	expect_end(t, &f, 5)
}

@(test)
a_changed_scheme_starts_a_segment_after_the_batch_that_holds_it :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Log_Fixture
	if !log_open(t, &f, {"U", "S"}) {
		return
	}
	defer log_close(&f)
	write_batch("one", 0)
	add_compartment(t, "A")
	change_log_scope_changed()
	write_batch("two", 0)
	write_batch("three", 0)
	change_log_scope_changed()
	write_batch("four", 0)
	add_compartment(t, "B")
	change_log_scope_changed()
	add_compartment(t, "C")
	write_batch("five", 0)
	change_log_scope_changed()
	write_batch("six", 0)
	for payload, i in ([]string{"one", "two", "three", "four", "five", "six"}) {
		expect_record(t, &f, u64(i + 1), -1 if i == 0 else 0, payload)
	}
	expect_compartments(t, &f, 1)
	expect_compartments(t, &f, 2)
	expect_compartments(t, &f, 3, "A")
	expect_compartments(t, &f, 4, "A")
	expect_compartments(t, &f, 5, "A")
	expect_compartments(t, &f, 6, "A", "B")
	expect_compartments(t, &f, 7, "A", "B", "C")
	names, err := os.read_all_directory_by_path(f.path, context.temp_allocator)
	testing.expect_value(t, err, nil)
	segments := 0
	for entry in names {
		if strings.has_prefix(entry.name, "eski-change-segment-") {
			segments += 1
		}
	}
	testing.expect_value(t, segments, 4)
}

@(test)
a_log_stops_when_the_server_leaves_its_mode :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Log_Fixture
	if !log_open(t, &f, {"U", "S"}) {
		return
	}
	defer log_close(&f)
	write_batch("one", 0)
	labels_on = false
	write_batch("two", 0)
	testing.expect(t, !change_log_active)
	expect_record(t, &f, 1, -1, "one")
	expect_end(t, &f, 2, .Offline)
}

@(test)
a_forget_ends_its_segment_and_waits_for_the_rewrite :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Log_Fixture
	if !log_open(t, &f, {lb.DEFAULT_LEVEL}, true) {
		return
	}
	defer log_close(&f)
	write_batch("one", 0)
	forget()
	write_batch("two", 0)
	write_batch("three", 0)
	forget()
	forget()
	write_batch("four", 0)
	write_batch("five", 0)
	for want, i in ([]u64{4, 4, 5, 5, 7, 7}) {
		expect_forget(t, &f, u64(i + 1), want)
	}
	change_log_cron()
	testing.expect_value(t, change_log_forgotten(), u64(4))
	expect_record(t, &f, 1, -1, "one")
	access_forget_in_aof = 5
	change_log_cron()
	testing.expect_value(t, change_log_forgotten(), u64(5))
	expect_end(t, &f, 2, .Stale)
	expect_record(t, &f, 3, 0, "three")
	access_forget_in_aof = 7
	change_log_cron()
	testing.expect_value(t, change_log_forgotten(), u64(7))
	expect_end(t, &f, 4, .Stale)
	expect_record(t, &f, 5, 0, "five")
	expect_end(t, &f, 6)
}

@(test)
many_forgets_are_dropped_a_few_segments_at_a_time :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Log_Fixture
	if !log_open(t, &f, {"U", "S"}, true) {
		return
	}
	defer log_close(&f)
	for _ in 0 ..< 2 * CHANGE_LOG_DROPS + 1 {
		forget()
		write_batch("a forget", 0)
	}
	access_forget_in_aof = access_forget_seq
	for passes in 1 ..= 2 {
		change_log_cron()
		testing.expect_value(t, change_log_forgotten(), u64(4 + passes * CHANGE_LOG_DROPS))
	}
	change_log_cron()
	testing.expect_value(t, change_log_forgotten(), access_forget_seq)
	for _ in 0 ..< 2 * CHANGE_LOG_DROPS {
		forget()
		write_batch("a forget", 0)
	}
	access_forget_in_aof = access_forget_seq
	change_log_shutdown()
	testing.expect_value(t, change_log_forgotten(), access_forget_seq)
	expect_end(t, &f, 4 * CHANGE_LOG_DROPS + 2)
}

@(test)
a_stopped_log_keeps_the_forgets_it_did_not_apply :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Log_Fixture
	if !log_open(t, &f, {lb.DEFAULT_LEVEL}, true) {
		return
	}
	defer log_close(&f)
	write_batch("one", 0)
	forget()
	write_batch("two", 0)
	change_log_stop("the test stops it")
	forget()
	access_forget_in_aof = access_forget_seq
	change_log_cron()
	change_log_shutdown()
	testing.expect_value(t, change_log_forgotten(), u64(4))
	expect_record(t, &f, 1, -1, "one")
	change_log_aof_switched()
	change_log_startup()
	testing.expect_value(t, change_log_forgotten(), u64(6))
	expect_end(t, &f, 1, .Wrong_Epoch)
}

@(private = "file")
base_anchor :: proc(t: ^testing.T, record: ^[dynamic]u8) -> (anchor: changelog.Anchor, found: bool) {
	w: rdb.Writer
	rdb.writer_init_mem(&w, true, false)
	defer rdb.writer_destroy(&w)
	change_log_anchor_write(&w)
	r: rdb.Reader
	rdb.reader_init_mem(&r, rdb.writer_bytes(&w), false)
	defer rdb.reader_destroy(&r)
	if len(rdb.writer_bytes(&w)) == 0 {
		return
	}
	testing.expect_value(t, rdb.get_type(&r), rdb.OPCODE_AUX)
	name, named := rdb.get_string(&r, 0)
	testing.expect(t, named && string(name) == changelog.ANCHOR_FIELD)
	value, valued := rdb.get_string(&r, 1)
	testing.expect(t, valued)
	clear(record)
	append(record, ..value)
	status: changelog.Status
	anchor, status = changelog.anchor_decode(record[:])
	testing.expect_value(t, status, changelog.Status.Ok)
	return anchor, true
}

@(private = "file")
expect_info :: proc(t: ^testing.T, status: string, next, anchor: int) {
	b := make([dynamic]u8, context.temp_allocator)
	change_log_info(&b)
	lines := strings.split_lines(string(b[:]), context.temp_allocator)
	if !testing.expect_value(t, len(lines), 5) {
		return
	}
	testing.expect_value(t, lines[0], strings.concatenate({"change_log_status:", status}, context.temp_allocator))
	testing.expect_value(t, len(lines[1]), len("change_log_epoch:") + 32)
	testing.expect_value(t, lines[2], fmt.tprintf("change_log_next_position:%d", next))
	testing.expect_value(t, lines[3], fmt.tprintf("change_log_anchor_position:%d", anchor))
}

@(test)
a_base_names_the_first_position_it_does_not_hold :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Log_Fixture
	if !log_open(t, &f, {lb.DEFAULT_LEVEL}) {
		return
	}
	defer log_close(&f)
	testing.expect(t, aof.rewrite_scheduled)
	record: [dynamic]u8
	defer delete(record)
	expect_info(t, "ok", 1, 0)
	for position in 1 ..= 3 {
		change_log_anchor_take()
		change_log_base_installed()
		anchor, found := base_anchor(t, &record)
		testing.expect(t, found)
		testing.expect_value(t, anchor.info, changelog.Epoch_Info{f.epoch, .Plain, 0})
		testing.expect_value(t, anchor.position, u64(position))
		write_batch("a write", 0)
		expect_info(t, "ok", position + 1, position)
	}
	change_log_anchor_take()
	expect_info(t, "ok", 4, 3)
	change_log_stop("the test stops it")
	expect_info(t, "stopped", 4, 3)
	change_log_anchor_take()
	change_log_base_installed()
	_, found := base_anchor(t, &record)
	testing.expect(t, !found)
	expect_info(t, "stopped", 4, 0)
	aof.preamble, aof.rewrite_scheduled = false, false
	change_log_aof_switched()
	change_log_startup()
	testing.expect(t, change_log_active && !aof.rewrite_scheduled)
	change_log_anchor_take()
	change_log_base_installed()
	_, found = base_anchor(t, &record)
	testing.expect(t, !found)
	expect_info(t, "ok", 1, 0)
	expect_record(t, &f, 3, 0, "a write")
	expect_end(t, &f, 4, .Ended)
}

@(test)
a_base_names_the_scheme_of_the_data_it_holds :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Log_Fixture
	if !log_open(t, &f, {"U", "S"}, true) {
		return
	}
	defer log_close(&f)
	write_batch("one", 0)
	add_compartment(t, "A")
	change_log_anchor_take()
	change_log_scope_changed()
	forget()
	write_batch("two", 0)
	record: [dynamic]u8
	defer delete(record)
	anchor, found := base_anchor(t, &record)
	testing.expect(t, found)
	testing.expect_value(t, anchor.info, changelog.Epoch_Info{f.epoch, .Scoped, changelog.SCOPE_LABELLED | changelog.SCOPE_OWNERS})
	testing.expect_value(t, anchor.position, u64(2))
	scope: changelog.Scope
	names: [dynamic]string
	defer delete(names)
	testing.expect_value(t, changelog.scope_decode(anchor.scope, &scope, &names), changelog.Status.Ok)
	testing.expect_value(t, scope.forget, u64(4))
	testing.expect_value(t, strings.join(scope.names[.Compartments], ",", context.temp_allocator), "A")
	expect_forget(t, &f, 2, 4)
	expect_forget(t, &f, 3, 5)
}

@(test)
a_mode_is_never_turned_on_beside_a_change_log :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f: Log_Fixture
	if !log_open(t, &f, {lb.DEFAULT_LEVEL}) {
		return
	}
	defer log_close(&f)
	runtime_before, owners_before := label_scheme_runtime, owners_wanted
	defer {
		label_scheme_runtime, owners_wanted = runtime_before, owners_before
	}
	label_scheme_runtime = true
	owners_wanted = true
	testing.expect_value(t, label_scheme_apply(), CHANGE_LOG_MODE)
	owners_wanted = false
	add_compartment(t, "A")
	testing.expect_value(t, label_scheme_apply(), CHANGE_LOG_MODE)
	testing.expect(t, !labels_on && !owners_on && change_log_active)
	write_batch("one", 0)
	expect_record(t, &f, 1, -1, "one")
}

@(test)
a_server_without_a_change_log_does_nothing_for_one :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	testing.expect(t, !change_log_active)
	dir, forget_seq := change_log_dir, access_forget_seq
	saved_state, preamble, scheduled := aof.state, aof.preamble, aof.rewrite_scheduled
	defer {
		change_log_dir, access_forget_seq = dir, forget_seq
		aof.state, aof.preamble, aof.rewrite_scheduled = saved_state, preamble, scheduled
	}
	change_log_dir = ""
	aof.state, aof.preamble, aof.rewrite_scheduled = .Enabled, true, false
	base: rdb.Writer
	rdb.writer_init_mem(&base, false, true)
	defer rdb.writer_destroy(&base)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		context.temp_allocator = context.allocator
		change_log_config_startup()
		change_log_startup()
		change_log_scope_changed()
		access_forget_seq += 1
		change_log_forget_noted()
		change_log_anchor_take()
		change_log_anchor_write(&base)
		change_log_base_installed()
		change_log_cron()
		change_log_shutdown()
	}
	testing.expect_value(t, track.total_allocation_count, i64(0))
	testing.expect_value(t, len(rdb.writer_bytes(&base)), 0)
	testing.expect(t, !change_log_active && !aof.rewrite_scheduled)
}

@(test)
the_change_log_and_the_labels_agree_on_canonical_names :: proc(t: ^testing.T) {
	alphabet := "AZ09-_ a,\x00\x80"
	name: [4]u8
	combinations := 1
	for size in 0 ..= len(name) {
		for number in 0 ..< combinations {
			rest := number
			for &byte in name[:size] {
				byte = alphabet[rest % len(alphabet)]
				rest /= len(alphabet)
			}
			text := string(name[:size])
			testing.expectf(t, changelog.scope_name_valid(text) == lb.name_canonical(text), "the two packages disagree on the name %q", text)
		}
		combinations *= len(alphabet)
	}
	long := strings.repeat("A", lb.NAME_MAX + 1, context.temp_allocator)
	testing.expect(t, changelog.scope_name_valid(long[:lb.NAME_MAX]) && lb.name_canonical(long[:lb.NAME_MAX]))
	testing.expect(t, !changelog.scope_name_valid(long) && !lb.name_canonical(long))
}
