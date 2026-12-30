package ship

import "core:crypto/sha2"
import "core:strings"
import "core:sys/linux"
import "../../../src/changelog"
import "../../../src/rdb"
import "../../../src/seal"

@(private)
LOG_FOLDER :: "appendonlydir"

@(private)
LOG_BASE :: "appendonly.aof.1.base.rdb"

@(private)
LOG_CHANGES :: "appendonly.aof.1.incr.aof"

@(private)
LOG_MANIFEST :: "appendonly.aof.manifest"

Restore :: struct {
	target: ^Target,
	section: ^Section,
	snapshot: Entry,
	position: u64,
	object: Object,
	anchor: changelog.Anchor,
	record: [dynamic]u8,
}

restore_find :: proc(r: ^Restore, m: ^Manifest, epoch: changelog.Epoch, position: u64) -> changelog.Status {
	r.section = manifest_section(m, epoch)
	if r.section == nil {
		return .Wrong_Epoch
	}
	ranges: [dynamic]Range
	defer delete(ranges)
	manifest_ranges(m^, &ranges)
	for range in ranges {
		if range.epoch != epoch || position < range.first || position > range.last {
			continue
		}
		for entry in r.section.entries {
			if entry.kind == .Snapshot && entry.first <= position {
				r.snapshot = entry
			}
		}
		r.position = position
		return .Ok
	}
	return .Ahead if position > section_end(r.section^) else .Stale
}

@(private)
object_check :: proc(target: ^Target, object: Object, entry: Entry) -> (status: changelog.Status) {
	fd, size := open_file(target.fd, object_name(object)) or_return
	defer linux.close(fd)
	if size < entry.size {
		return .Corrupt
	}
	hash: sha2.Context_256
	digest: Digest
	sha2.init_256(&hash)
	hash_range(fd, &hash, 0, entry.size) or_return
	sha2.final(&hash, digest[:])
	return .Ok if digest == entry.sha256 else .Corrupt
}

@(private)
snapshot_anchor :: proc(target: ^Target, info: changelog.Epoch_Info, entry: Entry, record: ^[dynamic]u8) -> (anchor: changelog.Anchor, status: changelog.Status) {
	fd, _ := open_file(target.fd, object_name({.Snapshot, {info.epoch, entry.first}})) or_return
	defer linux.close(fd)
	reader: rdb.Reader
	rdb.reader_init_file(&reader, fd, false)
	defer rdb.reader_destroy(&reader)
	opened: seal.File_Reader
	defer seal.reader_destroy(&opened)
	if target.key != nil {
		header := unseal(target, fd, entry.size, .Snapshot) or_return
		seal.reader_init(&opened, fd, entry.size, target.key, header, .Snapshot, .Closed)
		reader.seal = &opened
	}
	anchor = read_anchor(&reader, record) or_return
	return anchor, .Ok if anchor.info == info && anchor.position == entry.first else .Corrupt
}

@(private)
frames_check :: proc(target: ^Target, section: ^Section, entry: Entry) -> (status: changelog.Status) {
	chain := Chain{target = target, section = section, from = entry.first, through = entry.last}
	defer chain_close(&chain)
	reader: changelog.Reader
	defer changelog.reader_close(&reader)
	changelog.reader_open(&reader, chain_disk(&chain), {section.info.epoch, entry.first}) or_return
	start, frame: [dynamic]u8
	defer delete(start)
	defer delete(frame)
	changelog.encode_segment(reader.info, entry.first, reader.scope[:], &start) or_return
	size := i64(len(start))
	for reader.cursor.position <= entry.last {
		record: changelog.Record
		record, status = changelog.reader_next(&reader, &frame)
		if status != .Ok {
			return .Corrupt if status == .End || status == .Incomplete else status
		}
		size += i64(changelog.FRAME_HEADER_SIZE + len(record.payload))
	}
	return .Ok if chain_ends(&chain, size) else .Corrupt
}

entry_check :: proc(target: ^Target, section: ^Section, entry: Entry) -> (status: changelog.Status) {
	object_check(target, {entry.kind, {section.info.epoch, entry.first}}, entry) or_return
	if entry.kind == .Log {
		return frames_check(target, section, entry)
	}
	record: [dynamic]u8
	defer delete(record)
	_, status = snapshot_anchor(target, section.info, entry, &record)
	return
}

restore_check :: proc(r: ^Restore) -> (status: changelog.Status) {
	epoch := r.section.info.epoch
	for entry in r.section.entries {
		if entry.kind == .Snapshot && entry.first != r.snapshot.first {
			continue
		}
		if entry.kind == .Log && (r.position == r.snapshot.first || entry.first >= r.position || entry_end(entry) <= r.snapshot.first) {
			continue
		}
		r.object = {entry.kind, {epoch, entry.first}}
		object_check(r.target, r.object, entry) or_return
	}
	r.object = {.Snapshot, {epoch, r.snapshot.first}}
	r.anchor, status = snapshot_anchor(r.target, r.section.info, r.snapshot, &r.record)
	return
}

