package simulation

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import engine "../../src"
import log "../../src/changelog"
import "../../src/vmath"

VISIBLE :: linux.Fd(1)
HIDDEN :: linux.Fd(2)
OPERATOR :: linux.Fd(3)

LABEL_STEPS :: 20
OWNER_STEPS :: 26
CUT_WRITES :: 16
QUOTA_VALUES :: 6

FORGOTTEN_USER :: "forgotten-user"
FORGOTTEN_DATA :: "forgotten-data"

Scoped_Batch :: struct {
	db: i32,
	forget: u64,
	payload: string,
}

Scoped_Run :: struct {
	disk: Disk_Model,
	owners: bool,
	flags: u8,
	step: int,
	cut_step: int,
	cut_after: int,
	batches: [dynamic]Scoped_Batch,
	states: map[u64]string,
	forget: u64,
	covered: u64,
	expiring: bool,
	failed: bool,
}

scoped_run: Scoped_Run

scoped_pick :: proc(count: int) -> int {
	return int(vmath.rng_next(&network_rng) % u64(count))
}

scoped_status :: proc(status: log.Status) {
	require(status == .Ok || status == .IO && scoped_run.disk.dead, "only the power cut stops the change log")
	scoped_run.failed = status != .Ok
}

on_scoped_batch :: proc(db: i32, bytes: []u8) {
	if scoped_run.failed {
		return
	}
	trace("scoped batch position=%d db=%d bytes=%q", len(scoped_run.batches) + 1, db, string(bytes))
	append(&scoped_run.batches, Scoped_Batch{db, scoped_run.forget, strings.clone(string(bytes))})
	marker := log.access_marker(scoped_run.flags) if db == -1 else ""
	scoped_status(engine.change_log_capture(&restart_writer, db, transmute([]u8)cat(marker, string(bytes))))
	scoped_run.forget = engine.access_forget_seq
}

scoped_send :: proc(fd: linux.Fd, input: string) {
	links[fd].input = transmute([]u8)input
	packet(fd, {.IN}, max(int))
	require(len(links[fd].input) == 0, "one packet is read in one event")
	if engine.simulation_pending(fd) {
		packet(fd, {.OUT}, max(int))
	}
	require(!engine.simulation_pending(fd), "a reply held for the append-only file leaves with the next writable event")
}

scoped_as :: proc(label, owner: string, args: ..string) -> string {
	words := make([dynamic]string, context.temp_allocator)
	append(&words, "LABEL", "AS", label)
	if scoped_run.owners && owner == "" {
		append(&words, "SHARED")
	} else if scoped_run.owners {
		append(&words, "OWNER", owner)
	}
	append(&words, ..args)
	return resp(..words[:])
}

scoped_quota :: proc(limit: ..string) -> string {
	words := make([dynamic]string, context.temp_allocator)
	if scoped_run.owners {
		append(&words, "OWNERS", "QUOTA", "visible")
	} else {
		append(&words, "LABEL", "QUOTA", "U")
	}
	append(&words, ..limit)
	return scoped_as("S", "", ..words[:])
}

scoped_view :: proc() -> string {
	values := cat(resp("GET", "counter"), resp("GET", "report"), resp("GET", "session"), resp("PEXPIRETIME", "session"), resp("HGETALL", "doc"),
	              resp("VSIM", "vectors", "VALUES", "3", "1", "1", "1", "WITHSCORES"), resp("SELECT", "2"), resp("GET", "elsewhere"), resp("SELECT", "0"))
	whole := cat(scoped_as("S", "", "DEBUG", "DIGEST"), scoped_as("S", "", "DEBUG", "DIGEST-SCOPES"))
	if scoped_run.owners {
		whole = cat(scoped_as("S", FORGOTTEN_USER, "GET", "key"), scoped_as("S", FORGOTTEN_USER, "HGETALL", "doc"), whole)
	}
	view := make([dynamic]u8, context.temp_allocator)
	for fd in ([?]linux.Fd{VISIBLE, HIDDEN, OPERATOR}) {
		scoped_send(fd, whole if fd == OPERATOR else values)
		append(&view, ..links[fd].output[:])
		clear(&links[fd].output)
	}
	append(&view, ..transmute([]u8)fmt.tprintf("forgets=%d", engine.access_forget_seq))
	return string(view[:])
}

