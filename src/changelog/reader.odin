package changelog

Reader :: struct {
	disk: Disk,
	info: Epoch_Info,
	cursor: Cursor,
	segment: Cursor,
	taken: i64,
	scope: [dynamic]u8,
}

@(private)
Place :: struct {
	segment: Cursor,
	last: bool,
	retired: bool,
}

reader_close :: proc(r: ^Reader) {
	delete(r.scope)
	r^ = {}
}

@(private)
locate :: proc(disk: Disk, current: Epoch, cursor: Cursor) -> (place: Place, status: Status) {
	ids: [dynamic]Cursor
	defer delete(ids)
	place.retired = cursor.epoch != current
	status = list_segments(disk, cursor.epoch, &ids)
	if status == .Missing {
		return {}, .Wrong_Epoch if place.retired else .Corrupt
	}
	if status != .Ok {
		return {}, status
	}
	if cursor.position < ids[0].position {
		return {}, .Stale
	}
	index := len(ids) - 1
	for index > 0 && ids[index].position > cursor.position {
		index -= 1
	}
	place.segment = ids[index]
	place.last = index == len(ids) - 1
	return place, .Ok
}

@(private)
tail_status :: proc(place: Place, status: Status) -> Status {
	#partial switch status {
	case .End:
		if place.last {
			return .Ended if place.retired else .End
		}
		return .Corrupt
	case .Incomplete:
		return .Incomplete if place.last && !place.retired else .Corrupt
	}
	return status
}

reader_open :: proc(r: ^Reader, disk: Disk, cursor: Cursor) -> (status: Status) {
	if cursor.epoch == {} || cursor.position == 0 {
		return .Invalid
	}
	r.disk = disk
	r.cursor = cursor
	r.taken = 0
	r.info = describe(disk) or_return
	place := locate(disk, r.info.epoch, cursor) or_return
	r.info.epoch = cursor.epoch
	r.segment = place.segment
	file, segment, opened := open_segment(disk, r.info, r.segment.position, .Read, &r.scope)
	if opened != .Ok {
		return .Corrupt if opened == .Missing else opened
	}
	defer disk.close(disk.state, file)
	buffer: [dynamic]u8
	defer delete(buffer)
	for position := r.segment.position; position < cursor.position; position += 1 {
		_, next_offset, frame_status := read_frame(disk, file, segment.header + r.taken, segment.size, position, &buffer)
		if frame_status != .Ok {
			ended := tail_status(place, frame_status)
			return .Ahead if ended == .End || ended == .Ended else ended
		}
		r.taken = next_offset - segment.header
	}
	return .Ok
}

reader_next :: proc(r: ^Reader, buffer: ^[dynamic]u8) -> (record: Record, status: Status) {
	current := describe(r.disk) or_return
	place := locate(r.disk, current.epoch, r.cursor) or_return
	if place.segment != r.segment {
		if place.segment.position != r.cursor.position {
			return {}, .Corrupt
		}
		r.segment = place.segment
		r.taken = 0
	}
	file, segment, opened := open_segment(r.disk, r.info, r.segment.position, .Read, &r.scope)
	if opened != .Ok {
		return {}, .Corrupt if opened == .Missing else opened
	}
	defer r.disk.close(r.disk.state, file)
	db, next_offset, frame_status := read_frame(r.disk, file, segment.header + r.taken, segment.size, r.cursor.position, buffer)
	if frame_status != .Ok {
		return {}, tail_status(place, frame_status)
	}
	record = {r.cursor, db, buffer[:]}
	r.taken = next_offset - segment.header
	r.cursor.position += 1
	return record, .Ok
}

read :: proc(disk: Disk, cursor: Cursor, buffer: ^[dynamic]u8) -> (record: Record, status: Status) {
	r: Reader
	defer reader_close(&r)
	reader_open(&r, disk, cursor) or_return
	return reader_next(&r, buffer)
}

read_scope :: proc(disk: Disk, cursor: Cursor, out: ^[dynamic]u8) -> (info: Epoch_Info, status: Status) {
	r: Reader
	defer reader_close(&r)
	reader_open(&r, disk, cursor) or_return
	if resize(out, len(r.scope)) != nil {
		return {}, .IO
	}
	copy(out[:], r.scope[:])
	return r.info, .Ok
}
