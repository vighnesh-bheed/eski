package changelog

import "core:slice"

Limits :: struct {
	segment_bytes: i64,
	retain_bytes: i64,
}

Segment :: struct {
	cursor: Cursor,
	size: i64,
	header: i64,
	forget: u64,
}

Log :: struct {
	disk: Disk,
	limits: Limits,
	info: Epoch_Info,
	next: Cursor,
	segments: [dynamic]Segment,
	scope: [dynamic]u8,
	bytes: i64,
	stopped: bool,
}

close :: proc(log: ^Log) {
	delete(log.segments)
	delete(log.scope)
	log^ = {}
}

@(private)
valid_limits :: proc(limits: Limits) -> bool {
	return limits.segment_bytes >= SEGMENT_HEADER_SIZE + FRAME_HEADER_SIZE + 1 && limits.retain_bytes >= limits.segment_bytes
}

describe :: proc(disk: Disk) -> (info: Epoch_Info, status: Status) {
	file := disk.open(disk.state, {kind = .Epoch}, .Read) or_return
	defer disk.close(disk.state, file)
	size := disk.size(disk.state, file) or_return
	buffer: [SCOPED_EPOCH_SIZE + 1]u8
	data := buffer[:min(size, i64(len(buffer)))]
	read_full(disk, file, 0, data) or_return
	return decode_epoch(data)
}

@(private)
list_segments :: proc(disk: Disk, epoch: Epoch, ids: ^[dynamic]Cursor) -> Status {
	if status := disk.list(disk.state, ids); status != .Ok {
		return status
	}
	kept := 0
	for id in ids^ {
		if id.epoch == epoch {
			if id.position == 0 {
				return .Corrupt
			}
			ids[kept] = id
			kept += 1
		}
	}
	resize(ids, kept)
	if kept == 0 {
		return .Missing
	}
	slice.sort_by(ids[:], proc(a, b: Cursor) -> bool { return a.position < b.position })
	return .Ok
}

@(private)
open_segment :: proc(disk: Disk, info: Epoch_Info, position: u64, mode: Open_Mode, scope: ^[dynamic]u8) -> (file: File, segment: Segment, status: Status) {
	segment.cursor = {info.epoch, position}
	file = disk.open(disk.state, {.Segment, segment.cursor}, mode) or_return
	defer if status != .Ok {
		disk.close(disk.state, file)
	}
	segment.size = disk.size(disk.state, file) or_return
	segment.header = read_segment_header(disk, file, segment.size, info, position, scope) or_return
	return
}

@(private)
read_frame :: proc(disk: Disk, file: File, offset, size: i64, position: u64, buffer: ^[dynamic]u8) -> (i32, i64, Status) {
	if offset == size {
		return 0, offset, .End
	}
	if position == max(u64) {
		return 0, offset, .Corrupt
	}
	if size - offset < FRAME_HEADER_SIZE {
		return 0, offset, .Incomplete
	}
	header: [FRAME_HEADER_SIZE]u8
	if status := read_full(disk, file, offset, header[:]); status != .Ok {
		return 0, offset, status
	}
	n, db, checksum, status := decode_frame(header[:], position)
	if status != .Ok {
		return 0, offset, status
	}
	payload := offset + FRAME_HEADER_SIZE
	if i64(n) > size - payload {
		return 0, offset, .Incomplete
	}
	if resize(buffer, n) != nil {
		return 0, offset, .IO
	}
	if status = read_full(disk, file, payload, buffer[:]); status != .Ok {
		return 0, offset, status
	}
	if crc32c(buffer[:]) != checksum {
		return 0, offset, .Corrupt
	}
	return db, payload + i64(n), .Ok
}

@(private)
scan_segment :: proc(disk: Disk, info: Epoch_Info, from: u64, tail: bool, buffer, scope: ^[dynamic]u8) -> (next: u64, segment: Segment, status: Status) {
	file: File
	file, segment = open_segment(disk, info, from, .Update if tail else .Read, scope) or_return
	defer disk.close(disk.state, file)
	offset := segment.header
	next = from
	for {
		_, next_offset, frame_status := read_frame(disk, file, offset, segment.size, next, buffer)
		#partial switch frame_status {
		case .Ok:
			offset = next_offset
			next += 1
			continue
		case .End:
		case .Incomplete:
			if !tail {
				return 0, {}, .Corrupt
			}
			if disk.truncate(disk.state, file, offset) != .Ok || disk.sync(disk.state, file) != .Ok {
				return 0, {}, .IO
			}
		case:
			return 0, {}, frame_status
		}
		segment.size = offset
		return next, segment, .Ok
	}
}

