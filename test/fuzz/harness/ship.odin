package fuzz_harness

import "core:crypto/sha2"
import "core:fmt"
import "core:strings"
import "../../../tools/change_log/ship"

check_manifest :: proc(m: ^ship.Manifest, ranges: ^[dynamic]ship.Range) {
	expect(ship.manifest_valid(m^), "a manifest is not valid")
	text := strings.builder_make()
	defer strings.builder_destroy(&text)
	ship.manifest_encode(m^, &text)
	again: ship.Manifest
	defer ship.manifest_destroy(&again)
	expect(ship.manifest_parse(text.buf[:], &again) == .Ok, "a manifest does not read what it writes")
	ship.manifest_ranges(m^, ranges)
	expect(len(ranges) >= len(m.sections), "an epoch has nothing to restore")
	for range, i in ranges {
		expect(range.first > 0 && range.first <= range.last, "a range has no positions")
		expect(i == 0 || ranges[i - 1].epoch != range.epoch || ranges[i - 1].last < range.first, "two ranges overlap")
		found: ship.Restore
		expect(ship.restore_find(&found, m, range.epoch, range.first) == .Ok && found.snapshot.first == range.first, "a range does not start at its snapshot")
		expect(ship.restore_find(&found, m, range.epoch, range.last) == .Ok && found.snapshot.first >= range.first && found.snapshot.first <= range.last, "a range does not reach its end")
	}
}

rebase_manifest :: proc(m: ^ship.Manifest, choice: int) -> bool {
	section := &m.sections[len(m.sections) - 1]
	logs := 0
	for entry in section.entries {
		logs = logs + 1 if entry.kind == .Log else 0
	}
	if logs == 0 {
		return false
	}
	log := section.entries[len(section.entries) - 1 - choice % logs]
	position := log.first + 1 + u64(choice) % (log.last - log.first + 1)
	if position == max(u64) {
		return false
	}
	ship.entry_add(section, {kind = .Snapshot, first = position, size = 1, forget = log.forget})
	ship.manifest_forget(m, log.forget)
	return true
}

fuzz_ship_manifest :: proc(data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	text := strings.builder_make()
	defer strings.builder_destroy(&text)
	strings.write_bytes(&text, data[1:])
	if data[0] & 1 == 0 {
		hash: sha2.Context_256
		digest: ship.Digest
		sha2.init_256(&hash)
		sha2.update(&hash, text.buf[:])
		sha2.final(&hash, digest[:])
		fmt.sbprintf(&text, "end %s\n", ship.hex_text(digest[:]))
	}
	m: ship.Manifest
	defer ship.manifest_destroy(&m)
	if ship.manifest_parse(text.buf[:], &m) != .Ok || len(m.sections) == 0 {
		return true
	}
	ranges: [dynamic]ship.Range
	defer delete(ranges)
	check_manifest(&m, &ranges)
	newest := ranges[len(ranges) - 1]
	if rebase_manifest(&m, int(data[0] >> 1)) {
		check_manifest(&m, &ranges)
		rebased := ranges[len(ranges) - 1]
		expect(rebased.epoch == newest.epoch && rebased.last == newest.last, "a new snapshot moves the end of the log")
	}
	for limit := i64(1) << 40; limit > 0; limit >>= 4 {
		ship.manifest_retain(&m, limit)
		check_manifest(&m, &ranges)
		retained := ranges[len(ranges) - 1]
		expect(retained.epoch == newest.epoch && retained.last == newest.last, "retention moves the end of the log")
	}
	return true
}
