package ship

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import "core:time"
import "../../../src/changelog"
import "../../../src/rdb"
import "../../../src/seal"

@(private = "file")
SEGMENTS :: changelog.Limits{200, 1 << 20}

@(private = "file")
Fixture :: struct {
	root: string,
	source: changelog.Directory,
	log: changelog.Log,
	shipper: Shipper,
	key: ^seal.Key,
}

@(private = "file")
key_of :: proc(number: u8) -> (key: seal.Key) {
	for &byte, i in key.bytes {
		byte = number + u8(i)
	}
	seal.key_set_id(&key)
	return
}

@(private = "file")
place :: proc(f: ^Fixture, name: string) -> string {
	return fmt.tprintf("%s/%s", f.root, name)
}

@(private = "file")
file_of :: proc(f: ^Fixture, object: Object) -> string {
	return fmt.tprintf("%s/target/%s", f.root, object_name(object))
}

@(private = "file")
epoch_of :: proc(number: u8) -> changelog.Epoch {
	return {0 = number, 15 = 9}
}

@(private = "file")
expect_ok :: proc(t: ^testing.T, status: changelog.Status, loc := #caller_location) -> bool {
	return testing.expect_value(t, status, changelog.Status.Ok, loc)
}

@(private = "file")
scope_bytes :: proc(t: ^testing.T, forget: u64) -> []u8 {
	record := make([dynamic]u8, context.temp_allocator)
	scope := changelog.Scope{flags = changelog.SCOPE_OWNERS, forget = forget}
	scope.names[.Levels] = {"UNCLASSIFIED"}
	expect_ok(t, changelog.scope_encode(scope, &record))
	return record[:]
}

