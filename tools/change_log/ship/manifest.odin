package ship

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "../../../src/changelog"

MANIFEST_MAX :: 1 << 20

EPOCHS_MAX :: 1024

ENTRIES_MAX :: 5000

@(private)
LOGS_MAX :: ENTRIES_MAX - 2

@(private)
LINE_MAX :: 165

#assert((ENTRIES_MAX + EPOCHS_MAX + 2) * LINE_MAX <= MANIFEST_MAX)

@(private)
SIZE_MAX :: i64(1) << 41

@(private)
MANIFEST_FORM :: "eski-ship "

@(private)
MANIFEST_HEAD :: MANIFEST_FORM + "1\n"

Digest :: [sha2.DIGEST_SIZE_256]u8

State :: enum {
	Open,
	Ended,
	Lost,
}

STATE_NAMES := [State]string {
	.Open  = "open",
	.Ended = "ended",
	.Lost  = "lost",
}

Kind :: enum {
	Snapshot,
	Log,
}

Entry :: struct {
	kind: Kind,
	first: u64,
	last: u64,
	size: i64,
	sha256: Digest,
	forget: u64,
}

Section :: struct {
	info: changelog.Epoch_Info,
	state: State,
	entries: [dynamic]Entry,
}

Manifest :: struct {
	sections: [dynamic]Section,
}

Range :: struct {
	epoch: changelog.Epoch,
	first: u64,
	last: u64,
}

manifest_destroy :: proc(m: ^Manifest) {
	for section in m.sections {
		delete(section.entries)
	}
	delete(m.sections)
	m^ = {}
}

hex_text :: proc(data: []u8) -> string {
	return string(hex.encode(data, context.temp_allocator))
}

@(private)
digest_text :: proc(data: []u8) -> string {
	hash: sha2.Context_256
	digest: Digest
	sha2.init_256(&hash)
	sha2.update(&hash, data)
	sha2.final(&hash, digest[:])
	return hex_text(digest[:])
}

manifest_encode :: proc(m: Manifest, out: ^strings.Builder) {
	strings.builder_reset(out)
	strings.write_string(out, MANIFEST_HEAD)
	for section in m.sections {
		epoch := section.info.epoch
		fmt.sbprintf(out, "epoch %s version %d flags %d state %s\n", hex_text(epoch[:]), int(section.info.version), section.info.flags, STATE_NAMES[section.state])
		for entry in section.entries {
			digest := entry.sha256
			if entry.kind == .Log {
				fmt.sbprintf(out, "log %d %d", entry.first, entry.last)
			} else {
				fmt.sbprintf(out, "snapshot %d", entry.first)
			}
			fmt.sbprintf(out, " size %d sha256 %s forget %d\n", entry.size, hex_text(digest[:]), entry.forget)
		}
	}
	fmt.sbprintf(out, "end %s\n", digest_text(out.buf[:]))
}

@(private)
parse_number :: proc(text: string) -> (u64, bool) {
	return strconv.parse_u64(text, 10)
}

@(private)
parse_hex :: proc(text: string, out: []u8) -> bool {
	if len(text) != 2 * len(out) {
		return false
	}
	_, ok := hex.decode_into_buffer(transmute([]u8)text, out)
	return ok
}

@(private)
parse_line :: proc(m: ^Manifest, line: string) -> bool {
	words: [9]string
	count := 0
	rest := line
	for word in strings.split_iterator(&rest, " ") {
		if count == len(words) {
			return false
		}
		words[count] = word
		count += 1
	}
	switch words[0] {
	case "epoch":
		section: Section
		parse_hex(words[1], section.info.epoch[:]) or_return
		section.info.version = changelog.Version(u8(parse_number(words[3]) or_return))
		section.info.flags = u8(parse_number(words[5]) or_return)
		for name, state in STATE_NAMES {
			if name == words[7] {
				section.state = state
			}
		}
		append(&m.sections, section)
	case "snapshot", "log":
		if len(m.sections) == 0 {
			return false
		}
		entry := Entry{kind = .Snapshot}
		entry.first = parse_number(words[1]) or_return
		fields := words[2:]
		if words[0] == "log" {
			entry.kind = .Log
			entry.last = parse_number(words[2]) or_return
			fields = words[3:]
		}
		entry.size = i64(parse_number(fields[1]) or_return)
		parse_hex(fields[3], entry.sha256[:]) or_return
		entry.forget = parse_number(fields[5]) or_return
		append(&m.sections[len(m.sections) - 1].entries, entry)
	}
	return true
}

manifest_parse :: proc(data: []u8, m: ^Manifest) -> changelog.Status {
	text := string(data)
	if strings.has_prefix(text, MANIFEST_FORM) && !strings.has_prefix(text, MANIFEST_HEAD) {
		return .Unsupported
	}
	if len(text) > MANIFEST_MAX {
		return .Corrupt
	}
	for line in strings.split_iterator(&text, "\n") {
		if !parse_line(m, line) {
			return .Corrupt
		}
	}
	if !manifest_valid(m^) {
		return .Corrupt
	}
	again := strings.builder_make()
	defer strings.builder_destroy(&again)
	manifest_encode(m^, &again)
	return .Ok if strings.to_string(again) == string(data) else .Corrupt
}

@(private)
info_valid :: proc(info: changelog.Epoch_Info) -> bool {
	switch info.version {
	case .Plain:
		return info.epoch != {} && info.flags == 0
	case .Scoped:
		return info.epoch != {} && info.flags != 0 && info.flags <= changelog.SCOPE_LABELLED | changelog.SCOPE_OWNERS
	}
	return false
}

