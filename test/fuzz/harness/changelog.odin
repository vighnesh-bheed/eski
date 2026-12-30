package fuzz_harness

import "core:encoding/endian"
import "core:slice"
import log "../../../src/changelog"
import "../../../src/rdb"
import "../../../tools/change_log/ship"

LOG_SEGMENTS :: 3
LOG_STEPS :: 64

Log_File :: struct {
	name: log.File_Name,
	bytes: [dynamic]u8,
	present: bool,
}

Log_Disk :: struct {
	files: [LOG_SEGMENTS + 1]Log_File,
}

log_disk_io :: proc(disk: ^Log_Disk) -> log.Disk {
	return {
		state = disk,
		list = log_disk_list,
		open = log_disk_open,
		close = proc(state: rawptr, file: log.File) {},
		size = log_disk_size,
		read = log_disk_read,
		write = proc(state: rawptr, file: log.File, offset: i64, data: []u8) -> (int, log.Status) { return 0, .IO },
		truncate = log_disk_truncate,
		sync = proc(state: rawptr, file: log.File) -> log.Status { return .Ok },
		sync_dir = proc(state: rawptr) -> log.Status { return .Ok },
		rename = proc(state: rawptr, from, to: log.File_Name) -> log.Status { return .IO },
		remove = proc(state: rawptr, name: log.File_Name) -> log.Status { return .IO },
	}
}

log_disk_list :: proc(state: rawptr, ids: ^[dynamic]log.Cursor) -> log.Status {
	for &file in (^Log_Disk)(state).files {
		if file.present && file.name.kind == .Segment {
			append(ids, file.name.segment)
		}
	}
	return .Ok
}

log_disk_open :: proc(state: rawptr, name: log.File_Name, mode: log.Open_Mode) -> (log.File, log.Status) {
	for &file, i in (^Log_Disk)(state).files {
		if file.present && file.name == name {
			return log.File(i), .Ok
		}
	}
	return 0, .Missing
}

log_disk_size :: proc(state: rawptr, file: log.File) -> (i64, log.Status) {
	return i64(len((^Log_Disk)(state).files[int(file)].bytes)), .Ok
}

log_disk_read :: proc(state: rawptr, file: log.File, offset: i64, data: []u8) -> (int, log.Status) {
	bytes := (^Log_Disk)(state).files[int(file)].bytes[:]
	expect(offset >= 0 && offset + i64(len(data)) <= i64(len(bytes)), "a change log read leaves its file")
	return copy(data, bytes[offset:]), .Ok
}

log_disk_truncate :: proc(state: rawptr, file: log.File, size: i64) -> log.Status {
	bytes := &(^Log_Disk)(state).files[int(file)].bytes
	expect(size >= 0 && size <= i64(len(bytes)), "a change log truncation grows its file")
	resize(bytes, int(size))
	return .Ok
}

reseal :: proc(data: []u8, start, sum: int) {
	if sum + 4 <= len(data) {
		endian.unchecked_put_u32le(data[sum:], log.crc32c(data[start:sum]))
	}
}

repair_segment :: proc(data: []u8) {
	if len(data) < log.SEGMENT_HEADER_SIZE {
		return
	}
	at := log.SEGMENT_HEADER_SIZE
	if string(data[:8]) == "ESKICS02" {
		length := int(endian.unchecked_get_u32le(data[32:]))
		reseal(data, 0, 36)
		if length > len(data) - 44 {
			return
		}
		reseal(data, 40, 40 + length)
		at = 44 + length
	} else {
		reseal(data, 0, 32)
	}
	for at + log.FRAME_HEADER_SIZE <= len(data) {
		payload := at + log.FRAME_HEADER_SIZE
		length := int(endian.unchecked_get_u32le(data[at + 4:]))
		if length <= len(data) - payload {
			endian.unchecked_put_u32le(data[at + 20:], log.crc32c(data[payload:][:length]))
		}
		reseal(data[at:], 0, 24)
		if length > len(data) - payload {
			return
		}
		at = payload + length
	}
}

take_file :: proc(data: ^[]u8, file: ^Log_File) {
	if len(data) < 2 {
		data^ = nil
		return
	}
	size := min(int(endian.unchecked_get_u16le(data[:2])), len(data) - 2)
	append(&file.bytes, ..data[2:][:size])
	file.present = true
	data^ = data[2 + size:]
}

log_destroy :: proc(disk: ^Log_Disk) {
	for &file in disk.files {
		delete(file.bytes)
	}
}