@(private = "file")
fixture_open :: proc(t: ^testing.T, f: ^Fixture, limits := SEGMENTS, scope: []u8 = nil) -> bool {
	root, err := os.make_directory_temp("", "eski-ship-*", context.allocator)
	if !testing.expect_value(t, err, nil) {
		return false
	}
	f.root = root
	for name in ([3]string{"source", "target", "aof"}) {
		made := linux.mkdir(strings.clone_to_cstring(place(f, name), context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
		testing.expect_value(t, made, linux.Errno.NONE)
	}
	if !expect_ok(t, changelog.directory_open(&f.source, place(f, "source"))) {
		return false
	}
	disk := changelog.directory_disk(&f.source)
	if scope == nil {
		return expect_ok(t, changelog.begin(&f.log, disk, epoch_of(1), limits))
	}
	return expect_ok(t, changelog.begin_scoped(&f.log, disk, epoch_of(1), limits, scope))
}

@(private = "file")
fixture_close :: proc(f: ^Fixture) {
	changelog.close(&f.log)
	changelog.directory_close(&f.source)
	os.remove_all(f.root)
	delete(f.root)
}

@(private = "file")
restart :: proc(t: ^testing.T, f: ^Fixture, number: u8, scope: []u8 = nil) {
	disk, limits := f.log.disk, f.log.limits
	changelog.close(&f.log)
	previous: changelog.Log
	defer changelog.close(&previous)
	expect_ok(t, changelog.recover(&previous, disk, limits))
	if scope == nil {
		expect_ok(t, changelog.begin(&f.log, disk, epoch_of(number), limits, &previous))
	} else {
		expect_ok(t, changelog.begin_scoped(&f.log, disk, epoch_of(number), limits, scope, &previous))
	}
}

@(private = "file")
change :: proc(position: u64) -> string {
	return fmt.tprintf("change %d;", position)
}

@(private = "file")
write :: proc(t: ^testing.T, f: ^Fixture, count: int) {
	for _ in 0 ..< count {
		position := f.log.next.position
		expect_ok(t, changelog.append_record(&f.log, i32(position % 3), transmute([]u8)change(position)))
	}
}

@(private = "file")
changes :: proc(first, next: u64) -> string {
	text := strings.builder_make(context.temp_allocator)
	for position in first ..< next {
		if position == first {
			fmt.sbprintf(&text, "*2\r\n$6\r\nSELECT\r\n$1\r\n%d\r\n", position % 3)
		}
		strings.write_string(&text, change(position))
	}
	return strings.to_string(text)
}

@(private = "file")
put_base :: proc(t: ^testing.T, f: ^Fixture, sequence: int, position: u64, damaged := false, padding := 0) {
	record: [dynamic]u8
	defer delete(record)
	expect_ok(t, changelog.anchor_encode({info = f.log.info, position = position, scope = f.log.scope[:]}, &record))
	w: rdb.Writer
	rdb.writer_init_mem(&w, false, true)
	defer rdb.writer_destroy(&w)
	rdb.put_header(&w, 0, 0, true)
	rdb.put_aux(&w, changelog.ANCHOR_FIELD, record[:])
	if padding > 0 {
		filler := make([]u8, padding)
		defer delete(filler)
		rdb.put_aux(&w, "padding", filler)
	}
	rdb.put_trailer(&w)
	data := rdb.writer_bytes(&w)
	if damaged {
		data[len(data) - 1] ~= 1
	}
	testing.expect(t, os.write_entire_file(place(f, fmt.tprintf("aof/appendonly.aof.%d.base.rdb", sequence)), data) == nil)
}

@(private = "file")
start :: proc(t: ^testing.T, f: ^Fixture) -> changelog.Status {
	s := &f.shipper
	s^ = {
		options = {aof_name = "appendonly.aof", step = time.Minute, snapshot_after_bytes = 1 << 30, retain_bytes = 1 << 33},
	}
	expect_ok(t, changelog.directory_open(&s.source, place(f, "source")))
	expect_ok(t, changelog.directory_open(&s.target.directory, place(f, "target")))
	expect_ok(t, changelog.directory_claim(&s.target.directory, LOCK_NAME))
	s.target.key = f.key
	err: linux.Errno
	s.aof, err = linux.open(strings.clone_to_cstring(place(f, "aof"), context.temp_allocator), {.DIRECTORY, .CLOEXEC})
	testing.expect_value(t, err, linux.Errno.NONE)
	return shipper_start(s)
}

@(private = "file")
stop :: proc(f: ^Fixture) {
	s := &f.shipper
	shipper_stop(s)
	changelog.directory_close(&s.source)
	changelog.directory_close(&s.target.directory)
	linux.close(s.aof)
}

@(private = "file")
drain :: proc(t: ^testing.T, f: ^Fixture, loc := #caller_location) {
	for _ in 0 ..< 1000 {
		more, status := shipper_step(&f.shipper)
		if !expect_ok(t, status, loc) || !more {
			return
		}
	}
	testing.expect(t, false, "the shipper never rests", loc = loc)
}

@(private = "file")
shape :: proc(m: Manifest) -> string {
	text := strings.builder_make(context.temp_allocator)
	for section in m.sections {
		fmt.sbprintf(&text, "[%d %s", section.info.epoch[0], STATE_NAMES[section.state])
		for entry in section.entries {
			if entry.kind == .Log {
				fmt.sbprintf(&text, " %d-%d", entry.first, entry.last)
			} else {
				fmt.sbprintf(&text, " @%d", entry.first)
			}
			if entry.forget > 0 {
				fmt.sbprintf(&text, ":%d", entry.forget)
			}
		}
		strings.write_string(&text, "]")
	}
	return strings.to_string(text)
}

@(private = "file")
expect_target :: proc(t: ^testing.T, f: ^Fixture, want: string, loc := #caller_location) {
	m: Manifest
	defer manifest_destroy(&m)
	target := &f.shipper.target
	expect_ok(t, manifest_load(target, &m), loc)
	testing.expect_value(t, shape(m), want, loc)
	listed := 0
	for &section in m.sections {
		for entry in section.entries {
			listed += 1
			expect_ok(t, object_check(target, {entry.kind, {section.info.epoch, entry.first}}, entry), loc)
		}
	}
	names, status := directory_names(target.fd)
	expect_ok(t, status, loc)
	found := 0
	for name in names {
		_, shipped := object_parse(name)
		found += int(shipped)
	}
	testing.expect_value(t, found, listed, loc)
}

@(private = "file")
find :: proc(f: ^Fixture, m: ^Manifest, r: ^Restore, number: u8, position: u64) -> changelog.Status {
	r.target = &f.shipper.target
	manifest_load(r.target, m) or_return
	return restore_find(r, m, epoch_of(number), position)
}

@(private = "file")
expect_restore :: proc(t: ^testing.T, f: ^Fixture, number: u8, from, position: u64, loc := #caller_location) {
	m: Manifest
	defer manifest_destroy(&m)
	r: Restore
	defer delete(r.record)
	if !expect_ok(t, find(f, &m, &r, number, position), loc) {
		return
	}
	testing.expect_value(t, r.snapshot.first, from, loc)
	expect_ok(t, restore_check(&r), loc)
	out := place(f, fmt.tprintf("out-%d-%d", number, position))
	expect_ok(t, restore_log(&r, out), loc)
	stored, _ := os.read_entire_file(fmt.tprintf("%s/%s/%s", out, LOG_FOLDER, LOG_CHANGES), context.temp_allocator)
	testing.expect_value(t, string(stored), fmt.tprintf("%s%s", changelog.access_marker(r.section.info.flags), changes(from, position)), loc)
	base, _ := os.read_entire_file(fmt.tprintf("%s/%s/%s", out, LOG_FOLDER, LOG_BASE), context.temp_allocator)
	names, status := directory_names(f.shipper.aof)
	expect_ok(t, status, loc)
	shipped := false
	for name in names {
		source, _ := os.read_entire_file(place(f, fmt.tprintf("aof/%s", name)), context.temp_allocator)
		shipped |= string(source) == string(base)
	}
	testing.expect(t, len(base) > 0 && shipped, loc = loc)
	testing.expect(t, os.remove_all(out) == nil, loc = loc)
}

@(private = "file")
expect_sealed :: proc(t: ^testing.T, f: ^Fixture, loc := #caller_location) {
	names, status := directory_names(f.shipper.target.fd)
	expect_ok(t, status, loc)
	for name in names {
		if name == "." || name == ".." || name == LOCK_NAME {
			continue
		}
		data, _ := os.read_entire_file(place(f, fmt.tprintf("target/%s", name)), context.temp_allocator)
		testing.expect(t, seal.looks_encrypted(data) && !strings.contains(string(data), "change"), name, loc = loc)
	}
}

@(private = "file")
expect_no_restore :: proc(t: ^testing.T, f: ^Fixture, number: u8, position: u64, want: changelog.Status, loc := #caller_location) {
	m: Manifest
	defer manifest_destroy(&m)
	r: Restore
	testing.expect_value(t, find(f, &m, &r, number, position), want, loc)
}

@(private = "file")
damage :: proc(t: ^testing.T, f: ^Fixture, kind: Kind, position: u64, gone := false) {
	name := file_of(f, {kind, {epoch_of(1), position}})
	if gone {
		testing.expect(t, os.remove(name) == nil)
		return
	}
	data, _ := os.read_entire_file(name, context.temp_allocator)
	testing.expect(t, len(data) > 0)
	data[len(data) - 1] ~= 1
	testing.expect(t, os.write_entire_file(name, data) == nil)
}

@(private = "file")
expect_feed :: proc(t: ^testing.T, f: ^Feed, next: u64, want: changelog.Status, loc := #caller_location) {
	status: changelog.Status
	for status == .Ok {
		position := f.cursor.position
		record: changelog.Record
		if record, status = feed_next(f); status == .Ok {
			testing.expect_value(t, record.cursor, changelog.Cursor{f.cursor.epoch, position}, loc)
			testing.expect_value(t, record.db, i32(position % 3), loc)
			testing.expect_value(t, string(record.payload), change(position), loc)
		}
	}
	testing.expect_value(t, status, want, loc)
	testing.expect_value(t, f.cursor.position, next, loc)
}

@(test)
objects_equal_the_segments_they_came_from :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	write(t, &f, 10)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	drain(t, &f)
	expect_target(t, &f, "")
	put_base(t, &f, 1, 1)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-8 9-10]")
	write(t, &f, 3)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-8 9-12 13-13]")
	for segment in f.log.segments {
		name := fmt.tprintf("source/eski-change-segment-%s-%016x.log", hex_text(f.log.info.epoch[:]), segment.cursor.position)
		source, _ := os.read_entire_file(place(&f, name), context.temp_allocator)
		object, _ := os.read_entire_file(file_of(&f, {.Log, segment.cursor}), context.temp_allocator)
		testing.expect(t, len(source) > 0 && string(source) == string(object))
	}
	for position in u64(1) ..= 14 {
		expect_restore(t, &f, 1, 1, position)
	}
	expect_no_restore(t, &f, 1, 15, .Ahead)
	expect_no_restore(t, &f, 2, 1, .Wrong_Epoch)
}

