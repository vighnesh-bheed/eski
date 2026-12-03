package main

import "base:intrinsics"
import "core:sync"
import "core:sys/linux"
import ks "keyspace"
import rp "request_parser"
import "sysclock"

Socket_Frame :: struct {
	args: [3][]u8,
	argc: int,
	end:  int,
	slot: ^Cmd_Slot,
}

Socket_Input :: struct {
	fd:       linux.Fd,
	id:       i64,
	buffer:   []u8,
	ready:    sync.Parker,
	done:     bool,
	size:     int,
	err:      linux.Errno,
	complete: bool,
	count:    int,
	frames:   [KEYSPACE_CONN_DEPTH]Socket_Frame,
}

Socket_Batch :: struct {
	inputs:   [16]Socket_Input,
	count:    int,
	bulk_max: i64,
}

Socket_Output :: struct {
	fd:    linux.Fd,
	id:    i64,
	bytes: []u8,
	size:  int,
	err:   linux.Errno,
}

Socket_Output_Stage :: struct {
	outputs: [16]Socket_Output,
	count:   int,
	next:    int,
	settled: int,
}

SOCKET_INPUT_HOLD :: 16
SOCKET_INPUT_SPIN_US :: 8
SOCKET_INPUT_SPIN_TURNS :: 4096
SOCKET_INPUT_WAKE :: 4
SOCKET_OUTPUT_SHARE :: 4
SOCKET_OUTPUT_SPINS :: 32
SOCKET_ORDER_EVENTS :: 128
#assert(SOCKET_ORDER_EVENTS <= 256)

socket_order_clock: u32

socket_input_note :: #force_inline proc "contextless" (c: ^Conn, taken: int) {
	if taken > 1 || taken == 1 && c.rlen != 0 {
		c.input_hold = SOCKET_INPUT_HOLD
	} else if taken == 1 && c.input_hold != 0 {
		c.input_hold -= 1
	}
}

socket_input_prefetch :: proc(db: ^Db, input: ^Socket_Input) {
	if input.count < 2 { return }
	table := db.t[0].groups != 0
	directory := keyspace_records > 0
	if !table && !directory { return }
	ahead: Batch = ---
	ahead.keys, ahead.owned = 0, 0
	for &frame in input.frames[1:input.count] {
		keys := frame.slot.keys
		if keys.first <= 0 { continue }
		last := min(key_range_last(keys, frame.argc), frame.argc - 1)
		for i := int(keys.first); i <= last; i += int(keys.step) {
			key := frame.args[i]
			if ahead.keys < BATCH_AHEAD_KEYS && len(key) <= BATCH_AHEAD_KEY_BYTES {
				batch_prefetch_key(&ahead, db, key, keys.write, table, directory)
				ahead.keys += 1
			}
		}
	}
	if ahead.owned > 0 { keyspace_index_prefetch(ahead.hashes[:ahead.owned]) }
}

socket_input_parse :: proc(input: ^Socket_Input, bulk_max: i64) -> bool {
	at := 0
	input.count = 0
	for input.count < len(input.frames) && at < input.size {
		bytes := input.buffer[at:input.size]
		count, _, valid := rp.read_nonnegative_header(bytes, 0, '*')
		frame := &input.frames[input.count]
		if !valid || count < 1 || count > i64(len(frame.args)) { break }
		scratch := rp.Scratch{args = frame.args[:]}
		parsed := rp.parse_array(bytes, &scratch, {bulk_max = bulk_max, base_offset = at})
		if parsed.kind != .Command || parsed.argc != int(count) { break }
		slot := lookup_entry(frame.args[0])
		if slot == nil { break }
		switch slot.cmd.handler {
		case cmd_get:
			if count != 2 { return false }
		case cmd_set, cmd_hget, cmd_sismember, cmd_zscore:
			if count != 3 { return false }
		case:
			return false
		}
		at += parsed.consumed
		frame.argc, frame.end, frame.slot = parsed.argc, at, slot
		input.count += 1
	}
	return at == input.size && at > 0
}

socket_input_run :: proc(data: rawptr) {
	batch := (^Socket_Batch)(data)
	for &input in batch.inputs[:batch.count] {
		for {
			input.size, input.err = linux.read(input.fd, input.buffer)
			if input.err != .EINTR { break }
		}
		input.count = 0
		complete := input.err == .NONE && input.size > 0 && socket_input_parse(&input, batch.bulk_max)
		input.complete = complete
		socket_input_publish(&input)
		if !complete { break }
	}
}

socket_input_warm :: proc(_: rawptr) {}

socket_input_publish :: #force_inline proc "contextless" (input: ^Socket_Input) {
	intrinsics.atomic_store_explicit(&input.done, true, .Release)
	sync.unpark(&input.ready)
}

