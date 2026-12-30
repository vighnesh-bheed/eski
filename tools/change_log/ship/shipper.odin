package ship

import "core:encoding/endian"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:time"
import "../../../src/changelog"
import "../../../src/rdb"

@(private)
STEP_BYTES :: 64 << 20

@(private)
PIECE_BYTES :: 4 << 20

@(private)
TRAILER_BYTES :: 9

Options :: struct {
	aof_name: string,
	step: time.Duration,
	snapshot_after_bytes: i64,
	retain_bytes: i64,
	say: proc(line: string),
}

@(private)
Base :: struct {
	inode: linux.Inode,
	size: i64,
	changed: linux.Time_Spec,
	anchored: bool,
	info: changelog.Epoch_Info,
	position: u64,
	forget: u64,
}

@(private)
Copy :: struct {
	base: Base,
	fd: linux.Fd,
	taken: i64,
	sum: u64,
	writer: Object_Writer,
}

Shipper :: struct {
	options: Options,
	source: changelog.Directory,
	target: Target,
	aof: linux.Fd,
	manifest: Manifest,
	next: u64,
	gap: bool,
	waiting: bool,
	dropped: bool,
	reading: bool,
	reader: changelog.Reader,
	frame: [dynamic]u8,
	segment: changelog.Cursor,
	forget: u64,
	log: Object_Writer,
	base: Base,
	copy: Copy,
	piece: [dynamic]u8,
}

@(private)
say :: proc(s: ^Shipper, format: string, args: ..any) {
	if s.options.say != nil {
		s.options.say(fmt.tprintf(format, ..args))
	}
}

@(private)
open_section :: proc(s: ^Shipper) -> ^Section {
	count := len(s.manifest.sections)
	if count == 0 || s.manifest.sections[count - 1].state != .Open {
		return nil
	}
	return &s.manifest.sections[count - 1]
}

@(private)
sweep :: proc(s: ^Shipper) -> (status: changelog.Status) {
	names := directory_names(s.target.fd) or_return
	removed := false
	for name in names {
		object := object_parse(name) or_continue
		if s.copy.writer.open && object == s.copy.writer.object {
			continue
		}
		section := manifest_section(&s.manifest, object.cursor.epoch)
		if section != nil && entry_find(section, object.kind, object.cursor.position) != nil {
			continue
		}
		remove_file(s.target.fd, object_name(object)) or_return
		removed = true
	}
	return changelog.sync_fd(s.target.fd) if removed else .Ok
}

@(private)
publish :: proc(s: ^Shipper) -> (status: changelog.Status) {
	if manifest_retain(&s.manifest, s.options.retain_bytes) {
		s.dropped = true
	}
	if !manifest_valid(s.manifest) {
		return .Corrupt
	}
	manifest_store(&s.target, s.manifest) or_return
	if s.dropped {
		s.dropped = false
		return sweep(s)
	}
	return .Ok
}

@(private)
cut_tail :: proc(target: ^Target, object: Object, size: i64) -> (status: changelog.Status) {
	fd, found := open_file(target.fd, object_name(object), {.WRONLY}) or_return
	defer linux.close(fd)
	if found <= size {
		return .Ok
	}
	if linux.ftruncate(fd, size) != .NONE {
		return .IO
	}
	return changelog.sync_fd(fd)
}

@(private)
log_open :: proc(w: ^Object_Writer, target: ^Target, reader: ^changelog.Reader, cursor: changelog.Cursor) -> (status: changelog.Status) {
	start: [dynamic]u8
	defer delete(start)
	changelog.encode_segment(reader.info, cursor.position, reader.scope[:], &start) or_return
	writer_open(w, target, {.Log, cursor}) or_return
	return writer_put(w, start[:])
}

@(private)
log_put :: proc(w: ^Object_Writer, record: changelog.Record) -> (status: changelog.Status) {
	header := changelog.encode_frame(record.cursor.position, record.db, record.payload)
	writer_put(w, header[:]) or_return
	return writer_put(w, record.payload)
}