@(test)
a_snapshot_inside_a_log_keeps_the_changes_after_it :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	write(t, &f, 10)
	put_base(t, &f, 1, 1)
	drain(t, &f)
	put_base(t, &f, 2, 7)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-8 9-10]")
	f.shipper.options.snapshot_after_bytes = 100
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-8 @7 9-10]")
	write(t, &f, 2)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-8 @7 9-10 11-12]")
	expect_restore(t, &f, 1, 1, 6)
	expect_restore(t, &f, 1, 7, 7)
	bytes: i64
	for entry in f.shipper.manifest.sections[0].entries {
		bytes += entry.size
	}
	f.shipper.options.retain_bytes = bytes - 1
	write(t, &f, 1)
	drain(t, &f)
	expect_target(t, &f, "[1 open 5-8 @7 9-10 11-12 13-13]")
	expect_no_restore(t, &f, 1, 6, .Stale)
	for position in u64(7) ..= 14 {
		expect_restore(t, &f, 1, 7, position)
	}
	f.shipper.options.retain_bytes = 1
	write(t, &f, 1)
	drain(t, &f)
	expect_target(t, &f, "[1 open 5-8 @7 9-10 11-12 13-14]")
}

@(test)
a_restarted_shipper_goes_on_after_the_listed_bytes :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	write(t, &f, 6)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-6]")
	stop(&f)
	last := Object{.Log, {epoch_of(1), 5}}
	data, _ := os.read_entire_file(file_of(&f, last), context.temp_allocator)
	longer := strings.concatenate({string(data), "unlisted"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(file_of(&f, last), longer) == nil)
	for object in ([3]Object{{.Log, {epoch_of(1), 7}}, {.Snapshot, {epoch_of(1), 7}}, {.Log, {epoch_of(2), 1}}}) {
		testing.expect(t, os.write_entire_file(file_of(&f, object), "unlisted") == nil)
	}
	other := place(&f, "target/eski-ship-log-of-the-operator.log")
	testing.expect(t, os.write_entire_file(other, "kept") == nil)
	write(t, &f, 3)
	expect_ok(t, start(t, &f))
	expect_target(t, &f, "[1 open @1 1-4 5-6]")
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-6 7-8 9-9]")
	testing.expect(t, os.exists(other))
	expect_restore(t, &f, 1, 1, 10)
	stop(&f)
	os.remove(place(&f, "target/eski-ship-manifest"))
	testing.expect_value(t, start(t, &f), changelog.Status.Missing)
	stop(&f)
	testing.expect(t, os.exists(file_of(&f, {.Log, {epoch_of(1), 7}})))
}

