package ship

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:testing"
import "core:thread"
import "../../../src/changelog"

@(private = "file")
ONES :: "1111111111111111111111111111111111111111111111111111111111111111"

@(private = "file")
TWOS :: "2222222222222222222222222222222222222222222222222222222222222222"

@(private = "file")
SAMPLE :: "eski-ship 1\n" +
	"epoch 01000000000000000000000000000009 version 1 flags 0 state ended\n" +
	"snapshot 1 size 500 sha256 " + ONES + " forget 0\n" +
	"log 1 40 size 9000 sha256 " + TWOS + " forget 0\n" +
	"epoch 02000000000000000000000000000009 version 2 flags 3 state open\n" +
	"log 3 20 size 7000 sha256 " + ONES + " forget 0\n" +
	"snapshot 9 size 501 sha256 " + TWOS + " forget 0\n" +
	"log 21 30 size 6000 sha256 " + ONES + " forget 4\n"

@(private = "file")
SAMPLE_END :: "end b5ccc326ad8f2f62a2c87ec0ddb9ebf153ebc74c87cbe297438ab0931c290fd1\n"

@(private = "file")
summed :: proc(body: string) -> string {
	return fmt.tprintf("%send %s\n", body, digest_text(transmute([]u8)body))
}

@(private = "file")
status_of :: proc(text: string) -> changelog.Status {
	m: Manifest
	defer manifest_destroy(&m)
	return manifest_parse(transmute([]u8)text, &m)
}

@(private = "file")
epoch_of :: proc(number: u8) -> changelog.Epoch {
	return {0 = number, 15 = 9}
}

@(private = "file")
section_of :: proc(m: ^Manifest, number: u8, state: State, entries: ..Entry) {
	section := Section{info = {epoch_of(number), .Scoped, changelog.SCOPE_OWNERS}, state = state}
	append(&section.entries, ..entries)
	append(&m.sections, section)
}

@(private = "file")
log_entry :: proc(first, last: u64, size: i64 = 100, forget: u64 = 0) -> Entry {
	return {kind = .Log, first = first, last = last, size = size, forget = forget}
}

@(private = "file")
snapshot_entry :: proc(first: u64, size: i64 = 100, forget: u64 = 0) -> Entry {
	return {kind = .Snapshot, first = first, size = size, forget = forget}
}

@(private = "file")
expect_entries :: proc(t: ^testing.T, section: Section, want: ..Entry, loc := #caller_location) {
	if testing.expect_value(t, len(section.entries), len(want), loc) {
		for entry, i in want {
			testing.expect_value(t, section.entries[i], entry, loc)
		}
	}
}

@(test)
a_manifest_has_one_form :: proc(t: ^testing.T) {
	m: Manifest
	defer manifest_destroy(&m)
	whole := string(SAMPLE + SAMPLE_END)
	testing.expect_value(t, summed(SAMPLE), whole)
	testing.expect_value(t, manifest_parse(transmute([]u8)whole, &m), changelog.Status.Ok)
	testing.expect_value(t, len(m.sections), 2)
	testing.expect_value(t, m.sections[0].info, changelog.Epoch_Info{epoch_of(1), .Plain, 0})
	testing.expect_value(t, m.sections[1].info, changelog.Epoch_Info{epoch_of(2), .Scoped, 3})
	testing.expect_value(t, m.sections[0].state, State.Ended)
	testing.expect_value(t, m.sections[1].state, State.Open)
	ones, twos: Digest
	ones = 0x11
	twos = 0x22
	expect_entries(t, m.sections[0], {.Snapshot, 1, 0, 500, ones, 0}, {.Log, 1, 40, 9000, twos, 0})
	expect_entries(t, m.sections[1], {.Log, 3, 20, 7000, ones, 0}, {.Snapshot, 9, 0, 501, twos, 0}, {.Log, 21, 30, 6000, ones, 4})
	testing.expect_value(t, status_of(summed("eski-ship 1\n")), changelog.Status.Ok)
}

