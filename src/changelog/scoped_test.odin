package changelog

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/linux"
import "core:testing"

@(private = "file")
Fixture :: struct {
	path: string,
	directory: Directory,
	disk: Disk,
}

@(private = "file")
fixture_open :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	path, err := os.make_directory_temp("", "eski-changelog-*", context.allocator)
	if !testing.expect_value(t, err, nil) {
		return false
	}
	f.path = path
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	ready := testing.expect_value(t, linux.chmod(cpath, {.IRUSR, .IWUSR, .IXUSR}), linux.Errno.NONE) &&
	         testing.expect_value(t, directory_open(&f.directory, path), Status.Ok)
	if !ready {
		os.remove_all(path)
		delete(path)
		return false
	}
	f.disk = directory_disk(&f.directory)
	return true
}

@(private = "file")
fixture_close :: proc(f: ^Fixture) {
	directory_close(&f.directory)
	os.remove_all(f.path)
	delete(f.path)
}

@(private = "file")
contents :: proc(t: ^testing.T, disk: Disk, name: File_Name) -> []u8 {
	file, opened := disk.open(disk.state, name, .Read)
	if !testing.expect_value(t, opened, Status.Ok) {
		return nil
	}
	defer disk.close(disk.state, file)
	size, sized := disk.size(disk.state, file)
	testing.expect_value(t, sized, Status.Ok)
	data := make([]u8, size, context.temp_allocator)
	testing.expect_value(t, read_full(disk, file, 0, data), Status.Ok)
	return data
}

@(private = "file")
overwrite :: proc(t: ^testing.T, disk: Disk, name: File_Name, data: []u8) {
	testing.expect_value(t, replace_file(disk, name, data), Status.Ok)
}

@(private = "file")
plain_crc :: proc(data: []u8) -> u32 {
	crc := max(u32)
	for byte in data {
		crc ~= u32(byte)
		for _ in 0 ..< 8 {
			crc = (crc >> 1) ~ (0x82f63b78 if crc & 1 == 1 else 0)
		}
	}
	return ~crc
}

@(private = "file")
put :: proc(out: ^[dynamic]u8, value: u64, size: int) {
	for i in 0 ..< size {
		append(out, u8(value >> uint(8 * i)))
	}
}

@(private = "file")
seal_from :: proc(out: ^[dynamic]u8, start: int) {
	put(out, u64(plain_crc(out[start:])), 4)
}

@(private = "file")
put_frame :: proc(out: ^[dynamic]u8, position: u64, db: i32, payload: string) {
	start := len(out^)
	append(out, "CLF1")
	put(out, u64(len(payload)), 4)
	put(out, position, 8)
	put(out, u64(u32(db)), 4)
	put(out, u64(plain_crc(transmute([]u8)payload)), 4)
	seal_from(out, start)
	append(out, payload)
}

@(private = "file")
put_scope :: proc(out: ^[dynamic]u8, flags: u8, forget: u64, lists: [][]string) {
	append(out, 1, flags, 0, 0)
	put(out, forget, 8)
	for names in lists {
		put(out, u64(len(names)), 2)
	}
	put(out, 0, 2)
	for names in lists {
		for name in names {
			append(out, u8(len(name)))
			append(out, name)
		}
	}
}

@(private = "file")
scope_bytes :: proc(flags: u8, forget: u64, lists: ..[]string) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	put_scope(&out, flags, forget, lists)
	return out[:]
}

@(private = "file")
SAMPLE :: Epoch{0 = 7, 15 = 9}

@(private = "file")
WIDE :: Limits{1 << 20, 1 << 24}

@(private = "file")
text :: proc(index: int) -> []u8 {
	return transmute([]u8)fmt.tprintf("payload %d", index)
}

@(test)
version_one_files_are_byte_identical :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	log: Log
	defer close(&log)
	testing.expect_value(t, begin(&log, f.disk, SAMPLE, {128, 1 << 20}), Status.Ok)
	for payload, i in ([]string{"first 08", "second 8", "third 08"}) {
		testing.expect_value(t, append_record(&log, i32(i) - 1, transmute([]u8)payload), Status.Ok)
	}
	epoch := SAMPLE
	want := make([dynamic]u8, context.temp_allocator)
	append(&want, "ESKICE01")
	append(&want, ..epoch[:])
	seal_from(&want, 0)
	testing.expect(t, slice.equal(contents(t, f.disk, {kind = .Epoch}), want[:]))
	clear(&want)
	append(&want, "ESKICS01")
	append(&want, ..epoch[:])
	put(&want, 1, 8)
	seal_from(&want, 0)
	put_frame(&want, 1, -1, "first 08")
	put_frame(&want, 2, 0, "second 8")
	testing.expect(t, slice.equal(contents(t, f.disk, {.Segment, {epoch, 1}}), want[:]))
	clear(&want)
	append(&want, "ESKICS01")
	append(&want, ..epoch[:])
	put(&want, 3, 8)
	seal_from(&want, 0)
	put_frame(&want, 3, 1, "third 08")
	testing.expect(t, slice.equal(contents(t, f.disk, {.Segment, {epoch, 3}}), want[:]))
	scope: [dynamic]u8
	defer delete(scope)
	info, status := read_scope(f.disk, {epoch, 2}, &scope)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, info, Epoch_Info{epoch, .Plain, 0})
	testing.expect_value(t, len(scope), 0)
	testing.expect_value(t, set_scope(&log, scope_bytes(SCOPE_LABELLED, 0, {"U", "S"}, {}, {})), Status.Invalid)
}

