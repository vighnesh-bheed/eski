package main

import "core:fmt"
import "core:strings"
import "core:sys/linux"
import "../../src/changelog"
import "../../src/seal"
import "ship"

seal_key :: proc(path: string) -> ^seal.Key {
	key := (^seal.Key)(seal.secret_page())
	if key == nil {
		fail(.IO, path)
	}
	if reason, err := seal.key_file_read(strings.clone_to_cstring(path, context.temp_allocator), key); reason != "" {
		secret_refuse(path, reason, err)
	}
	return key
}

copy_refuse :: proc(target: ^ship.Target, path: string, status: changelog.Status) -> ! {
	if target.refusal != "" {
		secret_refuse(path, target.refusal, .NONE)
	}
	fail(status, path)
}

open_copy :: proc(path: string, key: ^seal.Key, manifest: ^ship.Manifest) -> ship.Target {
	target := ship.Target{directory = open_directory(path), key = key}
	if status := ship.manifest_load(&target, manifest); status != .Ok {
		copy_refuse(&target, path, status)
	}
	return target
}

run_verify :: proc(path: string, key: ^seal.Key) {
	manifest, later: ship.Manifest
	target := open_copy(path, key, &manifest)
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

run_status :: proc(path: string, key: ^seal.Key) {
	manifest: ship.Manifest
	open_copy(path, key, &manifest)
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