recover :: proc(log: ^Log, disk: Disk, limits: Limits) -> (status: Status) {
	if !valid_limits(limits) || len(log.segments) != 0 {
		return .Invalid
	}
	info := describe(disk) or_return
	ids: [dynamic]Cursor
	defer delete(ids)
	if status = list_segments(disk, info.epoch, &ids); status != .Ok {
		return .Corrupt if status == .Missing else status
	}
	next := ids[0].position
	forget: u64
	buffer: [dynamic]u8
	defer delete(buffer)
	log^ = {disk = disk, limits = limits, info = info}
	defer if status != .Ok {
		close(log)
	}
	for id, i in ids {
		if id.position != next {
			return .Corrupt
		}
		tail := i == len(ids) - 1
		segment: Segment
		next, segment, status = scan_segment(disk, info, id.position, tail, &buffer, &log.scope)
		if status != .Ok {
			return .Corrupt if status == .Missing else status
		}
		segment.forget = scope_forget(log.scope[:])
		if !tail && next == id.position || segment.forget < forget || segment.size > max(i64) - log.bytes {
			return .Corrupt
		}
		forget = segment.forget
		append(&log.segments, segment)
		log.bytes += segment.size
	}
	log.next = {info.epoch, next}
	return .Ok
}

begin :: proc(log: ^Log, disk: Disk, epoch: Epoch, limits: Limits, previous: ^Log = nil) -> Status {
	return begin_epoch(log, disk, {epoch = epoch, version = .Plain}, limits, nil, previous)
}

begin_scoped :: proc(log: ^Log, disk: Disk, epoch: Epoch, limits: Limits, scope: []u8, previous: ^Log = nil) -> Status {
	decoded: Scope
	if scope_decode(scope, &decoded, nil) != .Ok {
		return .Invalid
	}
	return begin_epoch(log, disk, {epoch, .Scoped, decoded.flags}, limits, scope, previous)
}

@(private)
retire :: proc(log, previous: ^Log) {
	if previous.info.version != log.info.version || previous.info.flags != log.info.flags {
		return
	}
	forget := scope_forget(log.scope[:])
	for segment in previous.segments {
		if segment.forget < forget {
			continue
		}
		retired := segment
		retired.forget = forget
		append(&log.segments, retired)
		log.bytes += retired.size
	}
}

@(private)
begin_epoch :: proc(log: ^Log, disk: Disk, info: Epoch_Info, limits: Limits, scope: []u8, previous: ^Log) -> (status: Status) {
	if info.epoch == {} || !valid_limits(limits) || len(log.segments) != 0 {
		return .Invalid
	}
	current, existing := describe(disk)
	if existing != .Missing && existing != .Ok {
		return existing
	}
	if existing == .Ok && current.epoch == info.epoch {
		return .Invalid
	}
	ids: [dynamic]Cursor
	defer delete(ids)
	disk.list(disk.state, &ids) or_return
	for id in ids {
		if id.epoch == info.epoch {
			return .Invalid
		}
	}
	log^ = {disk = disk, limits = limits, info = info, next = {info.epoch, 1}}
	defer if status != .Ok {
		close(log)
	}
	store_scope(log, scope) or_return
	if previous != nil {
		retire(log, previous)
	}
	oldest := log.segments[0].cursor if len(log.segments) > 0 else log.next
	roll(log) or_return
	header: [SCOPED_EPOCH_SIZE]u8
	replace_file(disk, {kind = .Epoch}, encode_epoch(info, &header)) or_return
	removed := false
	for id in ids {
		if id.epoch == oldest.epoch && id.position >= oldest.position {
			continue
		}
		disk.remove(disk.state, {.Segment, id}) or_return
		removed = true
	}
	if removed {
		status = disk.sync_dir(disk.state)
	}
	return
}

@(private)
store_scope :: proc(log: ^Log, scope: []u8) -> Status {
	if resize(&log.scope, len(scope)) != nil {
		return .IO
	}
	copy(log.scope[:], scope)
	return .Ok
}

@(private)
publish_segment :: proc(log: ^Log) -> (segment: Segment, status: Status) {
	header: [dynamic]u8
	defer delete(header)
	encode_segment(log.info, log.next.position, log.scope[:], &header) or_return
	replace_file(log.disk, {.Segment, log.next}, header[:]) or_return
	size := i64(len(header))
	return {cursor = log.next, size = size, header = size, forget = scope_forget(log.scope[:])}, .Ok
}