@(test)
version_two_files_are_byte_identical :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	before := scope_bytes(SCOPE_LABELLED | SCOPE_OWNERS, 4, {"U", "TOP SECRET"}, {"A-1", "B_2"}, {"WEB"})
	after := scope_bytes(SCOPE_LABELLED | SCOPE_OWNERS, 5, {"U", "TOP SECRET"}, {"A-1", "B_2"}, {"WEB"})
	encoded: [dynamic]u8
	defer delete(encoded)
	levels := []string{"U", "TOP SECRET"}
	compartments := []string{"A-1", "B_2"}
	trusts := []string{"WEB"}
	made := Scope{SCOPE_LABELLED | SCOPE_OWNERS, 4, {.Levels = levels, .Compartments = compartments, .Trusts = trusts}}
	testing.expect_value(t, scope_encode(made, &encoded), Status.Ok)
	testing.expect(t, slice.equal(encoded[:], before))
	log: Log
	defer close(&log)
	testing.expect_value(t, begin_scoped(&log, f.disk, SAMPLE, WIDE, before), Status.Ok)
	testing.expect_value(t, append_record(&log, -1, text(1)), Status.Ok)
	testing.expect_value(t, set_scope(&log, after), Status.Ok)
	testing.expect_value(t, append_record(&log, 3, text(2)), Status.Ok)
	epoch := SAMPLE
	want := make([dynamic]u8, context.temp_allocator)
	append(&want, "ESKICE02")
	append(&want, ..epoch[:])
	append(&want, 3, 0, 0, 0)
	seal_from(&want, 0)
	testing.expect_value(t, len(want), 32)
	testing.expect(t, slice.equal(contents(t, f.disk, {kind = .Epoch}), want[:]))
	for scope, i in ([][]u8{before, after}) {
		clear(&want)
		append(&want, "ESKICS02")
		append(&want, ..epoch[:])
		put(&want, u64(i + 1), 8)
		put(&want, u64(len(scope)), 4)
		seal_from(&want, 0)
		append(&want, ..scope)
		seal_from(&want, 40)
		put_frame(&want, u64(i + 1), -1 if i == 0 else 3, string(text(i + 1)))
		testing.expect(t, slice.equal(contents(t, f.disk, {.Segment, {epoch, u64(i + 1)}}), want[:]))
	}
}

@(private = "file")
expect_records :: proc(t: ^testing.T, disk: Disk, epoch: Epoch, from, through: u64, scopes: [][]u8, tail: Status = .End) {
	reader: Reader
	defer reader_close(&reader)
	buffer, again, scope: [dynamic]u8
	defer delete(buffer)
	defer delete(again)
	defer delete(scope)
	if !testing.expect_value(t, reader_open(&reader, disk, {epoch, from}), Status.Ok) {
		return
	}
	for position in from ..= through {
		record, status := reader_next(&reader, &buffer)
		testing.expect_value(t, status, Status.Ok)
		testing.expect_value(t, record.cursor, Cursor{epoch, position})
		testing.expect_value(t, record.db, i32(position))
		testing.expect_value(t, string(record.payload), string(text(int(position))))
		same, read_status := read(disk, {epoch, position}, &again)
		testing.expect_value(t, read_status, Status.Ok)
		testing.expect_value(t, same.db, record.db)
		testing.expect(t, slice.equal(same.payload, record.payload))
		if scopes != nil {
			_, scoped := read_scope(disk, {epoch, position}, &scope)
			testing.expect_value(t, scoped, Status.Ok)
			testing.expect(t, slice.equal(scope[:], scopes[position - 1]))
			testing.expect(t, slice.equal(reader.scope[:], scopes[position - 1]))
		}
	}
	_, status := reader_next(&reader, &buffer)
	testing.expect_value(t, status, tail)
	_, status = read(disk, {epoch, through + 1}, &again)
	testing.expect_value(t, status, tail)
	_, status = read(disk, {epoch, through + 2}, &again)
	testing.expect_value(t, status, Status.Ahead if tail == .End || tail == .Ended else tail)
}

@(test)
scoped_epoch_round_trip :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	old := scope_bytes(SCOPE_LABELLED | SCOPE_OWNERS, 0, {"U", "S"}, {"A"}, {})
	renamed := scope_bytes(SCOPE_LABELLED | SCOPE_OWNERS, 0, {"U", "SECRET"}, {"A"}, {})
	forgot := scope_bytes(SCOPE_LABELLED | SCOPE_OWNERS, 1, {"U", "SECRET"}, {"A"}, {})
	log: Log
	defer close(&log)
	testing.expect_value(t, begin_scoped(&log, f.disk, SAMPLE, {160, 1 << 20}, old), Status.Ok)
	scopes := [][]u8{old, old, old, renamed, forgot, forgot}
	for scope, i in scopes {
		testing.expect_value(t, set_scope(&log, scope), Status.Ok)
		testing.expect_value(t, append_record(&log, i32(i + 1), text(i + 1)), Status.Ok)
	}
	expect_records(t, f.disk, SAMPLE, 1, 6, scopes)
	info, described := describe(f.disk)
	testing.expect_value(t, described, Status.Ok)
	testing.expect_value(t, info, Epoch_Info{SAMPLE, .Scoped, SCOPE_LABELLED | SCOPE_OWNERS})
	bytes := log.bytes
	close(&log)
	testing.expect_value(t, recover(&log, f.disk, {160, 1 << 20}), Status.Ok)
	testing.expect_value(t, log.next, Cursor{SAMPLE, 7})
	testing.expect_value(t, log.bytes, bytes)
	testing.expect(t, slice.equal(log.scope[:], forgot))
	testing.expect_value(t, append_record(&log, 7, text(7)), Status.Ok)
	expect_records(t, f.disk, SAMPLE, 3, 7, {old, old, old, renamed, forgot, forgot, forgot})
	testing.expect_value(t, set_scope(&log, renamed), Status.Invalid)
	testing.expect_value(t, append_record(&log, 8, text(8)), Status.Offline)
}

