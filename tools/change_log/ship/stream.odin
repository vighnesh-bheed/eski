package ship

import "core:fmt"
import "core:sys/linux"
import "../../../src/changelog"

stream :: proc(out: linux.Fd, reader: ^changelog.Reader, directory: ^changelog.Directory, limit: u64) -> (status: changelog.Status) {
	buffer: [dynamic]u8
	defer delete(buffer)
	for taken in 0 ..< limit {
		record: changelog.Record
		if directory != nil {
			record = changelog.directory_reader_next(directory, reader, &buffer) or_return
		} else {
			record = changelog.reader_next(reader, &buffer) or_return
		}
		if taken == 0 && record.db >= 0 {
			db := fmt.tprintf("%d", record.db)
			write_all(out, transmute([]u8)fmt.tprintf("*2\r\n$6\r\nSELECT\r\n$%d\r\n%s\r\n", len(db), db)) or_return
		}
		write_all(out, record.payload) or_return
	}
	return .Ok
}