@(test)
a_manifest_refuses_hostile_input :: proc(t: ^testing.T) {
	Change :: struct {
		old, new: string,
	}
	changes := []Change {
		{"eski-ship 1\n", ""},
		{"eski-ship 1\n", "eski-ship 1\neski-ship 1\n"},
		{"log 3 20", "log  3 20"},
		{"log 3 20", "log 03 20"},
		{"log 3 20", "log +3 20"},
		{"log 3 20", "log 1_0 20"},
		{"log 3 20", "log 18446744073709551619 20"},
		{"log 3 20", "log 20"},
		{"log 3 20", "log 3 20 20"},
		{"log 3 20", "log 0 20"},
		{"log 3 20", "logs 3 20"},
		{"\nlog 3 20", "\r\nlog 3 20"},
		{"\nlog 3 20", "\n\nlog 3 20"},
		{"\nlog 3 20", "\nnote\nlog 3 20"},
		{"size 500", "size 0"},
		{"size 500", "size -1"},
		{"size 500", "size 2199023255553"},
		{"size 500", "bytes 500"},
		{"02000000", "0A000000"},
		{"02000000", "0200000"},
		{"02000000", "01000000"},
		{"epoch 02000000000000000000000000000009", "epoch 00000000000000000000000000000000"},
		{"version 2 flags 3", "version 2 flags 0"},
		{"version 2 flags 3", "version 2 flags 4"},
		{"version 2 flags 3", "version 1 flags 3"},
		{"version 2 flags 3", "version 3 flags 3"},
		{"version 2 flags 3", "version 258 flags 3"},
		{"version 1 flags 0", "version 1 flags 1"},
		{"state ended", "state open"},
		{"state ended", "state closed"},
		{"log 21 30", "log 20 30"},
		{"log 21 30", "log 22 30"},
		{"log 21 30", "log 21 20"},
		{"log 21 30", "log 21 18446744073709551615"},
		{"log 1 40", "log 2 40"},
		{"snapshot 9", "snapshot 21"},
		{"snapshot 9", "snapshot 3"},
		{"snapshot 9", "snapshot 2"},
		{"snapshot 1 ", "snapshot 0 "},
		{"snapshot 1 ", "snapshot 18446744073709551615 "},
		{TWOS + " forget 0\nlog 21", TWOS + " forget 1\nlog 21"},
		{ONES + " forget 0\nsnapshot 9", ONES + " forget 1\nsnapshot 9"},
		{TWOS + " forget 0\nepoch 02", TWOS + " forget 1\nepoch 02"},
		{"forget 4", "forget 4 4"},
		{"forget 4", "forget"},
		{"forget 4\n", "forget 4"},
	}
	for change in changes {
		testing.expect(t, strings.contains(SAMPLE, change.old), change.old)
		body, _ := strings.replace(SAMPLE, change.old, change.new, 1, context.temp_allocator)
		testing.expect(t, status_of(summed(body)) == .Corrupt, change.new)
	}
	later, _ := strings.replace(SAMPLE, "eski-ship 1", "eski-ship 2", 1, context.temp_allocator)
	testing.expect_value(t, status_of(summed(later)), changelog.Status.Unsupported)
	bare, _ := strings.replace(SAMPLE, "state open\n", "state open\nend\n", 1, context.temp_allocator)
	testing.expect_value(t, status_of(summed(bare)), changelog.Status.Corrupt)
	whole := summed(SAMPLE)
	testing.expect_value(t, status_of(fmt.tprintf("%s\n", whole)), changelog.Status.Corrupt)
	testing.expect_value(t, status_of(SAMPLE), changelog.Status.Corrupt)
	damaged := transmute([]u8)strings.clone(whole, context.temp_allocator)
	for i in 0 ..< len(whole) {
		testing.expect(t, status_of(whole[:i]) != .Ok)
		damaged[i] ~= 1
		testing.expect(t, status_of(string(damaged)) != .Ok)
		damaged[i] ~= 1
	}
}

@(test)
a_manifest_has_bounds :: proc(t: ^testing.T) {
	m: Manifest
	defer manifest_destroy(&m)
	section_of(&m, 1, .Open, snapshot_entry(1))
	for i in 1 ..< u64(ENTRIES_MAX) {
		append(&m.sections[0].entries, log_entry(i, i))
	}
	testing.expect(t, manifest_valid(m))
	text := strings.builder_make()
	defer strings.builder_destroy(&text)
	manifest_encode(m, &text)
	testing.expect(t, len(text.buf) <= MANIFEST_MAX)
	testing.expect_value(t, status_of(strings.to_string(text)), changelog.Status.Ok)
	append(&m.sections[0].entries, log_entry(ENTRIES_MAX, ENTRIES_MAX))
	testing.expect(t, !manifest_valid(m))
	many: Manifest
	defer manifest_destroy(&many)
	for i in 0 ..= EPOCHS_MAX {
		if i == EPOCHS_MAX {
			testing.expect(t, manifest_valid(many))
		}
		section_of(&many, 1, .Ended, snapshot_entry(1))
		many.sections[i].info.epoch[1] = u8(i)
		many.sections[i].info.epoch[2] = u8(i >> 8)
	}
	testing.expect(t, !manifest_valid(many))
	testing.expect(t, manifest_retain(&many, max(i64)))
	testing.expect_value(t, len(many.sections), EPOCHS_MAX)
	testing.expect(t, manifest_valid(many))
}

@(test)
ranges_follow_runs_and_gaps :: proc(t: ^testing.T) {
	m: Manifest
	defer manifest_destroy(&m)
	section_of(&m, 1, .Ended, snapshot_entry(1), log_entry(1, 10), snapshot_entry(20), log_entry(20, 30), snapshot_entry(25), snapshot_entry(31), log_entry(31, 40))
	section_of(&m, 2, .Lost, snapshot_entry(7))
	section_of(&m, 3, .Open, log_entry(3, 20), snapshot_entry(9), log_entry(21, 30), log_entry(50, 60), snapshot_entry(60))
	testing.expect(t, manifest_valid(m))
	ranges: [dynamic]Range
	defer delete(ranges)
	manifest_ranges(m, &ranges)
	want := []Range{{epoch_of(1), 1, 11}, {epoch_of(1), 20, 41}, {epoch_of(2), 7, 7}, {epoch_of(3), 9, 31}, {epoch_of(3), 60, 61}}
	if testing.expect_value(t, len(ranges), len(want)) {
		for range, i in want {
			testing.expect_value(t, ranges[i], range)
		}
	}
}