@(test)
scope_record_refuses_hostile_input :: proc(t: ^testing.T) {
	Change :: struct {
		at: int,
		value: []u8,
		status: Status,
	}
	record := scope_bytes(SCOPE_LABELLED | SCOPE_OWNERS, 2, {"U", "S 1"}, {"A"}, {"WEB"})
	scope: Scope
	names: [dynamic]string
	defer delete(names)
	testing.expect_value(t, scope_decode(record, &scope, &names), Status.Ok)
	testing.expect_value(t, scope.forget, u64(2))
	testing.expect(t, slice.equal(scope.names[.Levels], []string{"U", "S 1"}))
	testing.expect(t, slice.equal(scope.names[.Compartments], []string{"A"}))
	testing.expect(t, slice.equal(scope.names[.Trusts], []string{"WEB"}))
	changes := []Change {
		{0, {2}, .Unsupported},
		{0, {0}, .Unsupported},
		{1, {0}, .Corrupt},
		{1, {4}, .Corrupt},
		{1, {SCOPE_OWNERS}, .Corrupt},
		{1, {SCOPE_LABELLED}, .Corrupt},
		{2, {1}, .Corrupt},
		{3, {1}, .Corrupt},
		{12, {0, 0}, .Corrupt},
		{12, {1, 0}, .Corrupt},
		{12, {3, 0}, .Corrupt},
		{12, {5, 0}, .Corrupt},
		{12, {1, 1}, .Corrupt},
		{14, {255, 255}, .Corrupt},
		{16, {1, 1}, .Corrupt},
		{18, {1}, .Corrupt},
		{20, {0}, .Corrupt},
		{20, {2}, .Corrupt},
		{20, {65}, .Corrupt},
		{20, {255}, .Corrupt},
		{21, {'u'}, .Corrupt},
		{21, {'-'}, .Corrupt},
		{21, {' '}, .Corrupt},
		{21, {','}, .Corrupt},
		{21, {0}, .Corrupt},
		{23, {' '}, .Corrupt},
		{25, {' '}, .Corrupt},
	}
	for change in changes {
		data := slice.clone(record, context.temp_allocator)
		copy(data[change.at:], change.value)
		testing.expectf(t, scope_decode(data, &scope, &names) == change.status, "a record with %v at byte %d is not %v", change.value, change.at, change.status)
	}
	for size in 0 ..< len(record) {
		testing.expect_value(t, scope_decode(record[:size], &scope, &names), Status.Corrupt)
	}
	longer := make([dynamic]u8, context.temp_allocator)
	append(&longer, ..record)
	append(&longer, 'A')
	testing.expect_value(t, scope_decode(longer[:], &scope, &names), Status.Corrupt)
	resize(&longer, SCOPE_MAX + 1)
	testing.expect_value(t, scope_decode(longer[:], &scope, &names), Status.Corrupt)
	many := make([]string, SCOPE_NAMES_MAX + 1, context.temp_allocator)
	for &name in many {
		name = "ABCDEFGHABCDEFGHABCDEFGHABCDEFGHABCDEFGHABCDEFGHABCDEFGHABCDEFGH"
	}
	out: [dynamic]u8
	defer delete(out)
	full := many[:SCOPE_NAMES_MAX]
	testing.expect_value(t, scope_encode({SCOPE_LABELLED, 0, {.Levels = full, .Compartments = full, .Trusts = full}}, &out), Status.Ok)
	testing.expect_value(t, len(out), 49_940)
	testing.expect_value(t, scope_decode(out[:], &scope, &names), Status.Ok)
	testing.expect_value(t, len(scope.names[.Trusts]), SCOPE_NAMES_MAX)
	testing.expect_value(t, scope_encode({SCOPE_LABELLED, 0, {.Levels = many, .Compartments = nil, .Trusts = nil}}, &out), Status.Invalid)
	testing.expect_value(t, scope_encode({SCOPE_LABELLED, 1, {.Levels = full, .Compartments = nil, .Trusts = nil}}, &out), Status.Invalid)
	testing.expect_value(t, scope_encode({SCOPE_OWNERS, 1, {.Levels = full[:1], .Compartments = nil, .Trusts = nil}}, &out), Status.Ok)
	testing.expect_value(t, scope_encode({SCOPE_OWNERS, 1, {.Levels = nil, .Compartments = nil, .Trusts = nil}}, &out), Status.Invalid)
}

