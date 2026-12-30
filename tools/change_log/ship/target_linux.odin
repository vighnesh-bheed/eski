package ship

import "core:crypto/sha2"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "../../../src/changelog"

LOCK_NAME :: "eski-ship.lock"

@(private)
MANIFEST_NAME :: "eski-ship-manifest"

@(private)
PENDING_NAME :: "eski-ship-manifest-pending"

@(private)
CHUNK_BYTES :: 65_536

Object :: struct {
	kind: Kind,
	cursor: changelog.Cursor,
}

@(private)
OBJECT_PREFIX := [Kind]string {
	.Snapshot = "eski-ship-snapshot-",
	.Log      = "eski-ship-log-",
}

@(private)
OBJECT_SUFFIX := [Kind]string {
	.Snapshot = ".rdb",
	.Log      = ".log",
}

object_name :: proc(object: Object) -> cstring {
	epoch := object.cursor.epoch
	return fmt.ctprintf("%s%s-%016x%s", OBJECT_PREFIX[object.kind], hex_text(epoch[:]), object.cursor.position, OBJECT_SUFFIX[object.kind])
}

@(private)
object_parse :: proc(name: string) -> (object: Object, ok: bool) {
	for prefix, kind in OBJECT_PREFIX {
		id := strings.trim_suffix(strings.trim_prefix(name, prefix), OBJECT_SUFFIX[kind])
		if len(id) != 49 {
			continue
		}
		object.kind = kind
		parse_hex(id[:32], object.cursor.epoch[:]) or_continue
		object.cursor.position = strconv.parse_u64(id[33:], 16) or_continue
		if string(object_name(object)) == name {
			return object, true
		}
	}
	return {}, false
}

@(private)
read_at :: proc(fd: linux.Fd, offset: i64, data: []u8) -> changelog.Status {
	for done := 0; done < len(data); {
		n, err := linux.pread(fd, data[done:], offset + i64(done))
		if err == .EINTR {
			continue
		}
		if err != .NONE || n <= 0 {
			return .IO
		}
		done += n
	}
	return .Ok
}

write_all :: proc(fd: linux.Fd, data: []u8) -> changelog.Status {
	for done := 0; done < len(data); {
		n, err := linux.write(fd, data[done:])
		if err == .EINTR {
			continue
		}
		if err != .NONE || n <= 0 {
			return .IO
		}
		done += n
	}
	return .Ok
}

