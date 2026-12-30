package fuzz_harness

import "base:runtime"
import "core:mem"

FUZZ_TARGET :: #config(FUZZ_TARGET, "resp")

Target :: enum {
	Resp,
	Query,
	Json,
	Json_Path,
	Vector_Filter,
	Snapshot,
	Change_Log,
	Ship,
}

TARGET_NAMES := [Target]string {
	.Resp          = "resp",
	.Query         = "query",
	.Json          = "json",
	.Json_Path     = "jsonpath",
	.Vector_Filter = "vfilter",
	.Snapshot      = "snapshot",
	.Change_Log    = "changelog",
	.Ship          = "ship",
}

harness_ready: bool
harness_target: Target
harness_context: runtime.Context
harness_track: mem.Tracking_Allocator

target_named :: proc(name: string) -> (Target, bool) {
	for text, target in TARGET_NAMES {
		if text == name {
			return target, true
		}
	}
	return .Resp, false
}

harness_setup :: proc "c" () {
	if harness_ready {
		return
	}
	context = runtime.default_context()
	#force_no_inline runtime._startup_runtime()
	harness_context = context
	mem.tracking_allocator_init(&harness_track, context.allocator)
	harness_track.bad_free_callback = mem.tracking_allocator_bad_free_callback_panic
	target, known := target_named(FUZZ_TARGET)
	if !known {
		runtime.panic_contextless("unknown fuzz target")
	}
	harness_target = target
	harness_ready = true
}

release_iteration :: proc() {
	backing := harness_track.backing
	for pointer, entry in harness_track.allocation_map {
		mem.free_with_size(pointer, entry.size, backing)
	}
	clear(&harness_track.allocation_map)
	clear(&harness_track.bad_free_array)
	free_all(context.temp_allocator)
}

run_one :: proc(target: Target, data: []u8) -> bool {
	switch target {
	case .Resp:
		return fuzz_resp(data)
	case .Query:
		return fuzz_query(data)
	case .Json:
		return fuzz_json(data)
	case .Json_Path:
		return fuzz_json_path(data)
	case .Vector_Filter:
		return fuzz_vector_filter(data)
	case .Snapshot:
		return fuzz_snapshot(data)
	case .Change_Log:
		return fuzz_change_log(data)
	case .Ship:
		return fuzz_ship_manifest(data)
	}
	return true
}

@(export)
LLVMFuzzerInitialize :: proc "c" (argc: ^i32, argv: ^[^]cstring) -> i32 {
	harness_setup()
	return 0
}

@(export)
LLVMFuzzerTestOneInput :: proc "c" (data: [^]u8, size: uint) -> i32 {
	harness_setup()
	context = harness_context
	context.allocator = mem.tracking_allocator(&harness_track)
	input := data[:size] if size > 0 else []u8{}
	kept := run_one(harness_target, input)
	release_iteration()
	return 0 if kept else -1
}