@(test)
a_damaged_copy_is_written_again_from_the_log :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	write(t, &f, 10)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	drain(t, &f)
	put_base(t, &f, 2, 7)
	f.shipper.options.snapshot_after_bytes = 100
	drain(t, &f)
	write(t, &f, 4)
	drain(t, &f)
	whole := "[1 open @1 1-4 5-8 @7 9-10 11-12 13-14]"
	expect_target(t, &f, whole)
	stop(&f)
	damage(t, &f, .Log, 5)
	damage(t, &f, .Log, 11, gone = true)
	expect_ok(t, start(t, &f))
	expect_target(t, &f, whole)
	stop(&f)
	os.remove(place(&f, "source/eski-change-epoch"))
	damage(t, &f, .Log, 9)
	testing.expect_value(t, start(t, &f), changelog.Status.Missing)
	stop(&f)
	testing.expect(t, os.exists(file_of(&f, {.Log, {epoch_of(1), 9}})))
}

@(test)
a_damaged_copy_without_its_source_keeps_what_can_be_restored :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f, {200, 500}) {
		return
	}
	defer fixture_close(&f)
	write(t, &f, 8)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	drain(t, &f)
	put_base(t, &f, 2, 7)
	f.shipper.options.snapshot_after_bytes = 100
	drain(t, &f)
	write(t, &f, 8)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-8 @7 9-12 13-16]")
	stop(&f)
	damage(t, &f, .Log, 1)
	damage(t, &f, .Log, 13)
	expect_ok(t, start(t, &f))
	expect_target(t, &f, "[1 open @1 5-8 @7 9-12 13-16]")
	expect_restore(t, &f, 1, 1, 1)
	expect_no_restore(t, &f, 1, 6, .Stale)
	expect_restore(t, &f, 1, 7, 17)
	stop(&f)
	damage(t, &f, .Snapshot, 7, gone = true)
	expect_ok(t, start(t, &f))
	expect_target(t, &f, "[1 open @1]")
	drain(t, &f)
	put_base(t, &f, 3, 17)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 @17]")
	stop(&f)
	damage(t, &f, .Snapshot, 1)
	damage(t, &f, .Snapshot, 17)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	expect_target(t, &f, "")
	drain(t, &f)
	expect_target(t, &f, "[1 open @17]")
}