@(test)
a_forget_removes_everything_older :: proc(t: ^testing.T) {
	m: Manifest
	defer manifest_destroy(&m)
	section_of(&m, 1, .Ended, snapshot_entry(1), log_entry(1, 10))
	section_of(&m, 2, .Open, snapshot_entry(5), log_entry(5, 9), log_entry(10, 12, forget = 1), log_entry(13, 15, forget = 1), log_entry(16, 20, forget = 2))
	testing.expect(t, manifest_valid(m))
	testing.expect(t, !manifest_forget(&m, 0))
	entry_add(&m.sections[1], snapshot_entry(14, forget = 1))
	testing.expect(t, !manifest_valid(m))
	testing.expect(t, manifest_forget(&m, 1))
	testing.expect(t, manifest_valid(m))
	if testing.expect_value(t, len(m.sections), 1) {
		testing.expect_value(t, m.sections[0].info.epoch, epoch_of(2))
		expect_entries(t, m.sections[0], log_entry(13, 15, forget = 1), snapshot_entry(14, forget = 1), log_entry(16, 20, forget = 2))
	}
	manifest_lower(&m, 1)
	expect_entries(t, m.sections[0], log_entry(13, 15, forget = 1), snapshot_entry(14, forget = 1), log_entry(16, 20, forget = 1))
}

@(test)
retention_keeps_the_newest_snapshot :: proc(t: ^testing.T) {
	m: Manifest
	defer manifest_destroy(&m)
	section_of(&m, 1, .Ended, snapshot_entry(1), log_entry(1, 9))
	section_of(&m, 2, .Open, snapshot_entry(1), log_entry(1, 10), snapshot_entry(5), log_entry(11, 20), snapshot_entry(21), log_entry(21, 30, 1000))
	testing.expect(t, !manifest_retain(&m, 1700))
	testing.expect_value(t, len(m.sections), 2)
	testing.expect(t, manifest_retain(&m, 1699))
	testing.expect_value(t, len(m.sections), 1)
	testing.expect(t, manifest_retain(&m, 1499))
	expect_entries(t, m.sections[0], log_entry(1, 10), snapshot_entry(5), log_entry(11, 20), snapshot_entry(21), log_entry(21, 30, 1000))
	testing.expect(t, manifest_valid(m))
	testing.expect(t, manifest_retain(&m, 1))
	expect_entries(t, m.sections[0], snapshot_entry(21), log_entry(21, 30, 1000))
	testing.expect(t, manifest_valid(m))
	testing.expect(t, !manifest_retain(&m, 1))
}

@(private = "file")
Replaced :: struct {
	fd: linux.Fd,
	stop: bool,
	failed: bool,
}

@(private = "file")
replace_manifest :: proc(r: ^Replaced) {
	for !sync.atomic_load(&r.stop) {
		fd, err := linux.openat(r.fd, "next", {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
		if err == .NONE {
			_, err = linux.write(fd, transmute([]u8)string("manifest"))
			linux.close(fd)
		}
		if err != .NONE || linux.renameat(r.fd, "next", r.fd, MANIFEST_NAME) != .NONE {
			sync.atomic_store(&r.failed, true)
			return
		}
	}
}

@(test)
a_manifest_that_is_replaced_is_opened_again :: proc(t: ^testing.T) {
	root, made := os.make_directory_temp("", "eski-ship-*", context.allocator)
	if !testing.expect_value(t, made, nil) {
		return
	}
	defer delete(root)
	defer os.remove_all(root)
	r: Replaced
	err: linux.Errno
	r.fd, err = linux.open(strings.clone_to_cstring(root, context.temp_allocator), {.DIRECTORY, .CLOEXEC})
	if !testing.expect_value(t, err, linux.Errno.NONE) {
		return
	}
	defer linux.close(r.fd)
	writer := thread.create_and_start_with_poly_data(&r, replace_manifest)
	defer thread.destroy(writer)
	defer sync.atomic_store(&r.stop, true)
	opened := 0
	for opened < 20_000 && !sync.atomic_load(&r.failed) {
		fd, size, status := open_file(r.fd, MANIFEST_NAME)
		if opened == 0 && status == .Missing {
			continue
		}
		if !testing.expect_value(t, status, changelog.Status.Ok) {
			break
		}
		linux.close(fd)
		if !testing.expect_value(t, size, 8) {
			break
		}
		opened += 1
	}
	testing.expect(t, !sync.atomic_load(&r.failed))
}
