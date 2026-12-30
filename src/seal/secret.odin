package seal

import "core:sys/linux"

KEY_FILE_MAX :: 80

SECRET_PAGE :: 4096

secret_page :: proc "contextless" () -> rawptr {
	page, err := linux.mmap(0, SECRET_PAGE, {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS})
	if err != .NONE {
		return nil
	}
	linux.madvise(page, SECRET_PAGE, .DONTDUMP)
	linux.mlock(page, SECRET_PAGE)
	return page
}

secret_read :: proc "contextless" (path: cstring, out: []u8) -> (size: int, reason: string, err: linux.Errno) {
	fd: linux.Fd
	fd, err = linux.open(path, {.CLOEXEC, .NONBLOCK, .NOCTTY})
	if err != .NONE {
		return 0, "cannot be opened: ", err
	}
	defer linux.close(fd)
	sb: linux.Stat
	if err = linux.fstat(fd, &sb); err != .NONE {
		return 0, "cannot be examined: ", err
	}
	if sb.mode & linux.S_IFMT != linux.S_IFREG {
		return 0, "is not a regular file", .NONE
	}
	if sb.mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} != {} {
		return 0, "can be read or written by its group or by other users; allow its owner only (mode 0400 or 0600)", .NONE
	}
	if sb.uid != linux.geteuid() && sb.uid != 0 {
		return 0, "belongs to another user; it must belong to the user this program runs as, or to root", .NONE
	}
	for size < len(out) {
		got, failed := linux.read(fd, out[size:])
		if failed == .EINTR {
			continue
		}
		if failed != .NONE {
			return 0, "cannot be read: ", failed
		}
		if got <= 0 {
			break
		}
		size += got
	}
	return size, "", .NONE
}

key_file_read :: proc "contextless" (path: cstring, k: ^Key) -> (reason: string, err: linux.Errno) {
	text: [KEY_FILE_MAX]u8
	defer zero(&text, len(text))
	size: int
	size, reason, err = secret_read(path, text[:])
	if reason == "" && !key_parse(text[:size], k) {
		reason = "must hold exactly 64 hexadecimal characters (32 random bytes), optionally followed by one newline"
	}
	return
}
