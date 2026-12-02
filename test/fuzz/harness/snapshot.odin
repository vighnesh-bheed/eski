package fuzz_harness

import "core:slice"
import lp "../../../src/listpack"
import "../../../src/rdb"

SNAPSHOT_STEPS :: 256

owned_copy :: proc(blob: []u8) -> []u8 {
	return slice.clone(blob)
}

check_ziplist :: proc(blob: []u8) {
	if !rdb.ziplist_check_header(blob) {
		return
	}
	it := rdb.ziplist_iter(blob)
	entry: rdb.Zl_Entry
	for steps := 0; steps <= len(blob) && rdb.ziplist_next(&it, &entry); steps += 1 {
		if !entry.is_int {
			expect(within(entry.str, blob), "a ziplist entry points outside its blob")
		}
	}
}

check_conversion :: proc(blob: []u8, pairs: bool) {
	converted, converted_ok := rdb.ziplist_to_listpack(blob, pairs)
	if converted_ok {
		expect(converted != nil, "a converted ziplist has no listpack")
		size := lp.lp_bytes(converted)
		expect(lp.lp_validate_integrity(converted, u64(size), true, nil, nil), "a converted ziplist is not a valid listpack")
	}
	if converted != nil {
		lp.lp_free(converted)
	}
}

fuzz_snapshot :: proc(data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	reader: rdb.Reader
	rdb.reader_init_mem(&reader, data[1:], data[0] & 1 != 0)
	defer rdb.reader_destroy(&reader)
	for _ in 0 ..< SNAPSHOT_STEPS {
		op := rdb.get_type(&reader)
		if op < 0 {
			break
		}
		switch op % 10 {
		case 0:
			_ = rdb.get_len(&reader)
		case 1:
			_, _, _ = rdb.get_len_enc(&reader)
		case 2:
			_, _ = rdb.get_double_bin(&reader)
		case 3:
			_, _ = rdb.get_double_str(&reader)
		case 4:
			_, _ = rdb.get_ms(&reader)
		case:
			text, good := rdb.get_string(&reader, op % rdb.SCRATCH_SLOTS)
			if !good {
				break
			}
			blob := owned_copy(text)
			switch op % 10 {
			case 5:
				check_ziplist(blob)
			case 6:
				check_conversion(blob, op & 16 != 0)
			case 7:
				_ = rdb.zipmap_validate(blob)
			case 8:
				_ = rdb.lp_validate_dups(blob, op & 16 != 0, 1 + (op >> 5) % 3)
			case 9:
				if len(blob) > 0 {
					_ = lp.lp_validate_integrity(raw_data(blob), u64(len(blob)), true, nil, nil)
				}
			}
			delete(blob)
		}
		if reader.status != .Ok {
			expect(len(rdb.reader_reason(&reader)) > 0 || reader.status == .Short_Read, "a refused snapshot names no reason")
			break
		}
	}
	return true
}