scoped_begin_step :: proc() -> bool {
	if scoped_run.failed {
		return false
	}
	if scoped_run.step == scoped_run.cut_step {
		scoped_run.disk.fault = .Power
		scoped_run.disk.fault_after = scoped_run.cut_after
	}
	scoped_run.step += 1
	return true
}

scoped_end_step :: proc() {
	next := u64(len(scoped_run.batches)) + 1
	view := scoped_view()
	require(u64(len(scoped_run.batches)) + 1 == next, "reading records nothing")
	if before, seen := scoped_run.states[next]; seen {
		require(before == view, "a step without a record leaves every reply as it was")
	} else {
		scoped_run.states[next] = strings.clone(view)
	}
	free_all(context.temp_allocator)
}

scoped_step :: proc(fd: linux.Fd, input, expected, property: string) {
	if !scoped_begin_step() {
		return
	}
	scoped_send(fd, input)
	expect_output(fd, expected, property)
	scoped_end_step()
}

scoped_expire :: proc() {
	if !scoped_begin_step() {
		return
	}
	scoped_run.expiring = true
	advance(6_000_000)
	engine.simulation_cron()
	scoped_send(VISIBLE, resp("GET", "session"))
	expect_output(VISIBLE, "$-1\r\n", "the virtual clock expires a scoped key")
	scoped_end_step()
	scoped_run.expiring = scoped_run.failed
}

scoped_limit :: proc() {
	if !scoped_begin_step() {
		return
	}
	scoped_send(OPERATOR, scoped_quota())
	lines := strings.split(string(links[OPERATOR].output[:]), "\r\n", context.temp_allocator)
	require(len(lines) == 4 && len(lines[2]) > 1, "a quota answers its limit and the bytes in use")
	used, parsed := strconv.parse_int(lines[2][1:], 10)
	require(parsed && used > 0, "the visible scope uses memory")
	clear(&links[OPERATOR].output)
	scoped_send(OPERATOR, scoped_quota("LIMIT", fmt.tprintf("%d", used + 1000)))
	expect_output(OPERATOR, "+OK\r\n", "the operator limits the visible scope")
	scoped_end_step()
}

scoped_forget :: proc(name: string, sequence: int) {
	if !scoped_begin_step() {
		return
	}
	scoped_send(OPERATOR, scoped_as("S", "", "OWNERS", "FORGET", name))
	got := string(links[OPERATOR].output[:])
	trace("reply fd=%d got=%q", OPERATOR, got)
	require(strings.has_suffix(got, cat(bulk("sequence"), integer(sequence))), "a forget answers its sequence number")
	clear(&links[OPERATOR].output)
	scoped_end_step()
}

scoped_holds :: proc(text: string) -> bool {
	for &node in scoped_run.disk.inodes {
		if strings.contains(string(node.bytes[:]), text) || strings.contains(string(node.durable[:]), text) {
			return true
		}
	}
	return false
}

scoped_cover :: proc() {
	if !scoped_begin_step() {
		return
	}
	require(scoped_holds(FORGOTTEN_DATA), "the log holds the forgotten data until the append-only file covers the forget")
	scoped_run.covered = engine.access_forget_seq
	scoped_status(log.drop_forgotten(&restart_writer, scoped_run.covered))
	require(scoped_run.failed || !scoped_holds(FORGOTTEN_DATA), "a covered forget leaves none of the data on the disk")
	scoped_end_step()
}

