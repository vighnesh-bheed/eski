package ship

import "../../../src/changelog"
import "../../../src/rdb"

@(private)
SNAPSHOT_MAGIC :: "REDIS"

@(private)
SNAPSHOT_MAGIC_SIZE :: 9

read_anchor :: proc(r: ^rdb.Reader, record: ^[dynamic]u8) -> (anchor: changelog.Anchor, status: changelog.Status) {
	magic, got := rdb.take(r, SNAPSHOT_MAGIC_SIZE)
	if !got || string(magic[:len(SNAPSHOT_MAGIC)]) != SNAPSHOT_MAGIC {
		return {}, .Corrupt
	}
	clear(record)
	for rdb.get_type(r) == rdb.OPCODE_AUX {
		name, named := rdb.get_string(r, 0)
		value, valued := rdb.get_string(r, 1)
		if !named || !valued {
			return {}, .Corrupt
		}
		if string(name) != changelog.ANCHOR_FIELD {
			continue
		}
		if len(record) > 0 || len(value) == 0 {
			return {}, .Corrupt
		}
		if resize(record, len(value)) != nil {
			return {}, .IO
		}
		copy(record[:], value)
	}
	if !rdb.ok(r) {
		return {}, .Corrupt
	}
	if len(record) == 0 {
		return {}, .Missing
	}
	return changelog.anchor_decode(record[:])
}