@(private)
create_file :: proc(directory: linux.Fd, name: cstring) -> (linux.Fd, changelog.Status) {
	fd, err := linux.openat(directory, name, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if err != .NONE {
		return -1, changelog.os_status(err)
	}
	if linux.fchmod(fd, {.IRUSR, .IWUSR}) != .NONE {
		linux.close(fd)
		return -1, .IO
	}
	return fd, .Ok
}

@(private)
write_file :: proc(directory: linux.Fd, name: cstring, data: []u8) -> (status: changelog.Status) {
	fd := create_file(directory, name) or_return
	defer linux.close(fd)
	write_all(fd, data) or_return
	return changelog.sync_fd(fd)
}

@(private)
open_file :: proc(directory: linux.Fd, name: cstring, flags := linux.Open_Flags{}) -> (linux.Fd, i64, changelog.Status) {
	for {
		fd, err := linux.openat(directory, name, flags + {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
		if err != .NONE {
			return -1, 0, changelog.os_status(err)
		}
		st: linux.Stat
		private := changelog.private_file(fd)
		found := linux.fstat(fd, &st) == .NONE
		if private && found {
			return fd, i64(st.size), .Ok
		}
		linux.close(fd)
		if !found || st.nlink != 0 {
			return -1, 0, .Invalid
		}
	}
}

@(private)
remove_file :: proc(directory: linux.Fd, name: cstring) -> changelog.Status {
	err := linux.unlinkat(directory, name, {})
	return .Ok if err == .ENOENT else changelog.os_status(err)
}

@(private)
directory_names :: proc(directory: linux.Fd) -> (names: [dynamic]string, status: changelog.Status) {
	names = make([dynamic]string, context.temp_allocator)
	fd, err := linux.openat(directory, ".", {.DIRECTORY, .CLOEXEC})
	if err != .NONE {
		return names, changelog.os_status(err)
	}
	defer linux.close(fd)
	chunk: [4096]u8
	for {
		n, list_err := linux.getdents(fd, chunk[:])
		if list_err == .EINTR {
			continue
		}
		if list_err != .NONE || n == 0 {
			return names, changelog.os_status(list_err)
		}
		offset := 0
		for entry in linux.dirent_iterate_buf(chunk[:n], &offset) {
			append(&names, strings.clone(linux.dirent_name(entry), context.temp_allocator))
		}
	}
}

manifest_load :: proc(target: ^changelog.Directory, m: ^Manifest) -> (status: changelog.Status) {
	fd, size := open_file(target.fd, MANIFEST_NAME) or_return
	defer linux.close(fd)
	data := make([]u8, min(size, MANIFEST_MAX + 1))
	defer delete(data)
	read_at(fd, 0, data) or_return
	return manifest_parse(data, m)
}

@(private)
manifest_store :: proc(target: ^changelog.Directory, m: Manifest) -> (status: changelog.Status) {
	text := strings.builder_make()
	defer strings.builder_destroy(&text)
	manifest_encode(m, &text)
	remove_file(target.fd, PENDING_NAME) or_return
	write_file(target.fd, PENDING_NAME, text.buf[:]) or_return
	if linux.renameat(target.fd, PENDING_NAME, target.fd, MANIFEST_NAME) != .NONE {
		return .IO
	}
	return changelog.sync_fd(target.fd)
}

@(private)
hash_range :: proc(fd: linux.Fd, hash: ^sha2.Context_256, from, through: i64) -> (status: changelog.Status) {
	chunk: [CHUNK_BYTES]u8 = ---
	for offset := from; offset < through; {
		piece := chunk[:min(through - offset, CHUNK_BYTES)]
		read_at(fd, offset, piece) or_return
		sha2.update(hash, piece)
		offset += i64(len(piece))
	}
	return .Ok
}

@(private)
Object_Writer :: struct {
	object: Object,
	fd: linux.Fd,
	open: bool,
	size: i64,
	checked: i64,
	written: sha2.Context_256,
	reread: sha2.Context_256,
}

@(private)
writer_open :: proc(w: ^Object_Writer, target: ^changelog.Directory, object: Object) -> (status: changelog.Status) {
	w^ = {object = object}
	w.fd = create_file(target.fd, object_name(object)) or_return
	w.open = true
	sha2.init_256(&w.written)
	sha2.init_256(&w.reread)
	return changelog.sync_fd(target.fd)
}

@(private)
writer_close :: proc(w: ^Object_Writer) {
	if w.open {
		linux.close(w.fd)
	}
	w^ = {}
}

@(private)
writer_put :: proc(w: ^Object_Writer, data: []u8) -> (status: changelog.Status) {
	write_all(w.fd, data) or_return
	sha2.update(&w.written, data)
	w.size += i64(len(data))
	return .Ok
}

@(private)
writer_check :: proc(w: ^Object_Writer, target: ^changelog.Directory, most := max(i64)) -> (status: changelog.Status) {
	fd, _ := open_file(target.fd, object_name(w.object)) or_return
	defer linux.close(fd)
	through := w.checked + min(most, w.size - w.checked)
	hash_range(fd, &w.reread, w.checked, through) or_return
	w.checked = through
	return .Ok
}

@(private)
writer_digest :: proc(w: ^Object_Writer) -> (digest: Digest, status: changelog.Status) {
	reread: Digest
	sha2.final(&w.written, digest[:], true)
	sha2.final(&w.reread, reread[:], true)
	return digest, .Ok if digest == reread else .Corrupt
}