scoped_workload :: proc() {
	scoped_step(HIDDEN, resp("SET", "counter", "50"), "+OK\r\n", "the hidden scope writes a string")
	scoped_step(VISIBLE, resp("SET", "counter", "5"), "+OK\r\n", "the visible scope writes the same name")
	scoped_step(HIDDEN, resp("HSET", "doc", "title", "beta"), ":1\r\n", "the hidden scope writes a hash")
	scoped_step(VISIBLE, cat(resp("MULTI"), resp("INCR", "counter"), resp("HSET", "doc", "title", "alpha"), resp("EXEC")),
	            "+OK\r\n+QUEUED\r\n+QUEUED\r\n*2\r\n:6\r\n:1\r\n", "the visible scope commits a transaction")
	scoped_step(HIDDEN, resp("VADD", "vectors", "VALUES", "3", "1", "2", "3", "a"), ":1\r\n", "the hidden scope adds a vector")
	scoped_step(VISIBLE, resp("VADD", "vectors", "VALUES", "3", "3", "2", "1", "a"), ":1\r\n", "the visible scope adds the same element")
	scoped_step(OPERATOR, scoped_as("S", "hidden", "SET", "report", "draft"), "+OK\r\n", "a report starts at the high label")
	scoped_step(OPERATOR, scoped_as("S", "hidden", "LABEL", "DECLASSIFY", "report", "U"), "+OK\r\n", "the report moves to the low label")
	scoped_step(VISIBLE, cat(resp("SELECT", "2"), resp("SET", "elsewhere", "1"), resp("SELECT", "0")), "+OK\r\n+OK\r\n+OK\r\n", "a write lands in another database")
	scoped_step(VISIBLE, resp("SET", "session", "token", "PX", "5000000"), "+OK\r\n", "a scoped key gets a deadline")
	scoped_expire()
	scoped_limit()
	for i in 0 ..< QUOTA_VALUES {
		value := strings.repeat("x", 400, context.temp_allocator)
		scoped_step(VISIBLE, resp("SET", fmt.tprintf("value-%d", i), value), "+OK\r\n", "a write under a quota evicts what it needs")
	}
	require(scoped_run.failed || engine.stat_evicted_keys > 0, "the quota evicted keys")
	if !scoped_run.owners {
		scoped_step(OPERATOR, scoped_quota("LIMIT", "0"), "+OK\r\n", "the operator removes the quota")
		scoped_step(VISIBLE, resp("SET", "counter", "7"), "+OK\r\n", "the visible scope writes again")
		return
	}
	scoped_step(OPERATOR, scoped_as("U", FORGOTTEN_USER, "SET", "key", FORGOTTEN_DATA), "+OK\r\n", "another user stores a string")
	scoped_step(OPERATOR, scoped_as("S", FORGOTTEN_USER, "HSET", "doc", "title", FORGOTTEN_DATA), ":1\r\n", "another user stores a hash")
	scoped_forget(FORGOTTEN_USER, 1)
	scoped_step(VISIBLE, resp("SET", "counter", "7"), "+OK\r\n", "the visible scope writes after the forget")
	scoped_cover()
	scoped_step(OPERATOR, scoped_as("U", FORGOTTEN_USER, "SET", "key", "new"), "+OK\r\n", "the forgotten user returns")
	scoped_forget("unknown-user", 2)
	scoped_step(VISIBLE, resp("SET", "counter", "8"), "+OK\r\n", "the visible scope writes after the second forget")
}

scoped_retained :: proc(seam: log.Disk, epoch: log.Epoch, boundary: u64) {
	cursor, first_status := log.first(seam)
	require(first_status == .Ok && cursor.epoch == epoch && (cursor.position == 1 || scoped_run.covered > 0), "only a covered forget moves the first position")
	buffer, encoded: [dynamic]u8
	names: [dynamic]string
	defer delete(buffer)
	defer delete(encoded)
	defer delete(names)
	for batch in scoped_run.batches[cursor.position - 1:boundary - 1] {
		record, status := log.read(seam, cursor, &buffer)
		require(status == .Ok && record.db == batch.db && string(record.payload) == batch.payload, "every kept record is the batch the engine wrote")
		info, scope_status := log.read_scope(seam, cursor, &encoded)
		require(scope_status == .Ok && info.version == .Scoped && info.flags == scoped_run.flags, "every kept record has a scope")
		scope: log.Scope
		require(log.scope_decode(encoded[:], &scope, &names) == .Ok && scope.flags == scoped_run.flags && scope.forget == batch.forget, "a scope names the last forget before its records")
		levels := scope.names[.Levels]
		require(len(levels) == 2 && levels[0] == "U" && levels[1] == "S", "a scope names the levels of its records")
		cursor.position += 1
	}
	_, ended := log.read(seam, cursor, &buffer)
	require(ended == .End, "the recovered log ends at its boundary")
}