socket_input_await :: proc "contextless" (input: ^Socket_Input) {
	if !ks.crowded(&keyspace_pool) {
		limit := mono_now() + SOCKET_INPUT_SPIN_US * mono_ticks_per_us
		for _ in 0 ..< SOCKET_INPUT_SPIN_TURNS {
			if intrinsics.atomic_load_explicit(&input.done, .Acquire) { return }
			if mono_now() >= limit { break }
			intrinsics.cpu_relax()
		}
	}
	sync.park(&input.ready)
}

socket_output_allowed :: proc "contextless" () -> bool {
	return maxmemory_bytes == 0 || u128(mem_used_current()) + u128(keyspace_max_memory) + RBUF_INIT < u128(maxmemory_bytes)
}

socket_output_conn :: proc "contextless" (output: ^Socket_Output) -> ^Conn {
	if output.fd < 0 || int(output.fd) >= len(srv.conns) { return nil }
	c := srv.conns[output.fd]
	if c == nil || c.id != output.id { return nil }
	return c
}

socket_output_hold :: proc(stage: ^Socket_Output_Stage, c: ^Conn) -> bool {
	if stage.count >= len(stage.outputs) || !conn_flush_hold(c) { return false }
	stage.outputs[stage.count] = Socket_Output{fd = c.fd, id = c.id}
	stage.count += 1
	return true
}

socket_output_run :: proc(data: rawptr) {
	stage := (^Socket_Output_Stage)(data)
	for {
		if intrinsics.atomic_load_explicit(&stage.next, .Acquire) >= stage.count { return }
		index := intrinsics.atomic_add_explicit(&stage.next, 1, .Acq_Rel)
		if index >= stage.count { return }
		output := &stage.outputs[index]
		for {
			output.size, output.err = linux.write(output.fd, output.bytes)
			if output.err != .EINTR { break }
		}
		intrinsics.atomic_add_explicit(&stage.settled, 1, .Acq_Rel)
	}
}

socket_output_wait :: proc "contextless" (stage: ^Socket_Output_Stage) {
	for turn := 1; intrinsics.atomic_load_explicit(&stage.settled, .Acquire) < stage.count; turn += 1 {
		if turn % SOCKET_OUTPUT_SPINS == 0 { linux.sched_yield() } else { intrinsics.cpu_relax() }
	}
}

socket_output_settle :: proc(stage: ^Socket_Output_Stage) {
	held := stage.count
	if held == 0 { return }
	count := 0
	for index in 0 ..< held {
		output := stage.outputs[index]
		c := socket_output_conn(&output)
		if c == nil || c.wpos >= c.wlen { continue }
		output.bytes = c.wbuf[c.wpos:c.wlen]
		stage.outputs[count] = output
		count += 1
	}
	stage.count = count
	stage.next = 0
	stage.settled = 0
	if count == 0 { return }
	shared := count > 1 && ks.start_output(&keyspace_pool, socket_output_run, stage, count / SOCKET_OUTPUT_SHARE)
	socket_output_run(stage)
	socket_output_wait(stage)
	for &output in stage.outputs[:count] {
		c := socket_output_conn(&output)
		if c != nil { conn_flush_settle(c, output.size, output.err) }
	}
	if shared { ks.join_output(&keyspace_pool) }
	stage.count = 0
}

socket_input_held :: #force_inline proc "contextless" (event: linux.EPoll_Event) -> bool {
	fd := linux.Fd(u32(event.data.u64))
	if fd < 0 || int(fd) >= len(srv.conns) { return false }
	c := srv.conns[fd]
	return c != nil && c.input_hold != 0
}

socket_input_readable :: proc(event: linux.EPoll_Event) -> ^Conn {
	fd := linux.Fd(u32(event.data.u64))
	id := u32(event.data.u64 >> 32)
	if event.events != {.IN} || fd < 0 || int(fd) >= len(srv.conns) || id == 0 { return nil }
	c := srv.conns[fd]
	if c == nil || u32(c.id) != id || c.input_hold != 0 || c.kind != .Redis || c.tls != nil || c.protected_check ||
	   c.db == nil || c.db.mc != nil || c.close_after || c.held || c.compute != nil || c.blocked != .None ||
	   c.txf != {} || c.ps != {} || c.reply != {} || c.acl_gate || c.mbulk_max == 0 || keyspace_conn_busy(c) ||
	   c.rpos != 0 || c.rlen != 0 || c.need != 0 || c.rcap != RBUF_INIT || c.partial_owner != nil || c.read_eof {
		return nil
	}
	return c
}

socket_input_commit :: proc(input: ^Socket_Input, stage: ^Socket_Output_Stage = nil) {
	c := srv.conns[input.fd]
	if c == nil || c.id != input.id || c.rbuf != raw_data(input.buffer) { store_fatal("socket input ownership invariant") }
	c.atime_ms = max(c.atime_ms, lua_connection_clock())
	if input.err != .NONE && input.err != .EAGAIN {
		conn_close(c)
		return
	}
	if input.err == .NONE {
		stat_reads_processed += 1
		stat_net_input_bytes += i64(input.size)
		c.rlen = input.size
		if input.count > 1 && c.db != nil { socket_input_prefetch(c.db, input) }
	}
	conn_read_finish(c, input.err == .NONE && input.size == 0, input, stage)
}