@(test)
a_gap_waits_for_a_base_after_it :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f, {200, 500}) {
		return
	}
	defer fixture_close(&f)
	write(t, &f, 5)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	drain(t, &f)
	write(t, &f, 40)
	drain(t, &f)
	put_base(t, &f, 2, 5)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-5]")
	put_base(t, &f, 3, 44)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-5 @44 44-44 45-45]")
	expect_restore(t, &f, 1, 1, 6)
	expect_no_restore(t, &f, 1, 7, .Stale)
	expect_no_restore(t, &f, 1, 43, .Stale)
	expect_restore(t, &f, 1, 44, 46)
}

@(test)
a_full_manifest_waits_for_a_base :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	write(t, &f, 4)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4]")
	s := &f.shipper
	stop_reading(s)
	entries := &s.manifest.sections[0].entries
	resize(entries, 1)
	for position in u64(1) ..= LOGS_MAX {
		append(entries, Entry{kind = .Log, first = position, last = position, size = 1})
	}
	s.next = LOGS_MAX + 1
	f.log.next.position = s.next
	write(t, &f, 1)
	drain(t, &f)
	testing.expect(t, s.gap)
	testing.expect_value(t, s.next, LOGS_MAX + 1)
	put_base(t, &f, 2, LOGS_MAX + 2)
	write(t, &f, 1)
	drain(t, &f)
	expect_target(t, &f, "[1 open @5000 5000-5000]")
	expect_restore(t, &f, 1, 5000, 5001)
}

@(test)
a_new_epoch_follows_the_one_that_ended :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	write(t, &f, 3)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	drain(t, &f)
	write(t, &f, 3)
	restart(t, &f, 2)
	write(t, &f, 4)
	drain(t, &f)
	expect_target(t, &f, "[1 ended @1 1-4 5-6]")
	put_base(t, &f, 2, 3)
	drain(t, &f)
	expect_target(t, &f, "[1 ended @1 1-4 5-6][2 open @3 3-4]")
	expect_restore(t, &f, 1, 1, 7)
	expect_restore(t, &f, 2, 3, 5)
	expect_no_restore(t, &f, 2, 2, .Stale)
	restart(t, &f, 3)
	restart(t, &f, 4)
	put_base(t, &f, 3, 1)
	drain(t, &f)
	expect_target(t, &f, "[1 ended @1 1-4 5-6][2 lost @3 3-4][4 open @1]")
	expect_restore(t, &f, 4, 1, 1)
}