run_scoped_restart :: proc(seed: u64, owners: bool) {
	start_network(seed, true, owners)
	run := &scoped_run
	run.owners = owners
	run.flags = engine.change_log_flags(engine.access_server_mode())
	steps := OWNER_STEPS if owners else LABEL_STEPS
	run.cut_step = scoped_pick(steps)
	run.cut_after = scoped_pick(CUT_WRITES)
	tear := scoped_pick(SECTOR_BYTES)
	limits := log.Limits{i64(200 + scoped_pick(400)), DISK_FILE_BYTES}
	trace("scoped restart owners=%v cut-step=%d cut-after=%d tear=%d segment-bytes=%d", owners, run.cut_step, run.cut_after, tear, limits.segment_bytes)
	for name, i in ([?]string{"visible", "hidden", "operator"}) {
		fd := linux.Fd(i + 1)
		open_link(fd, .Redis)
		scoped_send(fd, resp("AUTH", name, "simulation"))
		expect_output(fd, "+OK\r\n", "a scoped login")
	}
	scoped_send(OPERATOR, scoped_as("S", "", "CONFIG", "SET", "maxmemory-policy", "allkeys-lru"))
	expect_output(OPERATOR, "+OK\r\n", "a quota may evict")

	defer disk_destroy(&run.disk)
	seam := disk_io(&run.disk)
	epoch := make_epoch(seed, 9)
	scope: [dynamic]u8
	defer delete(scope)
	require(engine.change_log_scope_encode(engine.access_server_mode(), &scope) == .Ok, "the server's scope can be recorded")
	defer log.close(&restart_writer)
	require(log.begin_scoped(&restart_writer, seam, epoch, limits, scope[:]) == .Ok, "a scoped epoch is durable")
	engine.change_log_active = true
	engine.simulation_capture(on_scoped_batch)
	scoped_end_step()
	scoped_workload()
	require(run.failed || run.step == steps, "a run without a power cut reaches its last step")
	engine.simulation_capture(nil)
	engine.change_log_active = false

	submitted := u64(len(run.batches)) + 1
	lower := restart_writer.next.position
	log.close(&restart_writer)
	disk_crash(&run.disk, tear)
	require(log.recover(&restart_writer, seam, limits) == .Ok, "the scoped log recovers its last whole record")
	boundary := restart_writer.next.position
	trace("scoped boundary=%d synced=%d submitted=%d covered=%d", boundary, lower, submitted, run.covered)
	require(lower <= boundary && boundary <= submitted, "the recovered log ends between the synced and the submitted position")
	scoped_retained(seam, epoch, boundary)
	if run.covered > 0 {
		require(log.drop_forgotten(&restart_writer, run.covered) == .Ok && !scoped_holds(FORGOTTEN_DATA), "a drop that the power cut stopped can be finished")
	}

	engine.simulation_clear()
	marker := log.access_marker(run.flags)
	for batch in run.batches[:boundary - 1] {
		database := resp("SELECT", fmt.tprintf("%d", batch.db)) if batch.db >= 0 else ""
		require(engine.simulation_aof_replay(-1, transmute([]u8)cat(marker, database, batch.payload)) == .Loaded, "the append-only loader accepts every kept record")
		free_all(context.temp_allocator)
	}
	require(scoped_view() == run.states[submitted if run.expiring else boundary], "every scope sees the state of the recovered position")
}