check_log :: proc(disk: log.Disk, buffer, again, scope: ^[dynamic]u8) {
	start, status := log.first(disk)
	if status != .Ok {
		return
	}
	expect(start.position > 0 && start.epoch != {}, "the first position is not one a reader can use")
	reader: log.Reader
	defer log.reader_close(&reader)
	if log.reader_open(&reader, disk, start) != .Ok {
		return
	}
	names: [dynamic]string
	defer delete(names)
	for _ in 0 ..< LOG_STEPS {
		cursor := reader.cursor
		record, next_status := log.reader_next(&reader, buffer)
		same, read_status := log.read(disk, cursor, again)
		expect(next_status == read_status, "a sequential read and a single read answer differently")
		if next_status != .Ok {
			return
		}
		expect(record.cursor == cursor && len(record.payload) > 0 && record.db >= -1, "a record has impossible fields")
		expect(record.db == same.db && slice.equal(record.payload, same.payload), "a sequential read and a single read return different records")
		info, scoped := log.read_scope(disk, cursor, scope)
		expect(scoped == .Ok && slice.equal(scope[:], reader.scope[:]), "a record's scope depends on how it is read")
		if info.version == .Scoped {
			decoded: log.Scope
			expect(log.scope_decode(scope[:], &decoded, &names) == .Ok && decoded.flags == info.flags, "a readable record has an unreadable scope")
			again_bytes: [dynamic]u8
			expect(log.scope_encode(decoded, &again_bytes) == .Ok && slice.equal(again_bytes[:], scope[:]), "a scope record does not encode to itself")
			delete(again_bytes)
		} else {
			expect(len(scope) == 0, "a plain record has a scope")
		}
	}
}

check_anchor :: proc(data: []u8, repair: bool) {
	bytes := slice.clone(data)
	defer delete(bytes)
	if repair && len(bytes) > 4 {
		reseal(bytes, 0, len(bytes) - 4)
	}
	record: [dynamic]u8
	defer delete(record)
	if anchor, status := log.anchor_decode(bytes); status == .Ok {
		expect(anchor.position > 0 && anchor.info.epoch != {}, "an anchor has a cursor no reader can use")
		expect(log.anchor_encode(anchor, &record) == .Ok && slice.equal(record[:], bytes), "an anchor does not encode to itself")
	}
	reader: rdb.Reader
	rdb.reader_init_mem(&reader, data, false)
	defer rdb.reader_destroy(&reader)
	_, status := ship.read_anchor(&reader, &record)
	expect(status != .IO, "a snapshot in memory fails to be read")
}

fuzz_change_log :: proc(data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	repair := data[0] & 1 == 0
	check_anchor(data[1:], repair)
	decoded: log.Scope
	names: [dynamic]string
	defer delete(names)
	_ = log.scope_decode(data[1:], &decoded, &names)
	disk: Log_Disk
	defer log_destroy(&disk)
	rest := data[1:]
	take_file(&rest, &disk.files[0])
	disk.files[0].name = {kind = .Epoch}
	if repair {
		sum := 24 if len(disk.files[0].bytes) <= 28 else 28
		reseal(disk.files[0].bytes[:], 0, sum)
	}
	for &file, i in disk.files[1:] {
		take_file(&rest, &file)
		if len(file.bytes) < 32 {
			file.present = false
			continue
		}
		id: log.Cursor
		copy(id.epoch[:], file.bytes[8:24])
		id.position = endian.unchecked_get_u64le(file.bytes[24:])
		file.name = {.Segment, id}
		for other in disk.files[1:][:i] {
			if other.present && other.name == file.name {
				file.present = false
			}
		}
		if repair {
			repair_segment(file.bytes[:])
		}
	}
	io := log_disk_io(&disk)
	buffer, again, scope: [dynamic]u8
	defer delete(buffer)
	defer delete(again)
	defer delete(scope)
	check_log(io, &buffer, &again, &scope)
	writer: log.Log
	defer log.close(&writer)
	if log.recover(&writer, io, {65, 1 << 20}) != .Ok {
		return true
	}
	start, status := log.first(io)
	expect(status == .Ok && writer.next.position >= start.position, "a recovered log has no first position")
	_, status = log.read(io, writer.next, &buffer)
	expect(status == .End, "a recovered log does not end at its next position")
	if writer.next.position > start.position {
		_, status = log.read(io, {start.epoch, writer.next.position - 1}, &buffer)
		expect(status == .Ok, "a recovered log has an unreadable last record")
	}
	check_log(io, &buffer, &again, &scope)
	return true
}