@(test)
a_covered_forget_leaves_nothing_older :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f, SEGMENTS, scope_bytes(t, 0)) {
		return
	}
	defer fixture_close(&f)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	put_base(t, &f, 1, 1)
	write(t, &f, 2)
	expect_ok(t, changelog.set_scope(&f.log, scope_bytes(t, 1)))
	write(t, &f, 2)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-2 3-4:1]")
	put_base(t, &f, 2, 4)
	drain(t, &f)
	expect_target(t, &f, "[1 open 3-4:1 @4:1]")
	expect_restore(t, &f, 1, 4, 5)
	restart(t, &f, 2, scope_bytes(t, 1))
	put_base(t, &f, 3, 1)
	write(t, &f, 1)
	drain(t, &f)
	expect_target(t, &f, "[1 ended 3-4:1 @4:1][2 open @1:1 1-1:1]")
	expect_ok(t, changelog.set_scope(&f.log, scope_bytes(t, 2)))
	write(t, &f, 1)
	drain(t, &f)
	put_base(t, &f, 4, 3)
	drain(t, &f)
	expect_target(t, &f, "[2 open @3:2]")
}

@(test)
forgets_of_an_epoch_that_counts_from_less_still_reach_the_older_one :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f, SEGMENTS, scope_bytes(t, 2)) {
		return
	}
	defer fixture_close(&f)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	put_base(t, &f, 1, 1)
	write(t, &f, 2)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1:2 1-2:2]")
	restart(t, &f, 2, scope_bytes(t, 1))
	write(t, &f, 1)
	expect_ok(t, changelog.set_scope(&f.log, scope_bytes(t, 2)))
	write(t, &f, 1)
	put_base(t, &f, 2, 2)
	drain(t, &f)
	expect_target(t, &f, "[2 open @2:2 2-2:2]")
}

@(test)
a_snapshot_is_listed_once_it_is_whole_and_the_log_reaches_it :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	put_base(t, &f, 1, 1, damaged = true)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	drain(t, &f)
	expect_target(t, &f, "")
	put_base(t, &f, 2, 1)
	drain(t, &f)
	write(t, &f, 6)
	put_base(t, &f, 3, 5)
	f.shipper.options.snapshot_after_bytes = -1
	f.shipper.options.step = 0
	for _ in 0 ..< 20 {
		_, status := shipper_step(&f.shipper)
		expect_ok(t, status)
	}
	testing.expect_value(t, shape(f.shipper.manifest), "[1 open @1]")
	testing.expect(t, f.shipper.copy.writer.open)
	f.shipper.options.step = time.Minute
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 @5 5-6]")
}

@(test)
a_target_is_private_and_has_one_shipper :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	drain(t, &f)
	other: changelog.Directory
	expect_ok(t, changelog.directory_open(&other, place(&f, "target")))
	testing.expect_value(t, changelog.directory_claim(&other, LOCK_NAME), changelog.Status.Claimed)
	changelog.directory_close(&other)
	stop(&f)
	object := strings.clone_to_cstring(file_of(&f, {.Snapshot, {epoch_of(1), 1}}), context.temp_allocator)
	testing.expect_value(t, linux.chmod(object, {.IRUSR, .IWUSR, .IRGRP}), linux.Errno.NONE)
	testing.expect_value(t, start(t, &f), changelog.Status.Invalid)
	stop(&f)
	target := strings.clone_to_cstring(place(&f, "target"), context.temp_allocator)
	testing.expect_value(t, linux.chmod(target, {.IRUSR, .IWUSR, .IXUSR, .IXGRP}), linux.Errno.NONE)
	testing.expect_value(t, changelog.directory_open(&other, place(&f, "target")), changelog.Status.Invalid)
}