@(test)
readers_refuse_files_of_another_version_or_mode :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	scope := scope_bytes(SCOPE_LABELLED, 0, {"U", "S"}, {}, {})
	log: Log
	defer close(&log)
	testing.expect_value(t, begin_scoped(&log, f.disk, SAMPLE, WIDE, scope), Status.Ok)
	testing.expect_value(t, append_record(&log, 1, text(1)), Status.Ok)
	close(&log)
	epoch_file := slice.clone(contents(t, f.disk, {kind = .Epoch}), context.temp_allocator)
	segment_file := slice.clone(contents(t, f.disk, {.Segment, {SAMPLE, 1}}), context.temp_allocator)
	buffer: [dynamic]u8
	defer delete(buffer)

	expect_status :: proc(t: ^testing.T, disk: Disk, buffer: ^[dynamic]u8, want: Status, what: string) {
		log: Log
		_, status := read(disk, {SAMPLE, 1}, buffer)
		testing.expectf(t, status == want, "%s: read answers %v", what, status)
		status = recover(&log, disk, WIDE)
		close(&log)
		testing.expectf(t, status == want, "%s: recover answers %v", what, status)
	}

	reseal :: proc(data: []u8, sum: int) {
		crc := plain_crc(data[:sum])
		for i in 0 ..< 4 {
			data[sum + i] = u8(crc >> uint(8 * i))
		}
	}

	expect_status(t, f.disk, &buffer, .Ok, "the written files")
	for digits in ([]string{"03", "00", "99"}) {
		changed := slice.clone(epoch_file, context.temp_allocator)
		copy(changed[6:8], digits)
		overwrite(t, f.disk, {kind = .Epoch}, changed)
		expect_status(t, f.disk, &buffer, .Unsupported, "an epoch of an unknown version")
		_, first_status := first(f.disk)
		testing.expect_value(t, first_status, Status.Unsupported)
	}
	for flags in ([]u8{0, SCOPE_OWNERS, 4}) {
		changed := slice.clone(epoch_file, context.temp_allocator)
		changed[24] = flags
		reseal(changed, 28)
		overwrite(t, f.disk, {kind = .Epoch}, changed)
		expect_status(t, f.disk, &buffer, .Corrupt, "an epoch of another mode")
	}
	plain: [SCOPED_EPOCH_SIZE]u8
	overwrite(t, f.disk, {kind = .Epoch}, encode_epoch({SAMPLE, .Plain, 0}, &plain))
	expect_status(t, f.disk, &buffer, .Corrupt, "a scoped segment in a plain epoch")
	overwrite(t, f.disk, {kind = .Epoch}, epoch_file)
	changed := slice.clone(segment_file, context.temp_allocator)
	copy(changed[6:8], "03")
	overwrite(t, f.disk, {.Segment, {SAMPLE, 1}}, changed)
	expect_status(t, f.disk, &buffer, .Unsupported, "a segment of an unknown version")
	copy(changed, segment_file)
	changed[41] = SCOPE_LABELLED | SCOPE_OWNERS
	overwrite(t, f.disk, {.Segment, {SAMPLE, 1}}, changed)
	expect_status(t, f.disk, &buffer, .Corrupt, "a scope record with a wrong checksum")
	other := scope_bytes(SCOPE_LABELLED | SCOPE_OWNERS, 0, {"U", "S"}, {}, {})
	header: [dynamic]u8
	defer delete(header)
	testing.expect_value(t, encode_segment({SAMPLE, .Scoped, 0}, 1, other, &header), Status.Ok)
	overwrite(t, f.disk, {.Segment, {SAMPLE, 1}}, header[:])
	expect_status(t, f.disk, &buffer, .Corrupt, "a scope record of another mode")
	testing.expect_value(t, encode_segment({SAMPLE, .Plain, 0}, 1, nil, &header), Status.Ok)
	overwrite(t, f.disk, {.Segment, {SAMPLE, 1}}, header[:])
	expect_status(t, f.disk, &buffer, .Corrupt, "a plain segment in a scoped epoch")
	copy(changed, segment_file)
	for size in 0 ..< 44 + len(scope) {
		overwrite(t, f.disk, {.Segment, {SAMPLE, 1}}, changed[:size])
		_, status := read(f.disk, {SAMPLE, 1}, &buffer)
		testing.expect_value(t, status, Status.Corrupt)
	}
	for length in ([]u32{0, 19, u32(len(scope)) - 1, u32(len(scope)) + 1, SCOPE_MAX + 1, max(u32)}) {
		copy(changed, segment_file)
		for i in 0 ..< 4 {
			changed[32 + i] = u8(length >> uint(8 * i))
		}
		reseal(changed, 36)
		overwrite(t, f.disk, {.Segment, {SAMPLE, 1}}, changed)
		expect_status(t, f.disk, &buffer, .Corrupt, "a segment header with another scope length")
	}
}

