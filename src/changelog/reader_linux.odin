package changelog

directory_reader_open :: proc(directory: ^Directory, r: ^Reader, cursor: Cursor) -> Status {
	directory_lock(directory, false) or_return
	defer directory_unlock(directory)
	return reader_open(r, directory_disk(directory), cursor)
}

directory_reader_next :: proc(directory: ^Directory, r: ^Reader, buffer: ^[dynamic]u8) -> (record: Record, status: Status) {
	directory_lock(directory, false) or_return
	defer directory_unlock(directory)
	record, status = reader_next(r, buffer)
	if status == .End {
		status = directory_at_tail(directory)
	}
	return
}

directory_read_scope :: proc(directory: ^Directory, cursor: Cursor, out: ^[dynamic]u8) -> (info: Epoch_Info, status: Status) {
	directory_lock(directory, false) or_return
	defer directory_unlock(directory)
	return read_scope(directory_disk(directory), cursor, out)
}