@(private)
log_again :: proc(s: ^Shipper, cursor: changelog.Cursor, entry: ^Entry) -> (whole: bool, status: changelog.Status) {
	w: Object_Writer
	defer writer_close(&w)
	reader: changelog.Reader
	defer changelog.reader_close(&reader)
	found := changelog.directory_reader_open(&s.source, &reader, cursor)
	for found == .Ok && reader.cursor.position <= entry.last {
		record: changelog.Record
		record, found = changelog.directory_reader_next(&s.source, &reader, &s.frame)
		if found == .Ok {
			if !w.open {
				remove_file(s.target.fd, object_name({.Log, cursor})) or_return
				log_open(&w, &s.target, &reader, cursor) or_return
			}
			log_put(&w, record) or_return
		}
	}
	#partial switch found {
	case .Ok:
		writer_flush(&w) or_return
		changelog.sync_fd(w.fd) or_return
		writer_check(&w, &s.target) or_return
		digest := writer_digest(&w) or_return
		if s.target.key != nil {
			entry.size = w.size
			entry.sha256 = digest
		}
		return digest == entry.sha256, .Ok
	case .Missing, .Invalid, .IO, .Unsupported:
		return false, found
	}
	return false, .Ok
}

@(private)
object_mend :: proc(s: ^Shipper, epoch: changelog.Epoch, entry: ^Entry) -> (whole: bool, status: changelog.Status) {
	object := Object{entry.kind, {epoch, entry.first}}
	status = object_check(&s.target, object, entry^)
	if status == .Ok {
		return true, cut_tail(&s.target, object, entry.size)
	}
	if status == .Corrupt || status == .Missing {
		status = .Ok
		if entry.kind == .Log {
			whole, status = log_again(s, object.cursor, entry)
		}
	}
	if status != .Ok {
		say(s, "cannot read %s or write it again", object_name(object))
	} else if whole {
		say(s, "wrote %s again", object_name(object))
	} else {
		say(s, "dropped %s, which is damaged or missing", object_name(object))
	}
	return
}

@(private)
mend :: proc(s: ^Shipper) -> (status: changelog.Status) {
	changed := false
	for &section in s.manifest.sections {
		kept := 0
		for listed in section.entries {
			entry := listed
			if object_mend(s, section.info.epoch, &entry) or_return {
				changed |= entry != listed
				section.entries[kept] = entry
				kept += 1
			}
		}
		s.dropped |= kept < len(section.entries)
		resize(&section.entries, kept)
	}
	if s.dropped {
		manifest_trim(&s.manifest)
	}
	return publish(s) if s.dropped || changed else .Ok
}

shipper_start :: proc(s: ^Shipper) -> (status: changelog.Status) {
	status = manifest_load(&s.target, &s.manifest)
	if status == .Missing {
		names := directory_names(s.target.fd) or_return
		for name in names {
			if _, shipped := object_parse(name); shipped {
				say(s, "%s has no manifest beside it", name)
				return .Missing
			}
		}
		return manifest_store(&s.target, s.manifest)
	}
	if status != .Ok {
		return
	}
	sweep(s) or_return
	mend(s) or_return
	if section := open_section(s); section != nil {
		s.next = section_end(section^)
	}
	return .Ok
}

shipper_stop :: proc(s: ^Shipper) {
	stop_reading(s)
	if s.copy.writer.open {
		linux.close(s.copy.fd)
		writer_close(&s.copy.writer)
	}
	manifest_destroy(&s.manifest)
	delete(s.frame)
	delete(s.piece)
}

shipper_step :: proc(s: ^Shipper) -> (more: bool, status: changelog.Status) {
	if open_section(s) != nil && !s.gap {
		more = ship_frames(s) or_return
	}
	copying := ship_snapshot(s) or_return
	return more || copying, .Ok
}

@(private)
stop_reading :: proc(s: ^Shipper) {
	writer_close(&s.log)
	changelog.reader_close(&s.reader)
	s.reading = false
}

@(private)
end_section :: proc(s: ^Shipper, state: State) -> changelog.Status {
	section := open_section(s)
	section.state = state
	epoch := section.info.epoch
	say(s, "epoch %s %s before position %d", hex_text(epoch[:]), STATE_NAMES[state], s.next)
	stop_reading(s)
	s.gap = false
	s.waiting = false
	return publish(s)
}

