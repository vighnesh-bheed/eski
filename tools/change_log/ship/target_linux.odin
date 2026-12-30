package ship

import "core:crypto/sha2"
import "core:fmt"
import "core:sys/linux"
import "../../../src/changelog"

@(private)
MANIFEST_NAME :: "eski-ship-manifest"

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
open_file :: proc(directory: linux.Fd, name: cstring) -> (linux.Fd, i64, changelog.Status) {
	for {
		fd, err := linux.openat(directory, name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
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

manifest_load :: proc(target: ^changelog.Directory, m: ^Manifest) -> (status: changelog.Status) {
	fd, size := open_file(target.fd, MANIFEST_NAME) or_return
	defer linux.close(fd)
	data := make([]u8, min(size, MANIFEST_MAX + 1))
	defer delete(data)
	read_at(fd, 0, data) or_return
	return manifest_parse(data, m)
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
