package main

import "core:fmt"
import "core:os"
import "core:sys/linux"
import "../../src/changelog"
import "../../src/seal"
import "ship"

open_directory :: proc(path: string) -> (directory: changelog.Directory) {
	if status := changelog.directory_open(&directory, path); status != .Ok {
		fail(status, path)
	}
	return
}

run_restore :: proc(path, out: string, args: []string) {
	epoch, position: string
	key: ^seal.Key
	snapshot_only := false
	for i := 0; i < len(args); i += 1 {
		if args[i] == "--snapshot-only" {
			snapshot_only = true
			continue
		}
		if i + 1 == len(args) {
			usage()
		}
		switch args[i] {
		case "--epoch":
			epoch = args[i + 1]
		case "--position":
			position = args[i + 1]
		case "--seal-key-file":
			key = seal_key(args[i + 1])
		case:
			usage()
		}
		i += 1
	}
	if (epoch == "") != (position == "") {
		usage()
	}
	if os.exists(out) {
		fmt.eprintfln("%s exists", out)
		linux.exit_group(1)
	}
	manifest: ship.Manifest
	target := open_copy(path, key, &manifest)
	cursor: changelog.Cursor
	if epoch != "" {
		cursor = parse_cursor(epoch, position)
	} else {
		ranges: [dynamic]ship.Range
		ship.manifest_ranges(manifest, &ranges)
		if len(ranges) == 0 {
			fmt.eprintfln("%s holds no snapshot yet", path)
			linux.exit_group(1)
		}
		newest := ranges[len(ranges) - 1]
		cursor = {newest.epoch, newest.last}
	}
	r := ship.Restore{target = &target}
	status := ship.restore_find(&r, &manifest, cursor.epoch, cursor.position)
	if status != .Ok {
		fail(status, fmt.tprintf("epoch %s position %d", epoch_text(cursor.epoch), cursor.position))
	}
	if snapshot_only {
		r.position = r.snapshot.first
	}
	if status = ship.restore_check(&r); status != .Ok {
		fail(status, string(ship.object_name(r.object)))
	}
	status = ship.restore_snapshot(&r, out) if snapshot_only else ship.restore_log(&r, out)
	if status != .Ok {
		fail(status, out)
	}
	print_settings(r.anchor.info, r.anchor.scope, fmt.tprintf(" epoch=%s position=%d", epoch_text(cursor.epoch), r.position))
}