@(private)
ship_frames :: proc(s: ^Shipper) -> (more: bool, status: changelog.Status) {
	started := time.tick_now()
	before := s.next
	bytes := 0
	tail := changelog.Status.Ok
	if !s.reading {
		tail = changelog.directory_reader_open(&s.source, &s.reader, {open_section(s).info.epoch, s.next})
		s.reading = tail == .Ok
	}
	for tail == .Ok && bytes < STEP_BYTES && time.tick_since(started) < s.options.step {
		record: changelog.Record
		record, tail = changelog.directory_reader_next(&s.source, &s.reader, &s.frame)
		if tail == .Ok {
			tail = .Ok if ship_frame(s, record) or_return else .Too_Large
			bytes += changelog.FRAME_HEADER_SIZE + len(record.payload)
		}
	}
	settle(s) or_return
	if s.next != before {
		publish(s) or_return
	}
	#partial switch tail {
	case .Ok:
		return true, .Ok
	case .End, .Offline, .Incomplete:
		return false, .Ok
	case .Ended, .Wrong_Epoch:
		return true, end_section(s, .Ended if tail == .Ended else .Lost)
	case .Stale, .Corrupt, .Too_Large:
		say(s, "cannot ship position %d of the log: %v", s.next, tail)
		stop_reading(s)
		s.gap = true
		return false, .Ok
	}
	return false, tail
}

@(private)
ship_frame :: proc(s: ^Shipper, record: changelog.Record) -> (fits: bool, status: changelog.Status) {
	if !s.log.open || s.segment != s.reader.segment {
		settle(s) or_return
		writer_close(&s.log)
		if _, _, logs := since_snapshot(open_section(s)^); logs >= LOGS_MAX {
			return false, .Ok
		}
		log_open(&s.log, &s.target, &s.reader, record.cursor) or_return
		s.segment = s.reader.segment
		s.forget = changelog.scope_forget(s.reader.scope[:])
	}
	log_put(&s.log, record) or_return
	s.next = record.cursor.position + 1
	return true, .Ok
}

@(private)
settle :: proc(s: ^Shipper) -> (status: changelog.Status) {
	writer_flush(&s.log) or_return
	if s.log.checked == s.log.size {
		return .Ok
	}
	changelog.sync_fd(s.log.fd) or_return
	writer_check(&s.log, &s.target) or_return
	entry := Entry{kind = .Log, first = s.log.object.cursor.position, last = s.next - 1, size = s.log.size, forget = s.forget}
	entry.sha256 = writer_digest(&s.log) or_return
	section := open_section(s)
	if listed := entry_find(section, .Log, entry.first); listed != nil {
		listed^ = entry
	} else {
		entry_add(section, entry)
	}
	return .Ok
}

@(private)
base_sequence :: proc(name, aof_name: string) -> (sequence: u64, ok: bool) {
	digits := strings.trim_suffix(strings.trim_prefix(name[min(len(aof_name), len(name)):], "."), ".base.rdb")
	sequence, ok = strconv.parse_u64(digits, 10)
	return sequence, ok && name == fmt.tprintf("%s.%d.base.rdb", aof_name, sequence)
}