@(test)
a_changed_scope_never_leaves_an_empty_segment_behind :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	names := make([]string, 200, context.temp_allocator)
	for &name, i in names {
		name = fmt.tprintf("COMPARTMENT %d", i)
	}
	small := scope_bytes(SCOPE_LABELLED, 0, {"U", "S"}, {}, {})
	large := scope_bytes(SCOPE_LABELLED, 0, {"U", "S"}, names, {})
	log: Log
	defer close(&log)
	tight := Limits{65, 1 << 20}
	testing.expect_value(t, begin_scoped(&log, f.disk, SAMPLE, tight, small), Status.Ok)
	reader: Reader
	defer reader_close(&reader)
	buffer: [dynamic]u8
	defer delete(buffer)
	testing.expect_value(t, reader_open(&reader, f.disk, {SAMPLE, 1}), Status.Ok)
	_, waiting := reader_next(&reader, &buffer)
	testing.expect_value(t, waiting, Status.End)
	testing.expect_value(t, set_scope(&log, large), Status.Ok)
	testing.expect_value(t, len(log.segments), 1)
	testing.expect_value(t, log.bytes, i64(44 + len(large)))
	for i in 1 ..= 3 {
		testing.expect_value(t, append_record(&log, i32(i), text(i)), Status.Ok)
	}
	testing.expect_value(t, len(log.segments), 3)
	for i in 1 ..= 3 {
		record, status := reader_next(&reader, &buffer)
		testing.expect_value(t, status, Status.Ok)
		testing.expect_value(t, record.cursor.position, u64(i))
		testing.expect(t, slice.equal(reader.scope[:], large))
	}
	testing.expect_value(t, set_scope(&log, small), Status.Ok)
	testing.expect_value(t, set_scope(&log, large), Status.Ok)
	testing.expect_value(t, set_scope(&log, large), Status.Ok)
	testing.expect_value(t, len(log.segments), 4)
	testing.expect_value(t, append_record(&log, 4, text(4)), Status.Ok)
	bytes := log.bytes
	close(&log)
	testing.expect_value(t, recover(&log, f.disk, tight), Status.Ok)
	testing.expect_value(t, log.bytes, bytes)
	expect_records(t, f.disk, SAMPLE, 1, 4, {large, large, large, large})
}

@(private = "file")
check_torn_tails :: proc(t: ^testing.T, scope: []u8) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	log: Log
	defer close(&log)
	begun := begin(&log, f.disk, SAMPLE, WIDE) if scope == nil else begin_scoped(&log, f.disk, SAMPLE, WIDE, scope)
	testing.expect_value(t, begun, Status.Ok)
	ends: [4]int
	ends[0] = int(log.segments[0].header)
	for i in 1 ..= 3 {
		testing.expect_value(t, append_record(&log, i32(i), text(i)), Status.Ok)
		ends[i] = int(log.segments[0].size)
	}
	close(&log)
	name := File_Name{.Segment, {SAMPLE, 1}}
	whole := slice.clone(contents(t, f.disk, name))
	defer delete(whole)
	buffer: [dynamic]u8
	defer delete(buffer)
	for size in ends[0] ..= len(whole) {
		kept := 0
		for end, i in ends {
			if end <= size {
				kept = i
			}
		}
		overwrite(t, f.disk, name, whole[:size])
		_, status := read(f.disk, {SAMPLE, u64(kept + 1)}, &buffer)
		testing.expect_value(t, status, Status.End if size == ends[kept] else Status.Incomplete)
		testing.expect_value(t, recover(&log, f.disk, WIDE), Status.Ok)
		testing.expect_value(t, log.next.position, u64(kept + 1))
		testing.expect_value(t, log.bytes, i64(ends[kept]))
		testing.expect(t, slice.equal(log.scope[:], scope))
		close(&log)
		testing.expect_value(t, len(contents(t, f.disk, name)), ends[kept])
		free_all(context.temp_allocator)
	}
}

@(test)
torn_tail_at_every_offset :: proc(t: ^testing.T) {
	check_torn_tails(t, nil)
}

@(test)
torn_scoped_tail_at_every_offset :: proc(t: ^testing.T) {
	record: [dynamic]u8
	defer delete(record)
	names := []string{"U", "S"}
	testing.expect_value(t, scope_encode({SCOPE_LABELLED, 0, {.Levels = names, .Compartments = nil, .Trusts = nil}}, &record), Status.Ok)
	check_torn_tails(t, record[:])
}