@(test)
a_feed_follows_a_growing_copy :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	write(t, &f, 6)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	drain(t, &f)
	feed := Feed{target = &f.shipper.target}
	defer feed_close(&feed)
	feed_seek(&feed, {epoch_of(1), 3})
	expect_feed(t, &feed, 7, .End)
	for count in ([4]int{1, 1, 2, 9}) {
		write(t, &f, count)
		drain(t, &f)
		expect_feed(t, &feed, f.log.next.position, .End)
	}
	for position in ([3]u64{1, 8, 100}) {
		feed_seek(&feed, {epoch_of(1), position})
		expect_feed(t, &feed, max(position, f.log.next.position), .End)
	}
	feed_seek(&feed, {epoch_of(2), 1})
	expect_feed(t, &feed, 1, .Wrong_Epoch)
	write(t, &f, 2)
	restart(t, &f, 2)
	put_base(t, &f, 2, 1)
	write(t, &f, 5)
	drain(t, &f)
	expect_feed(t, &feed, 6, .End)
	feed_seek(&feed, {epoch_of(1), 4})
	expect_feed(t, &feed, 22, .Ended)
}

@(test)
a_feed_names_a_damaged_object_and_goes_on_after_its_repair :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	write(t, &f, 10)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	drain(t, &f)
	stop(&f)
	target: Target
	expect_ok(t, changelog.directory_open(&target.directory, place(&f, "target")))
	defer changelog.directory_close(&target.directory)
	feed := Feed{target = &target}
	defer feed_close(&feed)
	feed_seek(&feed, {epoch_of(1), 1})
	damaged := Object{.Log, {epoch_of(1), 5}}
	damage(t, &f, .Log, 5)
	expect_feed(t, &feed, 5, .Corrupt)
	testing.expect_value(t, feed.fault, damaged)
	testing.expect(t, os.write_entire_file(file_of(&f, damaged), "short") == nil)
	expect_feed(t, &feed, 5, .Corrupt)
	damage(t, &f, .Log, 5, gone = true)
	expect_feed(t, &feed, 5, .Missing)
	testing.expect_value(t, feed.fault, damaged)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	expect_feed(t, &feed, 11, .End)
}

@(test)
a_feed_needs_only_what_it_has_not_read :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	write(t, &f, 10)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	drain(t, &f)
	feeds: [3]Feed
	defer for &feed in feeds {
		feed_close(&feed)
	}
	from := [3]u64{2, 2, 5}
	for &feed, i in feeds {
		feed.target = &f.shipper.target
		feed_seek(&feed, {epoch_of(1), from[i]})
	}
	record, status := feed_next(&feeds[0])
	expect_ok(t, status)
	testing.expect_value(t, record.cursor.position, 2)
	put_base(t, &f, 2, 7)
	f.shipper.options.snapshot_after_bytes = 100
	f.shipper.options.retain_bytes = 1
	drain(t, &f)
	write(t, &f, 1)
	drain(t, &f)
	expect_target(t, &f, "[1 open 5-8 @7 9-10 11-11]")
	expect_feed(t, &feeds[0], 12, .End)
	expect_feed(t, &feeds[1], 2, .Stale)
	expect_feed(t, &feeds[2], 12, .End)
}

@(test)
a_sealed_copy_serves_what_a_plain_one_does :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	key := key_of(1)
	f.key = &key
	write(t, &f, 10)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-8 9-10]")
	feeds: [2]Feed
	defer for &feed in feeds {
		feed_close(&feed)
	}
	for &feed in feeds {
		feed.target = &f.shipper.target
		feed_seek(&feed, {epoch_of(1), 2})
		expect_feed(t, &feed, 11, .End)
	}
	for _ in 0 ..< 2 {
		write(t, &f, 1)
		drain(t, &f)
		expect_feed(t, &feeds[0], f.log.next.position, .End)
	}
	expect_target(t, &f, "[1 open @1 1-4 5-8 9-12]")
	expect_sealed(t, &f)
	for position in u64(1) ..= 13 {
		expect_restore(t, &f, 1, 1, position)
	}
	stop(&f)
	grown := file_of(&f, {.Log, {epoch_of(1), 9}})
	before, _ := os.read_entire_file(grown, context.temp_allocator)
	damage(t, &f, .Log, 5)
	damage(t, &f, .Log, 9, gone = true)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	after, _ := os.read_entire_file(grown, context.temp_allocator)
	if testing.expect(t, min(len(before), len(after)) > seal.HEADER_SIZE) {
		testing.expect(t, string(before[:seal.HEADER_SIZE]) != string(after[:seal.HEADER_SIZE]))
	}
	expect_target(t, &f, "[1 open @1 1-4 5-8 9-12]")
	expect_feed(t, &feeds[1], 13, .End)
	write(t, &f, 1)
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-4 5-8 9-12 13-13]")
	expect_sealed(t, &f)
	for &feed in feeds {
		expect_feed(t, &feed, 14, .End)
	}
	expect_restore(t, &f, 1, 1, 14)
}

