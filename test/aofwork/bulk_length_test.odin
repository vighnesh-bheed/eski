package aofwork

import "base:runtime"
import "core:strings"
import "core:testing"
import j "../../src"

@(test)
load_bounds_bulk_lengths_before_reading :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	env_init(t)
	defer reset_dir()
	defer j.aof.load_truncated = true
	limit := j.cfg.proto_max_bulk_len
	defer j.cfg.proto_max_bulk_len = limit
	c := new_client(0)

	huge := INCR_OK + "*2\r\n$3\r\nGET\r\n$393328015131\r\nx\r\n"
	dir := write_incr_dir("bulk-huge", huge)
	j.aof.load_truncated = true
	testing.expect_value(t, load_manifest_dir(dir), j.Aof_Load_Outcome.Truncated_Tail)
	testing.expect_value(t, file_size(path_join({dir, "appendonly.aof.1.incr.aof"})), i64(len(INCR_OK)))
	testing.expect_value(t, run(c, "GET", "a"), "$1\r\n1\r\n")

	dir = write_incr_dir("bulk-huge-kept", huge)
	j.aof.load_truncated = false
	testing.expect_value(t, load_manifest_dir(dir), j.Aof_Load_Outcome.Aborted)
	testing.expect_value(t, file_size(path_join({dir, "appendonly.aof.1.incr.aof"})), i64(len(huge)))
	j.aof.load_truncated = true

	dir = write_incr_dir("bulk-huge-not-last", INCR_OK, huge)
	testing.expect_value(t, load_manifest_dir(dir), j.Aof_Load_Outcome.Aborted)
	testing.expect(t, strings.contains(log_text(), "Fatal error: the truncated file is not the last file"))

	value := strings.repeat("x", 2 * 1024 * 1024)
	defer delete(value)
	held := strings.concatenate({INCR_OK, "*3\r\n$3\r\nSET\r\n$1\r\nb\r\n$2097152\r\n", value, "\r\n"})
	defer delete(held)
	j.cfg.proto_max_bulk_len = 1024 * 1024
	dir = write_incr_dir("bulk-above-limit", held)
	testing.expect_value(t, load_manifest_dir(dir), j.Aof_Load_Outcome.Loaded)
	testing.expect_value(t, run(c, "STRLEN", "b"), ":2097152\r\n")
	testing.expect_value(t, file_size(path_join({dir, "appendonly.aof.1.incr.aof"})), i64(len(held)))
}