@(private)
roll :: proc(log: ^Log) -> (status: Status) {
	if log.bytes > max(i64) - SCOPED_SEGMENT_FIXED - SCOPE_MAX - 4 {
		return .Too_Large
	}
	segment := publish_segment(log) or_return
	append(&log.segments, segment)
	log.bytes += segment.size
	return .Ok
}

set_scope :: proc(log: ^Log, scope: []u8) -> (status: Status) {
	if log.stopped || len(log.segments) == 0 {
		return .Offline
	}
	if string(scope) == string(log.scope[:]) {
		return .Ok
	}
	defer log.stopped = status != .Ok
	decoded: Scope
	if scope_decode(scope, &decoded, nil) != .Ok || decoded.flags != log.info.flags || decoded.forget < scope_forget(log.scope[:]) {
		return .Invalid
	}
	store_scope(log, scope) or_return
	current := &log.segments[len(log.segments) - 1]
	if current.size > current.header {
		return roll(log)
	}
	segment := publish_segment(log) or_return
	log.bytes += segment.size - current.size
	current^ = segment
	return .Ok
}

@(private)
drop_oldest :: proc(log: ^Log, count: int) -> Status {
	disk := log.disk
	for old in log.segments[:count] {
		if status := disk.remove(disk.state, {.Segment, old.cursor}); status != .Ok {
			return status
		}
		if status := disk.sync_dir(disk.state); status != .Ok {
			return status
		}
		log.bytes -= old.size
	}
	remove_range(&log.segments, 0, count)
	return .Ok
}

@(private)
prune :: proc(log: ^Log) -> Status {
	bytes := log.bytes
	count := 0
	for bytes > log.limits.retain_bytes && count < len(log.segments) - 1 {
		bytes -= log.segments[count].size
		count += 1
	}
	return drop_oldest(log, count)
}

drop_forgotten :: proc(log: ^Log, forget: u64, most := max(int)) -> (status: Status) {
	if log.stopped || len(log.segments) == 0 {
		return .Offline
	}
	defer log.stopped = status != .Ok
	count := 0
	for count < min(most, len(log.segments) - 1) && log.segments[count].forget < forget {
		count += 1
	}
	return drop_oldest(log, count)
}

append_record :: proc(log: ^Log, db: i32, payload: []u8) -> (status: Status) {
	if log.stopped || len(log.segments) == 0 {
		return .Offline
	}
	defer log.stopped = status != .Ok
	if len(payload) == 0 || db < -1 {
		return .Invalid
	}
	if len(payload) > MAX_PAYLOAD || log.next.position == max(u64) {
		return .Too_Large
	}
	frame_bytes := i64(FRAME_HEADER_SIZE + len(payload))
	current := &log.segments[len(log.segments) - 1]
	if current.size > current.header && frame_bytes > log.limits.segment_bytes - current.size {
		if status = roll(log); status != .Ok {
			return
		}
		current = &log.segments[len(log.segments) - 1]
	}
	if frame_bytes > max(i64) - log.bytes {
		return .Too_Large
	}
	disk := log.disk
	file, opened := disk.open(disk.state, {.Segment, current.cursor}, .Update)
	if opened != .Ok {
		return opened
	}
	defer disk.close(disk.state, file)
	size, sized := disk.size(disk.state, file)
	if sized != .Ok {
		return sized
	}
	if size != current.size {
		return .Corrupt
	}
	header := encode_frame(log.next.position, db, payload)
	status = write_full(disk, file, current.size, header[:])
	if status == .Ok {
		status = write_full(disk, file, current.size + FRAME_HEADER_SIZE, payload)
	}
	if status == .Ok {
		status = disk.sync(disk.state, file)
	}
	if status != .Ok {
		if disk.truncate(disk.state, file, current.size) != .Ok || disk.sync(disk.state, file) != .Ok {
			return .IO
		}
		return
	}
	current.size += frame_bytes
	log.bytes += frame_bytes
	log.next.position += 1
	return prune(log)
}

first :: proc(disk: Disk) -> (Cursor, Status) {
	info, status := describe(disk)
	if status != .Ok {
		return {}, status
	}
	ids: [dynamic]Cursor
	defer delete(ids)
	if status = list_segments(disk, info.epoch, &ids); status != .Ok {
		return {}, .Corrupt if status == .Missing else status
	}
	return ids[0], .Ok
}
