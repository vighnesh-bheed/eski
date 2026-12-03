package vsettype

import "core:fmt"
import "core:os"
import "core:testing"
import lbl "../label"

GOLDEN_DIR :: "test/vectorset/fixtures/"

golden_read :: proc(t: ^testing.T, file: string) -> []u8 {
	data, err := os.read_entire_file(fmt.tprintf("%s%s", GOLDEN_DIR, file), context.allocator)
	testing.expectf(t, err == nil, "the fixture %s is read from the repository root, got %v", file, err)
	return data
}

Golden :: struct {
	name:  string,
	file:  string,
	mode:  u8,
	width: int,
}

GOLDEN_CORE := [?]Golden {
	{"graph q8", "v2-graph-q8.bin", 0, 2},
	{"graph bin", "v2-graph-bin.bin", 0, 2},
	{"graph reduce", "v2-graph-reduce.bin", 0, 2},
	{"graph padded", "v2-graph-padded.bin", 0, 2},
	{"view flat", "v2-view-flat.bin", 1, 2},
}

Golden_Part :: struct {
	label: lbl.Id,
	owner: Owner,
	file:  string,
}

GOLDEN_PARTS := [?]Golden_Part {
	{0, 0, "v2-part-0-0.bin"},
	{0, 3, "v2-part-0-3.bin"},
	{0, 5, "v2-part-0-5.bin"},
	{1, 0, "v2-part-1-0.bin"},
	{1, 3, "v2-part-1-3.bin"},
	{1, 5, "v2-part-1-5.bin"},
	{2, 0, "v2-part-2-0.bin"},
	{2, 3, "v2-part-2-3.bin"},
	{2, 5, "v2-part-2-5.bin"},
	{3, 0, "v2-part-3-0.bin"},
	{3, 3, "v2-part-3-3.bin"},
	{3, 5, "v2-part-3-5.bin"},
	{4, 0, "v2-part-4-0.bin"},
	{4, 3, "v2-part-4-3.bin"},
	{4, 5, "v2-part-4-5.bin"},
}

GOLDEN_V1 := [?]string {
	"v1-dump-q8.bin",
	"v1-dump-fp32.bin",
	"v1-dump-bin.bin",
	"v1-dump-reduce.bin",
}

dump_len :: proc(b: []u8, at: ^int) -> u64 {
	x := b[at^]
	switch x >> 6 {
	case 0:
		at^ += 1
		return u64(x & 0x3F)
	case 1:
		v := u64(x & 0x3F) << 8 | u64(b[at^ + 1])
		at^ += 2
		return v
	}
	n := 4 if x == 0x80 else 8
	v: u64
	for i in 0 ..< n {
		v = v << 8 | u64(b[at^ + 1 + i])
	}
	at^ += 1 + n
	return v
}

dump_module_payload :: proc(b: []u8) -> (id: u64, payload: []u8) {
	at := 1
	id = dump_len(b, &at)
	dump_len(b, &at)
	n := int(dump_len(b, &at))
	return id, b[at:][:n]
}
