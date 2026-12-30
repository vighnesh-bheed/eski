package changelog

Reader :: struct {
	disk: Disk,
	info: Epoch_Info,
	cursor: Cursor,
	segment: Cursor,
	taken: i64,
	scope: [dynamic]u8,
}

reader_close :: proc(r: ^Reader) {
	delete(r.scope)
	r^ = {}
}

@(private)
locate :: proc(disk: Disk, cursor: Cursor) -> (segment: Cursor, last: bool, status: Status) {
	ids: [dynamic]Cursor
	defer delete(ids)
	list_segments(disk, cursor.epoch, &ids) or_return
	if cursor.position < ids[0].position {
		return {}, false, .Stale
	}
	index := len(ids) - 1
	for index > 0 && ids[index].position > cursor.position {
		index -= 1
	}
	return ids[index], index == len(ids) - 1, .Ok
}

reader_open :: proc(r: ^Reader, disk: Disk, cursor: Cursor) -> (status: Status) {
	if cursor.epoch == {} || cursor.position == 0 {
		return .Invalid
	}
	r.disk = disk
	r.cursor = cursor
	r.taken = 0
	r.info = describe(disk) or_return
	if r.info.epoch != cursor.epoch {
		return .Wrong_Epoch
	}
	last: bool
	r.segment, last = locate(disk, cursor) or_return
	file, segment, opened := open_segment(disk, r.info, r.segment.position, .Read, &r.scope)
	if opened != .Ok {
		return .Corrupt if opened == .Missing else opened
	}
	defer disk.close(disk.state, file)
	buffer: [dynamic]u8
	defer delete(buffer)
	for position := r.segment.position; position < cursor.position; position += 1 {
		_, next_offset, frame_status := read_frame(disk, file, segment.header + r.taken, segment.size, position, &buffer)
		#partial switch frame_status {
		case .Ok:
			r.taken = next_offset - segment.header
		case .End:
			return .Ahead if last else .Corrupt
		case .Incomplete:
			return .Incomplete if last else .Corrupt
		case:
			return frame_status
		}
	}
	return .Ok
}

reader_next :: proc(r: ^Reader, buffer: ^[dynamic]u8) -> (record: Record, status: Status) {
	info := describe(r.disk) or_return
	if info.epoch != r.info.epoch {
		return {}, .Wrong_Epoch
	}
	holder, last := locate(r.disk, r.cursor) or_return
	if holder != r.segment {
		if holder.position != r.cursor.position {
			return {}, .Corrupt
		}
		r.segment = holder
		r.taken = 0
	}
	file, segment, opened := open_segment(r.disk, r.info, holder.position, .Read, &r.scope)
	if opened != .Ok {
		return {}, .Corrupt if opened == .Missing else opened
	}
	defer r.disk.close(r.disk.state, file)
	db, next_offset, frame_status := read_frame(r.disk, file, segment.header + r.taken, segment.size, r.cursor.position, buffer)
	if frame_status != .Ok {
		ended := frame_status == .End || frame_status == .Incomplete
		return {}, .Corrupt if ended && !last else frame_status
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
