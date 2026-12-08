package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

REFUSE_SLACK :: 1 << 20

process_kib :: proc(name: string) -> int {
	data, err := os.read_entire_file("/proc/self/status", context.allocator)
	check(err == nil, "read the process status")
	defer delete(data)
	text := string(data)
	at := strings.index(text, name)
	check(at >= 0, "process status names the figure")
	rest := strings.trim_left(text[at + len(name):], ": \t")
	end := strings.index_any(rest, " \n")
	value, ok := strconv.parse_int(rest[:end])
	check(ok && value > 0, "process status figure is a positive count")
	return value
}

limit_lower :: proc(kind: linux.RLimit_Kind, bytes: int) -> linux.RLimit {
	old: linux.RLimit
	check(linux.getrlimit(kind, &old) == .NONE, "read the resource limit")
	lowered := linux.RLimit{cur = uint(bytes), max = old.max}
	check(linux.setrlimit(kind, &lowered) == .NONE, "lower the resource limit")
	return old
}

limit_restore :: proc(kind: linux.RLimit_Kind, old: linux.RLimit) {
	restored := old
	if linux.setrlimit(kind, &restored) != .NONE {
		linux.exit_group(3)
	}
}

mappings_empty :: proc() -> bool {
	return db_used_memory == 0 && storage_slab_virtual == 0 && storage_slab_writable == 0 && storage_metadata_owned == 0 && storage_metadata_virtual == 0 && storage_metadata_writable == 0 && slab_dirty_runs == 0 && slab_zero_slabs == 0
}

refuse_fresh :: proc(name: string, kind: linux.RLimit_Kind, bytes: int) {
	s: Slab
	old := limit_lower(kind, bytes)
	first := slab_alloc(&s, 64)
	second := slab_alloc(&s, 4096)
	limit_restore(kind, old)
	check(first == 0 && second == 0, "a slab that cannot be set up refuses the allocation")
	check(s == Slab{} && mappings_empty(), "a refused first allocation leaves no mapping and no byte count behind")
	off := slab_alloc(&s, 64)
	check(off != 0 && s.live == 64 && db_used_memory == 64 && storage_slab_virtual == SLAB_RESERVE && storage_metadata_owned == SLAB_PAGE, "the same slab allocates once the limit is lifted")
	slab_ptr(&s, off)[63] = 0x5A
	slab_free(&s, off, 64)
	slab_detach(&s)
	check(s == Slab{} && mappings_empty(), "the recovered slab releases every mapping")
	fmt.printf("PASS refuse %s checks=%d\n", name, checks)
}

refuse_growth :: proc() {
	s: Slab
	keeper := slab_alloc(&s, 24)
	check(keeper != 0 && s.committed == SLAB_COMMIT_STEP, "the fixture starts with one live cell in an ordinary run")
	slab_ptr(&s, keeper)[0] = 0xA7
	start := SLAB_RESERVE - SLAB_RUN
	storage_slab_writable += start - s.committed
	s.top = start
	s.committed = start
	held := s
	data := process_kib("VmData") << 10
	old := limit_lower(.DATA, data + REFUSE_SLACK)
	refused := slab_alloc(&s, 4096)
	limit_restore(.DATA, old)
	check(refused == 0, "a slab whose descriptors cannot grow refuses a new run")
	check(s.top == held.top && s.live == 24 && db_used_memory == 24 && s.runs == held.runs && s.payload_capacity == held.payload_capacity, "the refused run changes no run, cell or byte count")
	check(slab_metadata_bytes(&s) == SLAB_PAGE && storage_metadata_owned == SLAB_PAGE, "the refused run commits no descriptor page")
	check(slab_ptr(&s, keeper)[0] == 0xA7 && slab_alloc(&s, 24) != 0, "the run that was already live keeps serving its class")
	off := slab_alloc(&s, 4096)
	check(off != 0 && int(off) * SLAB_UNIT == start && s.top == SLAB_RESERVE && slab_metadata_bytes(&s) == SLAB_METADATA_RESERVE, "the same run is handed out once the limit is lifted")
	slab_detach(&s)
	check(s == Slab{} && mappings_empty(), "the fixture releases every mapping")
	fmt.printf("PASS refuse growth checks=%d\n", checks)
}

refuse_warm :: proc() {
	s: Slab
	runs := SLAB_COMMIT_STEP / SLAB_RUN - 1
	for _ in 0 ..< runs * (SLAB_RUN / SLAB_MAX) {
		check(slab_alloc(&s, SLAB_MAX) != 0, "the fixture fills its first commit step")
	}
	check(s.top == SLAB_COMMIT_STEP && s.committed == SLAB_COMMIT_STEP, "the fixture has no committed room ahead")
	held := s
	writable := storage_slab_writable
	data := process_kib("VmData") << 10
	old := limit_lower(.DATA, data + REFUSE_SLACK)
	warmed := slab_warm(&s, now_ns() + 1_000_000_000)
	limit_restore(.DATA, old)
	check(!warmed && s == held && storage_slab_writable == writable, "warming that cannot commit memory ahead changes nothing")
	check(slab_warm(&s, now_ns() + 1_000_000_000) && s.committed > SLAB_COMMIT_STEP && s.warm > held.warm, "warming commits and touches memory ahead once the limit is lifted")
	slab_detach(&s)
	check(s == Slab{} && mappings_empty(), "the fixture releases every mapping")
	fmt.printf("PASS refuse warm checks=%d\n", checks)
}

refuse :: proc(name: string) {
	switch name {
	case "reserve":
		refuse_fresh(name, .AS, process_kib("VmSize") << 10 + SLAB_RESERVE / 32)
	case "commit":
		refuse_fresh(name, .DATA, process_kib("VmData") << 10 + REFUSE_SLACK)
	case "metadata":
		refuse_fresh(name, .AS, process_kib("VmSize") << 10 + SLAB_RESERVE + SLAB_COMMIT_STEP)
	case "growth":
		refuse_growth()
	case "warm":
		refuse_warm()
	case:
		check(false, "known refusal fixture")
	}
}