@(private)
copy_snapshot :: proc(r: ^Restore, directory: linux.Fd, name: cstring) -> (status: changelog.Status) {
	source, _ := open_file(r.target.fd, object_name({.Snapshot, {r.section.info.epoch, r.snapshot.first}})) or_return
	defer linux.close(source)
	fd := create_file(directory, name) or_return
	defer linux.close(fd)
	defer if status != .Ok {
		remove_file(directory, name)
	}
	chunk: [CHUNK_BYTES]u8 = ---
	if r.target.key != nil {
		header := unseal(r.target, source, r.snapshot.size, .Snapshot) or_return
		opened: seal.File_Reader
		seal.reader_init(&opened, source, r.snapshot.size, r.target.key, header, .Snapshot, .Closed)
		defer seal.reader_destroy(&opened)
		for opened.state == .Open {
			write_all(fd, chunk[:seal.read(&opened, chunk[:])]) or_return
		}
		if opened.state != .End {
			return unseal_status(&opened)
		}
		return changelog.sync_fd(fd)
	}
	for offset := i64(0); offset < r.snapshot.size; {
		piece := chunk[:min(r.snapshot.size - offset, CHUNK_BYTES)]
		read_at(source, offset, piece) or_return
		write_all(fd, piece) or_return
		offset += i64(len(piece))
	}
	return changelog.sync_fd(fd)
}

@(private)
open_parent :: proc(out: string) -> (parent: linux.Fd, name: cstring, status: changelog.Status) {
	path := strings.trim_right(out, "/")
	slash := strings.last_index_byte(path, '/')
	folder := "." if slash < 0 else path[:max(slash, 1)]
	err: linux.Errno
	parent, err = linux.open(strings.clone_to_cstring(folder, context.temp_allocator), {.DIRECTORY, .CLOEXEC})
	return parent, strings.clone_to_cstring(path[slash + 1:], context.temp_allocator), changelog.os_status(err)
}

restore_snapshot :: proc(r: ^Restore, out: string) -> (status: changelog.Status) {
	parent, name := open_parent(out) or_return
	defer linux.close(parent)
	copy_snapshot(r, parent, name) or_return
	defer if status != .Ok {
		remove_file(parent, name)
	}
	return changelog.sync_fd(parent)
}

@(private)
write_changes :: proc(r: ^Restore, folder: linux.Fd) -> (status: changelog.Status) {
	fd := create_file(folder, LOG_CHANGES) or_return
	defer linux.close(fd)
	write_all(fd, transmute([]u8)changelog.access_marker(r.section.info.flags)) or_return
	if r.position > r.snapshot.first {
		chain := Chain{target = r.target, section = r.section, from = r.snapshot.first, through = r.position - 1}
		defer chain_close(&chain)
		reader: changelog.Reader
		defer changelog.reader_close(&reader)
		changelog.reader_open(&reader, chain_disk(&chain), {r.section.info.epoch, r.snapshot.first}) or_return
		status = stream(fd, &reader, nil, r.position - r.snapshot.first)
		if status != .Ok {
			return .Corrupt if status == .End else status
		}
	}
	return changelog.sync_fd(fd)
}

@(private)
make_folder :: proc(parent: linux.Fd, name: cstring) -> (linux.Fd, changelog.Status) {
	if err := linux.mkdirat(parent, name, {.IRUSR, .IWUSR, .IXUSR}); err != .NONE {
		return -1, changelog.os_status(err)
	}
	fd, err := linux.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	return fd, changelog.os_status(err)
}

restore_log :: proc(r: ^Restore, out: string) -> (status: changelog.Status) {
	parent, path := open_parent(out) or_return
	defer linux.close(parent)
	directory := make_folder(parent, path) or_return
	defer linux.close(directory)
	defer if status != .Ok {
		linux.unlinkat(parent, path, {.REMOVEDIR})
	}
	folder := make_folder(directory, LOG_FOLDER) or_return
	defer linux.close(folder)
	defer if status != .Ok {
		for name in ([3]cstring{LOG_BASE, LOG_CHANGES, LOG_MANIFEST}) {
			remove_file(folder, name)
		}
		linux.unlinkat(directory, LOG_FOLDER, {.REMOVEDIR})
	}
	copy_snapshot(r, folder, LOG_BASE) or_return
	write_changes(r, folder) or_return
	files := "file " + LOG_BASE + " seq 1 type b\nfile " + LOG_CHANGES + " seq 1 type i\n"
	write_file(folder, LOG_MANIFEST, transmute([]u8)files) or_return
	changelog.sync_fd(folder) or_return
	changelog.sync_fd(directory) or_return
	return changelog.sync_fd(parent)
}