@(test)
dropped_segments_leave_a_contiguous_suffix :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	log: Log
	defer close(&log)
	scopes := [][]u8 {
		scope_bytes(SCOPE_OWNERS, 0, {"U"}, {}, {}),
		scope_bytes(SCOPE_OWNERS, 0, {"V"}, {}, {}),
		scope_bytes(SCOPE_OWNERS, 1, {"V"}, {}, {}),
		scope_bytes(SCOPE_OWNERS, 2, {"V"}, {}, {}),
	}
	testing.expect_value(t, begin_scoped(&log, f.disk, SAMPLE, WIDE, scopes[0]), Status.Ok)
	for after, i in ([]int{1, 2, 0, 3, 0}) {
		testing.expect_value(t, append_record(&log, i32(i + 1), text(i + 1)), Status.Ok)
		if after > 0 {
			testing.expect_value(t, set_scope(&log, scopes[after]), Status.Ok)
		}
	}
	behind, level, ahead: Reader
	defer reader_close(&behind)
	defer reader_close(&level)
	defer reader_close(&ahead)
	buffer: [dynamic]u8
	defer delete(buffer)
	testing.expect_value(t, reader_open(&behind, f.disk, {SAMPLE, 2}), Status.Ok)
	testing.expect_value(t, reader_open(&level, f.disk, {SAMPLE, 2}), Status.Ok)
	testing.expect_value(t, reader_open(&ahead, f.disk, {SAMPLE, 4}), Status.Ok)
	_, status := reader_next(&level, &buffer)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, drop_forgotten(&log, 0), Status.Ok)
	testing.expect_value(t, len(log.segments), 4)
	testing.expect_value(t, drop_forgotten(&log, 1, 1), Status.Ok)
	testing.expect_value(t, len(log.segments), 3)
	testing.expect_value(t, drop_forgotten(&log, 1), Status.Ok)
	testing.expect_value(t, len(log.segments), 2)
	kept, listed := first(f.disk)
	testing.expect_value(t, listed, Status.Ok)
	testing.expect_value(t, kept.position, u64(3))
	_, status = reader_next(&behind, &buffer)
	testing.expect_value(t, status, Status.Stale)
	_, status = read(f.disk, {SAMPLE, 2}, &buffer)
	testing.expect_value(t, status, Status.Stale)
	for position in 3 ..= 5 {
		record, level_status := reader_next(&level, &buffer)
		testing.expect_value(t, level_status, Status.Ok)
		testing.expect_value(t, record.cursor.position, u64(position))
	}
	record, ahead_status := reader_next(&ahead, &buffer)
	testing.expect_value(t, ahead_status, Status.Ok)
	testing.expect_value(t, record.cursor.position, u64(4))
	expect_records(t, f.disk, SAMPLE, 3, 5, {nil, nil, scopes[2], scopes[2], scopes[3]})
	close(&log)
	testing.expect_value(t, recover(&log, f.disk, WIDE), Status.Ok)
	testing.expect_value(t, len(log.segments), 2)
	testing.expect_value(t, drop_forgotten(&log, max(u64)), Status.Ok)
	testing.expect_value(t, len(log.segments), 1)
	testing.expect_value(t, log.segments[0].forget, u64(2))
	testing.expect_value(t, log.next.position, u64(6))
	expect_records(t, f.disk, SAMPLE, 5, 5, {nil, nil, nil, nil, scopes[3]})
	close(&log)
	other := SAMPLE
	other[3] = 1
	testing.expect_value(t, begin(&log, f.disk, other, WIDE), Status.Ok)
	_, status = reader_next(&level, &buffer)
	testing.expect_value(t, status, Status.Wrong_Epoch)
}

@(test)
the_last_position_never_holds_a_record :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	log: Log
	defer close(&log)
	testing.expect_value(t, begin(&log, f.disk, SAMPLE, WIDE), Status.Ok)
	close(&log)
	header: [dynamic]u8
	defer delete(header)
	last := max(u64) - 1
	testing.expect_value(t, encode_segment({SAMPLE, .Plain, 0}, last, nil, &header), Status.Ok)
	put_frame(&header, last, 0, "last")
	overwrite(t, f.disk, {.Segment, {SAMPLE, last}}, header[:])
	testing.expect_value(t, f.disk.remove(f.disk.state, {.Segment, {SAMPLE, 1}}), Status.Ok)
	buffer: [dynamic]u8
	defer delete(buffer)
	reader: Reader
	defer reader_close(&reader)
	testing.expect_value(t, reader_open(&reader, f.disk, {SAMPLE, last}), Status.Ok)
	_, status := reader_next(&reader, &buffer)
	testing.expect_value(t, status, Status.Ok)
	_, status = reader_next(&reader, &buffer)
	testing.expect_value(t, status, Status.End)
	testing.expect_value(t, recover(&log, f.disk, WIDE), Status.Ok)
	testing.expect_value(t, append_record(&log, 0, text(1)), Status.Too_Large)
	close(&log)
	put_frame(&header, max(u64), 0, "beyond")
	overwrite(t, f.disk, {.Segment, {SAMPLE, last}}, header[:])
	_, status = reader_next(&reader, &buffer)
	testing.expect_value(t, status, Status.Corrupt)
	testing.expect_value(t, recover(&log, f.disk, WIDE), Status.Corrupt)
}

@(test)
holes_and_torn_middles_are_corrupt :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	log: Log
	defer close(&log)
	testing.expect_value(t, begin(&log, f.disk, SAMPLE, {72, 1 << 20}), Status.Ok)
	for i in 1 ..= 4 {
		testing.expect_value(t, append_record(&log, i32(i), text(i)), Status.Ok)
	}
	close(&log)
	reader: Reader
	defer reader_close(&reader)
	buffer: [dynamic]u8
	defer delete(buffer)
	testing.expect_value(t, reader_open(&reader, f.disk, {SAMPLE, 1}), Status.Ok)
	_, status := reader_next(&reader, &buffer)
	testing.expect_value(t, status, Status.Ok)
	name := File_Name{.Segment, {SAMPLE, 2}}
	middle := slice.clone(contents(t, f.disk, name), context.temp_allocator)
	overwrite(t, f.disk, name, middle[:len(middle) - 1])
	_, status = reader_next(&reader, &buffer)
	testing.expect_value(t, status, Status.Corrupt)
	testing.expect_value(t, recover(&log, f.disk, WIDE), Status.Corrupt)
	testing.expect_value(t, f.disk.remove(f.disk.state, name), Status.Ok)
	_, status = reader_next(&reader, &buffer)
	testing.expect_value(t, status, Status.Corrupt)
	_, status = read(f.disk, {SAMPLE, 2}, &buffer)
	testing.expect_value(t, status, Status.Corrupt)
	testing.expect_value(t, recover(&log, f.disk, WIDE), Status.Corrupt)
}

@(private = "file")
numbered :: proc(number: u8) -> Epoch {
	return {0 = number, 15 = 9}
}