@(test)
records_cross_the_segments_of_a_sealed_log :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f, {1 << 20, 1 << 24}) {
		return
	}
	defer fixture_close(&f)
	key := key_of(1)
	f.key = &key
	put_base(t, &f, 1, 1, padding = PIECE_BYTES + 100_000)
	expect_ok(t, start(t, &f))
	defer stop(&f)
	bytes := make([]u8, 6 * seal.SEGMENT_MAX)
	defer delete(bytes)
	for &byte, i in bytes {
		byte = u8(i ~ i >> 8)
	}
	sizes := [?]int{1, seal.SEGMENT_MAX - 100, 3, seal.SEGMENT_MAX, 5 * seal.SEGMENT_MAX + 1, 2}
	for round in 0 ..< 3 {
		for size in sizes {
			expect_ok(t, changelog.append_record(&f.log, 0, bytes[round:][:size]))
			if round > 0 {
				drain(t, &f)
			}
		}
	}
	feed := Feed{target = &f.shipper.target}
	defer feed_close(&feed)
	feed_seek(&feed, {epoch_of(1), 1})
	for round in 0 ..< 3 {
		for size in sizes {
			record, status := feed_next(&feed)
			expect_ok(t, status)
			testing.expect(t, string(record.payload) == string(bytes[round:][:size]))
		}
	}
	expect_feed(t, &feed, f.log.next.position, .End)
	section := &f.shipper.manifest.sections[0]
	testing.expect(t, len(section.entries) > 2)
	for entry in section.entries {
		expect_ok(t, entry_check(&f.shipper.target, section, entry))
	}
	expect_restore(t, &f, 1, 1, 1)
}

@(test)
a_copy_is_sealed_with_one_key_or_plain :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	key, other := key_of(1), key_of(2)
	f.key = &key
	write(t, &f, 2)
	put_base(t, &f, 1, 1)
	expect_ok(t, start(t, &f))
	drain(t, &f)
	expect_target(t, &f, "[1 open @1 1-2]")
	stop(&f)
	refusals := [2]string{"is sealed; name its key file with --seal-key-file", "is sealed with another key"}
	for wrong, i in ([2]^seal.Key{nil, &other}) {
		f.key = wrong
		testing.expect_value(t, start(t, &f), changelog.Status.Invalid)
		testing.expect_value(t, f.shipper.target.refusal, refusals[i])
		stop(&f)
	}
	f.key = &key
	name := place(&f, "target/eski-ship-manifest")
	whole, _ := os.read_entire_file(name, context.temp_allocator)
	for at in ([4]int{8, 9, 30, len(whole) - 1}) {
		whole[at] ~= 1
		testing.expect(t, os.write_entire_file(name, whole) == nil)
		testing.expect_value(t, start(t, &f), changelog.Status.Corrupt)
		testing.expect_value(t, f.shipper.target.refusal, "")
		stop(&f)
		whole[at] ~= 1
	}
	testing.expect(t, os.write_entire_file(name, whole) == nil)
	expect_ok(t, start(t, &f))
	expect_target(t, &f, "[1 open @1 1-2]")
	stop(&f)
	plain: Fixture
	if !fixture_open(t, &plain) {
		return
	}
	defer fixture_close(&plain)
	expect_ok(t, start(t, &plain))
	stop(&plain)
	plain.key = &key
	testing.expect_value(t, start(t, &plain), changelog.Status.Invalid)
	testing.expect_value(t, plain.shipper.target.refusal, "is not sealed, so it takes no --seal-key-file")
	stop(&plain)
}