socket_order_conn :: #force_inline proc "contextless" (event: linux.EPoll_Event) -> ^Conn {
	fd := linux.Fd(u32(event.data.u64))
	id := u32(event.data.u64 >> 32)
	if id == 0 || fd < 0 || int(fd) >= len(srv.conns) { return nil }
	c := srv.conns[fd]
	if c == nil || u32(c.id) != id { return nil }
	return c
}

socket_order_events :: proc(ready: []linux.EPoll_Event) {
	places: [SOCKET_ORDER_EVENTS]u8 = ---
	owners: [SOCKET_ORDER_EVENTS]^Conn = ---
	taken: [SOCKET_ORDER_EVENTS]linux.EPoll_Event = ---
	keys: [2 * SOCKET_ORDER_EVENTS]u32 = ---
	order: [2 * SOCKET_ORDER_EVENTS]u8 = ---
	next := socket_order_clock + 1
	head, tail, count := SOCKET_ORDER_EVENTS, SOCKET_ORDER_EVENTS, 0
	for event, place in ready[:min(len(ready), SOCKET_ORDER_EVENTS)] {
		c := socket_order_conn(event)
		if c == nil { continue }
		key, index := c.served - next, u8(count)
		places[count], owners[count], taken[count] = u8(place), c, event
		count += 1
		if head == tail || key >= keys[tail - 1] {
			keys[tail], order[tail] = key, index
			tail += 1
			continue
		}
		at := head
		for keys[at] <= key { at += 1 }
		if at - head <= tail - at {
			for i in head ..< at { keys[i - 1], order[i - 1] = keys[i], order[i] }
			head -= 1
			keys[at - 1], order[at - 1] = key, index
		} else {
			for i := tail; i > at; i -= 1 { keys[i], order[i] = keys[i - 1], order[i - 1] }
			tail += 1
			keys[at], order[at] = key, index
		}
	}
	for i in 0 ..< count {
		k := order[head + i]
		ready[places[i]] = taken[k]
		socket_order_clock += 1
		owners[k].served = socket_order_clock
	}
}

socket_input_events :: proc(ready: []linux.EPoll_Event) -> int {
	when sysclock.SIMULATION { return 0 }
	if len(ready) < 2 || socket_input_held(ready[0]) || keyspace_max_memory == 0 || labels_on || lua_active != nil || cfg.maxmemory_clients != 0 ||
	   srv.pause_end_ms != 0 || block_work != 0 || block_count() != 0 || key_hooks || tracking_clients != 0 ||
	   len(ps_conns) != 0 || ps_held_count != 0 || tx_multi_count != 0 || len(monitors) != 0 ||
	   len(search_registry) != 0 || aof.feed || aof.loading || pst.loading || pst.serve_while_loading || pst.in_child ||
	   pst.child_pid > 0 || keyspace_pending != 0 || keyspace_replay_needed || len(keyspace_retries) != 0 { return 0 }
	if !keyspace_initialized || !keyspace_registered || keyspace_stopped {
		if !keyspace_wanted || !keyspace_start() { return 0 }
	}
	batch: Socket_Batch = ---
	batch.bulk_max, batch.count = cfg.proto_max_bulk_len, 0
	collect: for ev in ready[:min(len(ready), len(batch.inputs))] {
		c := socket_input_readable(ev)
		if c == nil { break }
		for &earlier in batch.inputs[:batch.count] {
			if earlier.fd == c.fd { break collect }
		}
		input := &batch.inputs[batch.count]
		input.fd, input.id, input.buffer = c.fd, c.id, c.rbuf[:c.rcap]
		input.ready = {}
		input.done = false
		batch.count += 1
	}
	if batch.count < 2 {
		return 0
	}
	wake := batch.count >= SOCKET_INPUT_WAKE
	if !ks.start_input(&keyspace_pool, socket_input_run, &batch, wake && ks.crowded(&keyspace_pool)) {
		if wake { ks.start_input(&keyspace_pool, socket_input_warm, nil) }
		return 0
	}
	stage: Socket_Output_Stage = ---
	stage.count = 0
	deferring := !ks.crowded(&keyspace_pool) && socket_output_allowed()
	for &input, index in batch.inputs[:batch.count] {
		socket_input_await(&input)
		last := !input.complete || index + 1 == batch.count
		if last { ks.join_input(&keyspace_pool) }
		if !input.complete { socket_output_settle(&stage) }
		socket_input_commit(&input, &stage if deferring && input.complete else nil)
		if last {
			socket_output_settle(&stage)
			return index + 1
		}
	}
	unreachable()
}