@(private = "file")
write_records :: proc(t: ^testing.T, log: ^Log, from, through: int) {
	for i in from ..= through {
		testing.expect_value(t, append_record(log, i32(i), text(i)), Status.Ok)
	}
}

@(private = "file")
restart :: proc(t: ^testing.T, disk: Disk, log: ^Log, number: u8, limits: Limits, scope: []u8 = nil) {
	close(log)
	previous: Log
	defer close(&previous)
	testing.expect_value(t, recover(&previous, disk, limits), Status.Ok)
	epoch := numbered(number)
	begun := begin(log, disk, epoch, limits, &previous) if scope == nil else begin_scoped(log, disk, epoch, limits, scope, &previous)
	testing.expect_value(t, begun, Status.Ok)
	kept, listed := first(disk)
	testing.expect_value(t, listed, Status.Ok)
	testing.expect_value(t, kept, Cursor{epoch, 1})
}

@(private = "file")
expect_read :: proc(t: ^testing.T, disk: Disk, cursor: Cursor, want: Status, loc := #caller_location) {
	buffer: [dynamic]u8
	defer delete(buffer)
	_, status := read(disk, cursor, &buffer)
	testing.expect_value(t, status, want, loc)
}

@(test)
a_retired_epoch_stays_readable_until_the_next_start :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	log: Log
	defer close(&log)
	limits := Limits{160, 1 << 20}
	testing.expect_value(t, begin(&log, f.disk, numbered(1), limits), Status.Ok)
	write_records(t, &log, 1, 5)
	testing.expect_value(t, len(log.segments), 2)
	follower: Reader
	defer reader_close(&follower)
	buffer: [dynamic]u8
	defer delete(buffer)
	testing.expect_value(t, reader_open(&follower, f.disk, {numbered(1), 5}), Status.Ok)
	for want in ([]Status{.Ok, .End}) {
		_, status := reader_next(&follower, &buffer)
		testing.expect_value(t, status, want)
	}
	name := File_Name{.Segment, log.segments[1].cursor}
	torn := make([dynamic]u8, context.temp_allocator)
	append(&torn, ..contents(t, f.disk, name))
	append(&torn, "CLF1")
	overwrite(t, f.disk, name, torn[:])
	restart(t, f.disk, &log, 2, limits)
	_, status := reader_next(&follower, &buffer)
	testing.expect_value(t, status, Status.Ended)
	write_records(t, &log, 1, 4)
	expect_records(t, f.disk, numbered(1), 1, 5, nil, .Ended)
	expect_records(t, f.disk, numbered(2), 1, 4, nil)
	restart(t, f.disk, &log, 3, limits)
	_, status = reader_next(&follower, &buffer)
	testing.expect_value(t, status, Status.Wrong_Epoch)
	expect_records(t, f.disk, numbered(2), 1, 4, nil, .Ended)
	restart(t, f.disk, &log, 4, limits)
	expect_read(t, f.disk, {numbered(2), 1}, .Wrong_Epoch)
	expect_read(t, f.disk, {numbered(3), 1}, .Ended)
	expect_read(t, f.disk, {numbered(3), 2}, .Ahead)
}

@(test)
retention_takes_the_retired_epoch_first :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	log: Log
	defer close(&log)
	limits := Limits{72, 300}
	testing.expect_value(t, begin(&log, f.disk, numbered(1), limits), Status.Ok)
	write_records(t, &log, 1, 3)
	restart(t, f.disk, &log, 2, limits)
	write_records(t, &log, 1, 1)
	expect_records(t, f.disk, numbered(1), 1, 3, nil, .Ended)
	write_records(t, &log, 2, 2)
	expect_read(t, f.disk, {numbered(1), 1}, .Stale)
	expect_records(t, f.disk, numbered(1), 2, 3, nil, .Ended)
	write_records(t, &log, 3, 4)
	expect_read(t, f.disk, {numbered(1), 3}, .Wrong_Epoch)
	expect_records(t, f.disk, numbered(2), 1, 4, nil)
	write_records(t, &log, 5, 5)
	expect_read(t, f.disk, {numbered(2), 1}, .Stale)
	expect_records(t, f.disk, numbered(2), 2, 5, nil)
}

@(test)
a_retired_epoch_holds_nothing_from_before_a_forget :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {
		return
	}
	defer fixture_close(&f)
	log: Log
	defer close(&log)
	scopes: [4][]u8
	for &scope, i in scopes {
		scope = scope_bytes(SCOPE_OWNERS, u64(i), {"U"}, {}, {})
	}
	testing.expect_value(t, begin_scoped(&log, f.disk, numbered(1), WIDE, scopes[0]), Status.Ok)
	for i in 1 ..= 3 {
		write_records(t, &log, i, i)
		testing.expect_value(t, set_scope(&log, scopes[min(i, 2)]), Status.Ok)
	}
	restart(t, f.disk, &log, 2, WIDE, scopes[1])
	expect_read(t, f.disk, {numbered(1), 1}, .Stale)
	expect_records(t, f.disk, numbered(1), 2, 3, {nil, scopes[1], scopes[2]}, .Ended)
	write_records(t, &log, 1, 1)
	testing.expect_value(t, set_scope(&log, scopes[2]), Status.Ok)
	write_records(t, &log, 2, 2)
	testing.expect_value(t, len(log.segments), 4)
	testing.expect_value(t, drop_forgotten(&log, 1), Status.Ok)
	testing.expect_value(t, len(log.segments), 4)
	for left in ([]int{3, 2, 1}) {
		testing.expect_value(t, log.segments[0].forget, u64(1))
		testing.expect_value(t, drop_forgotten(&log, 2, 1), Status.Ok)
		testing.expect_value(t, len(log.segments), left)
	}
	testing.expect_value(t, log.segments[0].forget, u64(2))
	expect_read(t, f.disk, {numbered(1), 3}, .Wrong_Epoch)
	expect_records(t, f.disk, numbered(2), 2, 2, {nil, scopes[2]})
	restart(t, f.disk, &log, 3, WIDE, scopes[3])
	expect_read(t, f.disk, {numbered(2), 2}, .Wrong_Epoch)
	restart(t, f.disk, &log, 4, WIDE, scope_bytes(SCOPE_LABELLED, 0, {"U", "S"}, {}, {}))
	expect_read(t, f.disk, {numbered(3), 1}, .Wrong_Epoch)
	restart(t, f.disk, &log, 5, WIDE)
	expect_read(t, f.disk, {numbered(4), 1}, .Wrong_Epoch)
}