@(private)
entry_before :: proc(a, b: Entry) -> bool {
	return a.first < b.first || a.first == b.first && a.kind == .Snapshot && b.kind == .Log
}

@(private)
entry_end :: proc(entry: Entry) -> u64 {
	return entry.last + 1 if entry.kind == .Log else entry.first
}

manifest_valid :: proc(m: Manifest) -> bool {
	if len(m.sections) > EPOCHS_MAX {
		return false
	}
	entries := 0
	covered, forget: u64
	for section, i in m.sections {
		if !info_valid(section.info) || len(section.entries) == 0 || section.state == .Open && i < len(m.sections) - 1 {
			return false
		}
		for other in m.sections[:i] {
			if other.info.epoch == section.info.epoch {
				return false
			}
		}
		entries += len(section.entries)
		if entries > ENTRIES_MAX {
			return false
		}
		if i == 0 {
			covered = section.entries[0].forget
			forget = covered
		}
		owners := section.info.flags & changelog.SCOPE_OWNERS != 0
		next: u64
		based := true
		for entry, k in section.entries {
			if entry.first == 0 || entry.first == max(u64) || entry.size < 1 || entry.size > SIZE_MAX || entry.forget < forget || entry.forget > 0 && !owners {
				return false
			}
			if k > 0 && !entry_before(section.entries[k - 1], entry) {
				return false
			}
			forget = entry.forget
			if entry.kind == .Snapshot {
				if entry.forget != covered || !based && entry.first >= next {
					return false
				}
				based = true
			} else {
				if !based || entry.first < next || entry.last < entry.first || entry.last == max(u64) {
					return false
				}
				based = entry.first == next
			}
			next = max(next, entry_end(entry))
		}
		if !based {
			return false
		}
	}
	return true
}

manifest_ranges :: proc(m: Manifest, out: ^[dynamic]Range) {
	clear(out)
	for section in m.sections {
		next: u64
		based := false
		for entry in section.entries {
			if entry.first > next {
				based = false
			}
			next = max(next, entry_end(entry))
			if entry.kind == .Snapshot && !based {
				based = true
				append(out, Range{epoch = section.info.epoch, first = entry.first})
			}
			if based {
				out[len(out) - 1].last = next
			}
		}
	}
}

manifest_section :: proc(m: ^Manifest, epoch: changelog.Epoch) -> ^Section {
	for &section in m.sections {
		if section.info.epoch == epoch {
			return &section
		}
	}
	return nil
}

section_end :: proc(section: Section) -> (next: u64) {
	for entry in section.entries {
		next = max(next, entry_end(entry))
	}
	return
}

@(private)
since_snapshot :: proc(section: Section) -> (newest: Entry, bytes: i64, logs: int) {
	for entry in section.entries {
		if entry.kind == .Snapshot {
			newest = entry
			bytes = 0
			logs = 0
		} else {
			bytes += entry.size
			logs += 1
		}
	}
	return
}

entry_add :: proc(section: ^Section, entry: Entry) {
	at := len(section.entries)
	for at > 0 && entry_before(entry, section.entries[at - 1]) {
		at -= 1
	}
	inject_at(&section.entries, at, entry)
}

@(private)
entry_find :: proc(section: ^Section, kind: Kind, first: u64) -> ^Entry {
	for &entry in section.entries {
		if entry.kind == kind && entry.first == first {
			return &entry
		}
	}
	return nil
}

manifest_lists :: proc(m: ^Manifest, epoch: changelog.Epoch, entry: Entry) -> bool {
	section := manifest_section(m, epoch)
	return section != nil && entry_find(section, entry.kind, entry.first) != nil
}

@(private)
manifest_trim :: proc(m: ^Manifest) {
	sections := 0
	for &section in m.sections {
		kept := 0
		next: u64
		for entry, k in section.entries {
			if entry.kind == .Log && entry.first != next {
				after := section.entries[k + 1:]
				if len(after) == 0 || after[0].kind == .Log || after[0].first > entry.last {
					continue
				}
			}
			next = max(next, entry_end(entry))
			section.entries[kept] = entry
			kept += 1
		}
		resize(&section.entries, kept)
		if kept == 0 {
			delete(section.entries)
			continue
		}
		m.sections[sections] = section
		sections += 1
	}
	resize(&m.sections, sections)
}

manifest_retain :: proc(m: ^Manifest, limit: i64) -> (dropped: bool) {
	for {
		bytes: i64
		entries, snapshots := 0, 0
		for section in m.sections {
			entries += len(section.entries)
			for entry in section.entries {
				bytes += entry.size
				snapshots += int(entry.kind == .Snapshot)
			}
		}
		if snapshots < 2 || bytes <= limit && entries <= ENTRIES_MAX && len(m.sections) <= EPOCHS_MAX {
			return
		}
		oldest := &m.sections[0].entries
		ordered_remove(oldest, 0 if oldest[0].kind == .Snapshot else 1)
		manifest_trim(m)
		dropped = true
	}
}

manifest_forget :: proc(m: ^Manifest, forget: u64) -> (dropped: bool) {
	for &section in m.sections {
		kept := 0
		for entry in section.entries {
			if entry.forget >= forget {
				section.entries[kept] = entry
				kept += 1
			}
		}
		dropped |= kept < len(section.entries)
		resize(&section.entries, kept)
	}
	manifest_trim(m)
	return
}

@(private)
manifest_lower :: proc(m: ^Manifest, forget: u64) {
	for &section in m.sections {
		for &entry in section.entries {
			entry.forget = min(entry.forget, forget)
		}
	}
}