@(private)
find_base :: proc(s: ^Shipper) -> (fd: linux.Fd, found: bool, status: changelog.Status) {
	names := directory_names(s.aof) or_return
	newest: string
	highest: u64
	for name in names {
		sequence := base_sequence(name, s.options.aof_name) or_continue
		if newest == "" || sequence > highest {
			newest = name
			highest = sequence
		}
	}
	if newest == "" {
		return
	}
	err: linux.Errno
	fd, err = linux.openat(s.aof, strings.clone_to_cstring(newest, context.temp_allocator), {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if err != .NONE {
		return -1, false, .Ok if err == .ENOENT else .IO
	}
	st: linux.Stat
	if linux.fstat(fd, &st) != .NONE {
		linux.close(fd)
		return -1, false, .IO
	}
	base := Base{inode = st.ino, size = i64(st.size), changed = st.mtime}
	if base.inode == s.base.inode && base.size == s.base.size && base.changed == s.base.changed {
		return fd, true, .Ok
	}
	reader: rdb.Reader
	rdb.reader_init_file(&reader, fd, false)
	defer rdb.reader_destroy(&reader)
	record: [dynamic]u8
	defer delete(record)
	anchor, read := read_anchor(&reader, &record)
	if read == .Ok {
		base.anchored = true
		base.info = anchor.info
		base.position = anchor.position
		base.forget = changelog.scope_forget(anchor.scope)
	}
	s.base = base
	return fd, true, .Ok
}

@(private)
wanted :: proc(s: ^Shipper, retained: changelog.Cursor) -> bool {
	section := open_section(s)
	if section == nil {
		return s.base.info.epoch == retained.epoch && s.base.position >= retained.position && manifest_section(&s.manifest, retained.epoch) == nil
	}
	if s.base.info.epoch != section.info.epoch {
		return false
	}
	if s.gap {
		return s.base.position > s.next && s.base.position >= retained.position
	}
	newest, bytes, logs := since_snapshot(section^)
	return s.base.position > newest.first && (s.base.forget > newest.forget || bytes > s.options.snapshot_after_bytes || logs > LOGS_MAX / 2)
}

@(private)
ship_snapshot :: proc(s: ^Shipper) -> (more: bool, status: changelog.Status) {
	if s.copy.writer.open {
		return copy_step(s)
	}
	retained: changelog.Cursor
	if section := open_section(s); section == nil || s.gap {
		retained = changelog.directory_first(&s.source) or_return
		if section != nil && section.info.epoch != retained.epoch {
			end_section(s, .Lost) or_return
		}
	}
	fd, found := find_base(s) or_return
	if found && s.base.anchored && wanted(s, retained) {
		s.copy.base = s.base
		s.copy.fd = fd
		return true, writer_open(&s.copy.writer, &s.target, {.Snapshot, {s.base.info.epoch, s.base.position}})
	}
	if found {
		linux.close(fd)
	}
	if retained.position != 0 && !s.waiting {
		s.waiting = true
		say(s, "waiting for a base of epoch %s", hex_text(retained.epoch[:]))
	}
	return false, .Ok
}

@(private)
copy_step :: proc(s: ^Shipper) -> (more: bool, status: changelog.Status) {
	c := &s.copy
	if c.taken < c.base.size {
		if resize(&s.piece, int(min(c.base.size - c.taken, PIECE_BYTES))) != nil {
			return false, .IO
		}
		read_at(c.fd, c.taken, s.piece[:]) or_return
		summed := clamp(c.base.size - 8 - c.taken, 0, i64(len(s.piece)))
		c.sum = rdb.crc64(c.sum, s.piece[:summed])
		writer_put(&c.writer, s.piece[:]) or_return
		c.taken += i64(len(s.piece))
		writer_flush(&c.writer, c.taken == c.base.size) or_return
		return true, changelog.sync_fd(c.writer.fd)
	}
	if c.writer.checked < c.writer.size {
		return true, writer_check(&c.writer, &s.target, PIECE_BYTES)
	}
	return list_snapshot(s)
}

@(private)
copy_drop :: proc(s: ^Shipper) -> changelog.Status {
	object := s.copy.writer.object
	linux.close(s.copy.fd)
	writer_close(&s.copy.writer)
	s.copy = {}
	return remove_file(s.target.fd, object_name(object))
}

@(private)
list_snapshot :: proc(s: ^Shipper) -> (more: bool, status: changelog.Status) {
	c := &s.copy
	epoch := c.base.info.epoch
	section := open_section(s)
	if section == nil && manifest_section(&s.manifest, epoch) != nil || section != nil && section.info.epoch != epoch {
		return true, copy_drop(s)
	}
	if section != nil && !s.gap && c.base.position > s.next {
		return false, .Ok
	}
	trailer: [TRAILER_BYTES]u8
	read_at(c.fd, c.base.size - TRAILER_BYTES, trailer[:]) or_return
	sum := endian.unchecked_get_u64le(trailer[1:])
	if int(trailer[0]) != rdb.OPCODE_EOF || sum != 0 && sum != c.sum {
		say(s, "the base at position %d is damaged", c.base.position)
		s.base.anchored = false
		return true, copy_drop(s)
	}
	digest := writer_digest(&c.writer) or_return
	if section == nil {
		manifest_lower(&s.manifest, starting_forget(s, epoch))
		append(&s.manifest.sections, Section{info = c.base.info})
		section = open_section(s)
	}
	if section_end(section^) == 0 || s.gap && c.base.position > s.next {
		stop_reading(s)
		s.next = c.base.position
		s.gap = false
	}
	entry_add(section, {kind = .Snapshot, first = c.base.position, size = c.writer.size, sha256 = digest, forget = c.base.forget})
	say(s, "shipped %s", object_name(c.writer.object))
	if manifest_forget(&s.manifest, c.base.forget) {
		s.dropped = true
		say(s, "dropping everything from before forget %d", c.base.forget)
	}
	s.waiting = false
	writer_close(&s.log)
	linux.close(c.fd)
	writer_close(&c.writer)
	c^ = {}
	return true, publish(s)
}

@(private)
starting_forget :: proc(s: ^Shipper, epoch: changelog.Epoch) -> u64 {
	scope: [dynamic]u8
	defer delete(scope)
	_, status := changelog.directory_read_scope(&s.source, {epoch, 1}, &scope)
	return changelog.scope_forget(scope[:]) if status == .Ok else 0
}