@(private = "file")
anchor_bytes :: proc(version, flags: u8, position: u64, scope: []u8) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	epoch := SAMPLE
	append(&out, 1, version, flags, 0)
	append(&out, ..epoch[:])
	put(&out, position, 8)
	put(&out, u64(len(scope)), 4)
	append(&out, ..scope)
	seal_from(&out, 0)
	return out[:]
}

@(test)
anchors_have_one_form :: proc(t: ^testing.T) {
	scope := scope_bytes(SCOPE_LABELLED, 0, {"U", "S"}, {"A"}, {})
	plain := Epoch_Info{SAMPLE, .Plain, 0}
	labelled := Epoch_Info{SAMPLE, .Scoped, SCOPE_LABELLED}
	out: [dynamic]u8
	defer delete(out)
	for anchor in ([]Anchor{{plain, 1, nil}, {labelled, 1 << 40, scope}}) {
		want := anchor_bytes(u8(anchor.info.version), anchor.info.flags, anchor.position, anchor.scope)
		testing.expect_value(t, anchor_encode(anchor, &out), Status.Ok)
		testing.expect(t, slice.equal(out[:], want))
		got, status := anchor_decode(want)
		testing.expect_value(t, status, Status.Ok)
		testing.expect_value(t, got.info, anchor.info)
		testing.expect_value(t, got.position, anchor.position)
		testing.expect(t, slice.equal(got.scope, anchor.scope))
	}
	refused := []Anchor {
		{{{}, .Plain, 0}, 1, nil},
		{plain, 0, nil},
		{plain, max(u64), nil},
		{{SAMPLE, .Plain, SCOPE_LABELLED}, 1, nil},
		{plain, 1, scope},
		{labelled, 1, nil},
		{{SAMPLE, .Scoped, SCOPE_OWNERS}, 1, scope},
	}
	for anchor in refused {
		testing.expect_value(t, anchor_encode(anchor, &out), Status.Invalid)
	}
}

@(test)
anchors_refuse_hostile_input :: proc(t: ^testing.T) {
	Change :: struct {
		at: int,
		value: []u8,
		status: Status,
	}
	scope := scope_bytes(SCOPE_LABELLED, 0, {"U", "S"}, {}, {})
	record := anchor_bytes(2, SCOPE_LABELLED, 9, scope)
	testing.expect_value(t, len(scope), 24)
	changes := []Change {
		{0, {0}, .Unsupported},
		{0, {2}, .Unsupported},
		{1, {0}, .Corrupt},
		{1, {1}, .Corrupt},
		{1, {3}, .Unsupported},
		{2, {0}, .Corrupt},
		{2, {SCOPE_OWNERS}, .Corrupt},
		{2, {4}, .Corrupt},
		{3, {1}, .Corrupt},
		{4, {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}, .Corrupt},
		{20, {0}, .Corrupt},
		{20, {255, 255, 255, 255, 255, 255, 255, 255}, .Corrupt},
		{28, {0}, .Corrupt},
		{28, {23}, .Corrupt},
		{28, {25}, .Corrupt},
		{31, {255}, .Corrupt},
		{32, {2}, .Unsupported},
		{33, {SCOPE_OWNERS}, .Corrupt},
		{55, {'s'}, .Corrupt},
	}
	for change in changes {
		data := make([dynamic]u8, context.temp_allocator)
		append(&data, ..record[:len(record) - 4])
		copy(data[change.at:], change.value)
		seal_from(&data, 0)
		_, status := anchor_decode(data[:])
		testing.expectf(t, status == change.status, "an anchor with %v at byte %d answers %v", change.value, change.at, status)
	}
	for at in 0 ..< len(record) {
		data := slice.clone(record, context.temp_allocator)
		data[at] ~= 1
		_, status := anchor_decode(data)
		testing.expect_value(t, status, Status.Unsupported if at == 0 else Status.Corrupt)
		_, status = anchor_decode(record[:at])
		testing.expect_value(t, status, Status.Corrupt)
	}
	longer := make([]u8, ANCHOR_FIXED_SIZE + SCOPE_MAX + 5, context.temp_allocator)
	copy(longer, record)
	for size in ([]int{len(record) + 1, len(longer)}) {
		_, status := anchor_decode(longer[:size])
		testing.expect_value(t, status, Status.Corrupt)
	}
}
