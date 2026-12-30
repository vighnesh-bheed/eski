package main

import "core:fmt"
import "core:sys/linux"
import "../../src/changelog"
import "ship"

open_copy :: proc(path: string, manifest: ^ship.Manifest) -> changelog.Directory {
	target := open_directory(path)
	if status := ship.manifest_load(&target, manifest); status != .Ok {
		fail(status, path)
	}
	return target
}

run_verify :: proc(path: string) {
	manifest, later: ship.Manifest
	target := open_copy(path, &manifest)
	files, damaged := 0, 0
	for &section in manifest.sections {
		for entry in section.entries {
			files += 1
			status := ship.entry_check(&target, &section, entry)
			if status == .Ok {
				continue
			}
			ship.manifest_destroy(&later)
			if ship.manifest_load(&target, &later) == .Ok && !ship.manifest_lists(&later, section.info.epoch, entry) {
				continue
			}
			damaged += 1
			fmt.eprintfln("%s: %v", ship.object_name({entry.kind, {section.info.epoch, entry.first}}), status)
		}
	}
	fmt.printfln("files=%d damaged=%d", files, damaged)
	if damaged > 0 {
		linux.exit_group(1)
	}
}

run_status :: proc(path: string) {
	manifest: ship.Manifest
	open_copy(path, &manifest)
	ranges: [dynamic]ship.Range
	ship.manifest_ranges(manifest, &ranges)
	for range in ranges {
		section := ship.manifest_section(&manifest, range.epoch)
		fmt.printfln("epoch=%s state=%s from=%d to=%d", epoch_text(range.epoch), ship.STATE_NAMES[section.state], range.first, range.last)
	}
	files := 0
	bytes: i64
	forget: u64
	for section in manifest.sections {
		for entry in section.entries {
			files += 1
			bytes += entry.size
			if entry.kind == .Snapshot {
				forget = entry.forget
			}
		}
	}
	fmt.printfln("files=%d bytes=%d forget=%d", files, bytes, forget)
}
