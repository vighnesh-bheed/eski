package main

import "core:sync"
import "core:sys/linux"
import "core:testing"
import rp "request_parser"
import "sysclock"

SOCKET_TEST_GET :: "*2\r\n$3\r\ngEt\r\n$3\r\na\x00b\r\n"
SOCKET_TEST_SET :: "*3\r\n$3\r\nSET\r\n$1\r\nx\r\n$4\r\n\xffv\r\n\r\n"
SOCKET_TEST_CONTROL :: "*2\r\n$6\r\nCLIENT\r\n$4\r\nLIST\r\n"

@(test)
socket_input_frames_match_parser_slices_and_stop_at_control_or_partial_input :: proc(t: ^testing.T) {
	two :: SOCKET_TEST_GET + SOCKET_TEST_GET
	four :: two + two
	eight :: four + four
	sixteen :: eight + eight
	cases := [?]struct { wire: string, count: int, complete: bool, limit: i64 } {
		{sixteen, 16, true, 128},
		{sixteen + SOCKET_TEST_GET, 16, false, 128},
		{SOCKET_TEST_GET + SOCKET_TEST_SET, 2, true, 128},
		{SOCKET_TEST_CONTROL + SOCKET_TEST_GET, 0, false, 128},
		{SOCKET_TEST_GET + SOCKET_TEST_CONTROL + SOCKET_TEST_SET, 1, false, 128},
		{SOCKET_TEST_GET + "*2\r\n$3\r\nGET\r\n$3\r\na", 1, false, 128},
		{SOCKET_TEST_GET + "get x\r\n", 1, false, 128},
		{SOCKET_TEST_GET + "*2\r\n$3\r\nGET\r\n+bad\r\n", 1, false, 128},
		{SOCKET_TEST_SET, 0, false, 3},
		{"*3\r\n$3\r\nGET\r\n$1\r\nx\r\n$1\r\ny\r\n", 0, false, 128},
	}
	for tc in cases {
		input := Socket_Input{buffer = transmute([]u8)tc.wire, size = len(tc.wire)}
		testing.expect_value(t, socket_input_parse(&input, tc.limit), tc.complete)
		testing.expect_value(t, input.count, tc.count)
		at := 0
		for &frame in input.frames[:input.count] {
			args: [3][]u8
			scratch := rp.Scratch{args = args[:]}
			parsed := rp.parse_array(input.buffer[at:], &scratch, {bulk_max = tc.limit, base_offset = at})
			testing.expect_value(t, parsed.kind, rp.Kind.Command)
			testing.expect_value(t, parsed.argc, frame.argc)
			testing.expect_value(t, frame.end, at + parsed.consumed)
			testing.expect(t, frame.slot == lookup_entry(args[0]))
			for j in 0 ..< frame.argc {
				testing.expect(t, raw_data(frame.args[j]) == raw_data(args[j]) && len(frame.args[j]) == len(args[j]))
			}
			at = frame.end
		}
	}
}

@(test)
socket_input_limit_keeps_the_following_socket_unread :: proc(t: ^testing.T) {
	batch := Socket_Batch{count = 3, bulk_max = 128}
	pipes: [3][2]linux.Fd
	buffers: [3][256]u8
	sources := [?]string{SOCKET_TEST_GET, SOCKET_TEST_CONTROL, SOCKET_TEST_SET}
	opened := 0
	defer {
		for pair in pipes[:opened] {
			linux.close(pair[0])
			linux.close(pair[1])
		}
	}
	for &pair, i in pipes {
		err := linux.pipe2(&pair, {.NONBLOCK, .CLOEXEC})
		testing.expect_value(t, err, linux.Errno.NONE)
		if err != .NONE { return }
		opened += 1
		n, wrote := linux.write(pair[1], transmute([]u8)sources[i])
		testing.expect_value(t, wrote, linux.Errno.NONE)
		testing.expect_value(t, n, len(sources[i]))
		batch.inputs[i].fd = pair[0]
		batch.inputs[i].buffer = buffers[i][:]
	}
	socket_input_run(&batch)
	testing.expect(t, batch.inputs[0].complete && batch.inputs[0].count == 1)
	testing.expect(t, !batch.inputs[1].complete && batch.inputs[1].size == len(SOCKET_TEST_CONTROL))
	n, err := linux.read(pipes[2][0], buffers[2][:])
	testing.expect_value(t, err, linux.Errno.NONE)
	testing.expect_value(t, n, len(SOCKET_TEST_SET))
	if n > 0 { testing.expect_value(t, string(buffers[2][:n]), SOCKET_TEST_SET) }
}

@(test)
socket_input_idle_and_eof_each_end_the_worker_prefix :: proc(t: ^testing.T) {
	pair: [2]linux.Fd
	err := linux.pipe2(&pair, {.NONBLOCK, .CLOEXEC})
	testing.expect_value(t, err, linux.Errno.NONE)
	if err != .NONE { return }
	defer linux.close(pair[0])
	buf: [64]u8
	batch := Socket_Batch{count = 1, bulk_max = 128}
	input := &batch.inputs[0]
	input.fd, input.buffer = pair[0], buf[:]
	socket_input_run(&batch)
	testing.expect(t, !input.complete && input.count == 0 && input.err == .EAGAIN)
	linux.close(pair[1])
	socket_input_run(&batch)
	testing.expect(t, !input.complete && input.count == 0 && input.err == .NONE && input.size == 0)
}

@(test)
socket_input_hold_is_set_by_a_pipelined_read_and_released_by_sixteen_single_reads :: proc(t: ^testing.T) {
	c := Conn{fd = -1}
	socket_input_note(&c, 0)
	testing.expect_value(t, c.input_hold, u8(0))
	socket_input_note(&c, 1)
	testing.expect_value(t, c.input_hold, u8(0))
	socket_input_note(&c, 2)
	testing.expect_value(t, c.input_hold, u8(SOCKET_INPUT_HOLD))
	socket_input_note(&c, 0)
	testing.expect_value(t, c.input_hold, u8(SOCKET_INPUT_HOLD))
	for left := SOCKET_INPUT_HOLD - 1; left >= 0; left -= 1 {
		socket_input_note(&c, 1)
		testing.expect_value(t, c.input_hold, u8(left))
	}
	socket_input_note(&c, 1)
	testing.expect_value(t, c.input_hold, u8(0))
	c.rlen = 7
	socket_input_note(&c, 0)
	testing.expect_value(t, c.input_hold, u8(0))
	socket_input_note(&c, 1)
	testing.expect_value(t, c.input_hold, u8(SOCKET_INPUT_HOLD))
	c.rlen = 0
	socket_input_note(&c, 1)
	testing.expect_value(t, c.input_hold, u8(SOCKET_INPUT_HOLD - 1))
	socket_input_note(&c, KEYSPACE_CONN_DEPTH)
	testing.expect_value(t, c.input_hold, u8(SOCKET_INPUT_HOLD))
	socket_input_note(&c, 1)
	socket_input_note(&c, KEYSPACE_CONN_DEPTH + 1)
	testing.expect_value(t, c.input_hold, u8(SOCKET_INPUT_HOLD))
}

@(test)
socket_input_readable_refuses_a_connection_while_its_hold_lasts :: proc(t: ^testing.T) {
	saved_conns := srv.conns
	srv.conns = make([dynamic]^Conn, 4)
	defer {
		delete(srv.conns)
		srv.conns = saved_conns
	}
	db := Db{rehash_idx = -1}
	c := Conn{fd = 3, id = 41, kind = .Redis, db = &db, mbulk_max = 1, rcap = RBUF_INIT}
	srv.conns[c.fd] = &c
	event := linux.EPoll_Event{events = {.IN}, data = {u64 = u64(u32(c.fd)) | u64(u32(c.id)) << 32}}
	absent := linux.EPoll_Event{events = {.IN}, data = {u64 = 2 | u64(41) << 32}}
	outside := linux.EPoll_Event{events = {.IN}, data = {u64 = 9 | u64(41) << 32}}
	testing.expect(t, !socket_input_held(event) && socket_input_readable(event) == &c)
	socket_input_note(&c, 2)
	testing.expect(t, socket_input_held(event) && socket_input_readable(event) == nil)
	testing.expect(t, !socket_input_held(absent) && !socket_input_held(outside))
	testing.expect(t, socket_input_readable(absent) == nil && socket_input_readable(outside) == nil)
	for _ in 1 ..< SOCKET_INPUT_HOLD {
		socket_input_note(&c, 1)
		testing.expect(t, socket_input_held(event) && socket_input_readable(event) == nil)
	}
	socket_input_note(&c, 1)
	testing.expect_value(t, c.input_hold, u8(0))
	testing.expect(t, !socket_input_held(event) && socket_input_readable(event) == &c)
	c.rlen = 5
	socket_input_note(&c, 1)
	c.rlen = 0
	testing.expect(t, socket_input_held(event) && socket_input_readable(event) == nil)
}

@(test)
socket_input_prefetch_leaves_the_parsed_frames_and_the_request_state_alone :: proc(t: ^testing.T) {
	storage: Batch_Test_Table
	db := Db{rehash_idx = -1, id = 2}
	db.t[0] = Table{ctrl = &storage.ctrl[0], slots = soa_zip(meta = storage.metas[:], key = storage.keys[:], val = storage.vals[:]), groups = 1, cap = GROUP_SLOTS}
	rehashing := db
	rehashing.rehash_idx = 0
	rehashing.t[1] = db.t[0]
	idle := Db{rehash_idx = -1}
	two :: SOCKET_TEST_GET + SOCKET_TEST_SET
	four :: two + two
	eight :: four + four
	sixteen :: eight + eight
	wires := [?]string{sixteen, two, SOCKET_TEST_GET}
	testing.expect(t, keyspace_records == 0 && len(keyspace_index) == 0)
	if keyspace_records != 0 || len(keyspace_index) != 0 { return }
	defer keyspace_records = 0
	for wire in wires {
		input := Socket_Input{buffer = transmute([]u8)wire, size = len(wire)}
		testing.expect(t, socket_input_parse(&input, 128))
		before := input.frames
		count := input.count
		saved_argc := argc
		saved_args := raw_data(argv_buf)
		for records in 0 ..< 2 {
			keyspace_records = records
			socket_input_prefetch(&db, &input)
			socket_input_prefetch(&rehashing, &input)
			socket_input_prefetch(&idle, &input)
		}
		keyspace_records = 0
		testing.expect_value(t, input.count, count)
		testing.expect_value(t, input.size, len(wire))
		testing.expect_value(t, argc, saved_argc)
		testing.expect(t, raw_data(argv_buf) == saved_args)
		for &frame, i in input.frames[:input.count] {
			testing.expect(t, frame.argc == before[i].argc && frame.end == before[i].end && frame.slot == before[i].slot)
			for j in 0 ..< frame.argc {
				testing.expect(t, raw_data(frame.args[j]) == raw_data(before[i].args[j]) && len(frame.args[j]) == len(before[i].args[j]))
			}
		}
	}
}

@(test)
socket_input_await_returns_for_a_published_input_and_for_a_bare_token :: proc(t: ^testing.T) {
	published: Socket_Input
	socket_input_publish(&published)
	testing.expect(t, published.done)
	socket_input_await(&published)
	notified: Socket_Input
	sync.unpark(&notified.ready)
	socket_input_await(&notified)
	testing.expect(t, !notified.done)
}

@(test)
socket_input_run_publishes_each_socket_it_read_and_none_after_an_incomplete_one :: proc(t: ^testing.T) {
	batch := Socket_Batch{count = 3, bulk_max = 128}
	pipes: [3][2]linux.Fd
	buffers: [3][256]u8
	sources := [?]string{SOCKET_TEST_GET, SOCKET_TEST_CONTROL, SOCKET_TEST_SET}
	opened := 0
	defer {
		for pair in pipes[:opened] {
			linux.close(pair[0])
			linux.close(pair[1])
		}
	}
	for &pair, i in pipes {
		err := linux.pipe2(&pair, {.NONBLOCK, .CLOEXEC})
		testing.expect_value(t, err, linux.Errno.NONE)
		if err != .NONE { return }
		opened += 1
		n, wrote := linux.write(pair[1], transmute([]u8)sources[i])
		testing.expect_value(t, wrote, linux.Errno.NONE)
		testing.expect_value(t, n, len(sources[i]))
		batch.inputs[i].fd = pair[0]
		batch.inputs[i].buffer = buffers[i][:]
	}
	socket_input_run(&batch)
	testing.expect(t, batch.inputs[0].done && batch.inputs[1].done && !batch.inputs[2].done)
	socket_input_await(&batch.inputs[0])
	socket_input_await(&batch.inputs[1])
	testing.expect(t, batch.inputs[0].complete && !batch.inputs[1].complete)
}

@(test)
socket_output_run_writes_every_held_reply_once_and_reports_a_full_pipe :: proc(t: ^testing.T) {
	stage: Socket_Output_Stage
	pipes: [3][2]linux.Fd
	replies := [?]string{"+OK\r\n", "$3\r\na\x00b\r\n", ":7\r\n"}
	opened := 0
	defer {
		for pair in pipes[:opened] {
			linux.close(pair[0])
			linux.close(pair[1])
		}
	}
	for &pair, i in pipes {
		err := linux.pipe2(&pair, {.NONBLOCK, .CLOEXEC})
		testing.expect_value(t, err, linux.Errno.NONE)
		if err != .NONE { return }
		opened += 1
		stage.outputs[i] = Socket_Output{fd = pair[1], bytes = transmute([]u8)replies[i]}
	}
	stage.count = 3
	socket_output_run(&stage)
	socket_output_wait(&stage)
	testing.expect_value(t, stage.settled, 3)
	testing.expect(t, stage.next >= 3)
	socket_output_run(&stage)
	testing.expect_value(t, stage.settled, 3)
	buffer: [64]u8
	for pair, i in pipes {
		testing.expect_value(t, stage.outputs[i].err, linux.Errno.NONE)
		testing.expect_value(t, stage.outputs[i].size, len(replies[i]))
		n, err := linux.read(pair[0], buffer[:])
		testing.expect_value(t, err, linux.Errno.NONE)
		testing.expect_value(t, n, len(replies[i]))
		if n > 0 { testing.expect_value(t, string(buffer[:n]), replies[i]) }
		_, again := linux.read(pair[0], buffer[:])
		testing.expect_value(t, again, linux.Errno.EAGAIN)
	}
	filler: [4096]u8
	for _ in 0 ..< 4096 {
		_, err := linux.write(pipes[0][1], filler[:])
		if err != .NONE { break }
	}
	stage.outputs[0].bytes = filler[:]
	stage.count, stage.next, stage.settled = 1, 0, 0
	socket_output_run(&stage)
	testing.expect_value(t, stage.settled, 1)
	testing.expect_value(t, stage.outputs[0].err, linux.Errno.EAGAIN)
}

@(test)
conn_flush_hold_and_settle_mirror_one_flush_of_a_plain_reply :: proc(t: ^testing.T) {
	if sysclock.SIMULATION { return }
	storage: [64]u8
	plain := Conn{fd = -1, kind = .Redis, mbulk_max = 1, wcap = WBUF_INIT, wbuf = raw_data(storage[:]), wlen = 10}
	refused := [?]Conn{plain, plain, plain, plain, plain, plain, plain, plain}
	refused[0].wlen = 0
	refused[1].want_write = true
	refused[2].close_after = true
	refused[3].wcap = WBUF_INIT + 1
	refused[4].keyspace_inflight = 1
	refused[5].mbulk_max = 0
	refused[6].kind = .Memcached
	refused[7].lua_debug_mode = 1
	for &c in refused {
		testing.expect(t, !conn_flush_hold(&c))
		testing.expect_value(t, c.wpeak, 0)
	}
	saved_limited := obuf_normal_limited
	obuf_normal_limited = true
	limited := plain
	testing.expect(t, !conn_flush_hold(&limited))
	obuf_normal_limited = false
	defer obuf_normal_limited = saved_limited
	c := plain
	testing.expect(t, conn_flush_hold(&c))
	testing.expect_value(t, c.wpeak, 10)
	written, sent := stat_writes_processed, stat_net_output_bytes
	testing.expect(t, conn_flush_settle(&c, 10, .NONE))
	testing.expect(t, c.wpos == 0 && c.wlen == 0 && !c.want_write)
	testing.expect_value(t, stat_writes_processed, written + 1)
	testing.expect_value(t, stat_net_output_bytes, sent + 10)
	c.wlen = 10
	testing.expect(t, conn_flush_settle(&c, 4, .NONE))
	testing.expect(t, c.wpos == 4 && c.wlen == 10 && c.want_write)
	testing.expect_value(t, stat_writes_processed, written + 2)
	testing.expect_value(t, stat_net_output_bytes, sent + 14)
	c.want_write = false
	testing.expect(t, conn_flush_settle(&c, 0, .EAGAIN))
	testing.expect(t, c.wpos == 4 && c.wlen == 10 && c.want_write)
	testing.expect_value(t, stat_writes_processed, written + 2)
	testing.expect_value(t, stat_net_output_bytes, sent + 14)
	stat_writes_processed, stat_net_output_bytes = written, sent
}

@(test)
lone_single_member_reads_count_as_lone_only_at_the_end_of_the_input :: proc(t: ^testing.T) {
	c := Conn{fd = -1}
	names := [?]string{"sismember", "zscore", "smembers", "zadd"}
	sismember, zscore := lookup_entry(transmute([]u8)names[0]), lookup_entry(transmute([]u8)names[1])
	smembers, zadd := lookup_entry(transmute([]u8)names[2]), lookup_entry(transmute([]u8)names[3])
	testing.expect(t, sismember != nil && zscore != nil && smembers != nil && zadd != nil)
	if sismember == nil || zscore == nil || smembers == nil || zadd == nil { return }
	testing.expect(t, keyspace_lone(&c, sismember, .Sismember, 3) && keyspace_lone(&c, zscore, .Zset, 3))
	testing.expect(t, !keyspace_lone(&c, smembers, .Smembers, 2) && !keyspace_lone(&c, zadd, .Zset, 4) && !keyspace_lone(&c, zadd, .Zset, 3))
	c.rlen = 5
	testing.expect(t, !keyspace_lone(&c, sismember, .Sismember, 3) && !keyspace_lone(&c, zscore, .Zset, 3))
}

socket_order_test_event :: proc(fd: linux.Fd, id: u32, flags: linux.EPoll_Event_Set) -> linux.EPoll_Event {
	return linux.EPoll_Event{events = flags, data = {u64 = u64(u32(fd)) | u64(id) << 32}}
}

@(test)
socket_order_serves_the_least_recently_served_first_and_leaves_every_other_event_in_place :: proc(t: ^testing.T) {
	saved_conns, saved_clock := srv.conns, socket_order_clock
	srv.conns = make([dynamic]^Conn, 16)
	defer {
		delete(srv.conns)
		srv.conns, socket_order_clock = saved_conns, saved_clock
	}
	conns := [?]Conn{
		{fd = 3, id = 11, served = 90},
		{fd = 4, id = 12, served = 95},
		{fd = 5, id = 13},
		{fd = 6, id = 14, served = 99},
		{fd = 7, id = 15},
		{fd = 10, id = 18, served = 50},
	}
	for &c in conns { srv.conns[c.fd] = &c }
	socket_order_clock = 100
	ready := [?]linux.EPoll_Event{
		socket_order_test_event(2, 0, {.IN}),
		socket_order_test_event(6, 14, {.IN, .OUT}),
		socket_order_test_event(4, 12, {.IN}),
		socket_order_test_event(9, 17, {.IN}),
		socket_order_test_event(3, 11, {.HUP}),
		socket_order_test_event(12, 0, {.IN}),
		socket_order_test_event(5, 13, {.IN}),
		socket_order_test_event(10, 19, {.IN}),
		socket_order_test_event(7, 15, {.ERR}),
	}
	before := ready
	socket_order_events(ready[:])
	expected := [?]linux.EPoll_Event{before[0], before[6], before[8], before[3], before[4], before[5], before[2], before[7], before[1]}
	for event, i in ready {
		testing.expect(t, event.events == expected[i].events && event.data.u64 == expected[i].data.u64)
	}
	stamps := [?]u32{103, 104, 101, 105, 102, 50}
	for c, i in conns { testing.expect_value(t, c.served, stamps[i]) }
	testing.expect_value(t, socket_order_clock, u32(105))
	single := [?]linux.EPoll_Event{socket_order_test_event(4, 12, {.IN})}
	socket_order_events(single[:])
	testing.expect(t, conns[1].served == 106 && socket_order_clock == 106 && single[0].data.u64 == before[2].data.u64)
	socket_order_events(nil)
	testing.expect_value(t, socket_order_clock, u32(106))
}

@(test)
socket_order_leaves_every_event_past_its_bound_alone :: proc(t: ^testing.T) {
	total :: SOCKET_ORDER_EVENTS + 2
	saved_conns, saved_clock := srv.conns, socket_order_clock
	srv.conns = make([dynamic]^Conn, total + 3)
	conns := make([]Conn, total)
	defer {
		delete(conns)
		delete(srv.conns)
		srv.conns, socket_order_clock = saved_conns, saved_clock
	}
	ready: [total]linux.EPoll_Event
	for &c, i in conns {
		c.fd, c.id = linux.Fd(i + 3), i64(i + 1)
		c.served = 0 if i >= SOCKET_ORDER_EVENTS else u32(2000 - i)
		srv.conns[c.fd] = &c
		ready[i] = socket_order_test_event(c.fd, u32(c.id), {.IN})
	}
	socket_order_clock = 5000
	before := ready
	socket_order_events(ready[:])
	for i in 0 ..< SOCKET_ORDER_EVENTS {
		testing.expect_value(t, ready[i].data.u64, before[SOCKET_ORDER_EVENTS - 1 - i].data.u64)
		testing.expect_value(t, conns[i].served, u32(5000 + SOCKET_ORDER_EVENTS - i))
	}
	for i in SOCKET_ORDER_EVENTS ..< total {
		testing.expect_value(t, ready[i].data.u64, before[i].data.u64)
		testing.expect_value(t, conns[i].served, u32(0))
	}
	testing.expect_value(t, socket_order_clock, u32(5000 + SOCKET_ORDER_EVENTS))
	before = ready
	socket_order_events(ready[:])
	for i in 0 ..< total {
		testing.expect_value(t, ready[i].data.u64, before[i].data.u64)
	}
	for i in 0 ..< SOCKET_ORDER_EVENTS {
		testing.expect_value(t, conns[i].served, u32(5000 + 2 * SOCKET_ORDER_EVENTS - i))
	}
}

@(test)
socket_order_ages_survive_a_wrapping_clock_a_closed_connection_and_a_reused_descriptor :: proc(t: ^testing.T) {
	saved_conns, saved_clock := srv.conns, socket_order_clock
	srv.conns = make([dynamic]^Conn, 8)
	defer {
		delete(srv.conns)
		srv.conns, socket_order_clock = saved_conns, saved_clock
	}
	old := Conn{fd = 3, id = 21, served = max(u32) - 1}
	recent := Conn{fd = 4, id = 22, served = 1}
	current := Conn{fd = 5, id = 23, served = 2}
	srv.conns[3], srv.conns[4], srv.conns[5] = &old, &recent, &current
	socket_order_clock = 2
	ready := [?]linux.EPoll_Event{
		socket_order_test_event(5, 23, {.IN}),
		socket_order_test_event(4, 22, {.IN}),
		socket_order_test_event(3, 21, {.IN}),
	}
	socket_order_events(ready[:])
	testing.expect(t, ready[0].data.u64 >> 32 == 21 && ready[1].data.u64 >> 32 == 22 && ready[2].data.u64 >> 32 == 23)
	testing.expect(t, old.served == 3 && recent.served == 4 && current.served == 5)
	srv.conns[4] = nil
	testing.expect(t, socket_order_conn(ready[1]) == nil && recent.served == 4)
	replacement := Conn{fd = 4, id = 24}
	srv.conns[4] = &replacement
	testing.expect(t, socket_order_conn(ready[1]) == nil)
	next := [?]linux.EPoll_Event{
		socket_order_test_event(5, 23, {.IN}),
		socket_order_test_event(3, 21, {.IN}),
		socket_order_test_event(4, 24, {.IN}),
	}
	socket_order_events(next[:])
	testing.expect(t, next[0].data.u64 >> 32 == 24 && next[1].data.u64 >> 32 == 21 && next[2].data.u64 >> 32 == 23)
	testing.expect(t, replacement.served == 6 && old.served == 7 && current.served == 8 && recent.served == 4)
}

@(test)
socket_order_matches_a_stable_selection_on_many_orders :: proc(t: ^testing.T) {
	saved_conns, saved_clock := srv.conns, socket_order_clock
	srv.conns = make([dynamic]^Conn, 48)
	conns := make([]Conn, 40)
	defer {
		delete(conns)
		delete(srv.conns)
		srv.conns, socket_order_clock = saved_conns, saved_clock
	}
	for &c, i in conns {
		c.fd, c.id = linux.Fd(i + 3), i64(i + 1)
		srv.conns[c.fd] = &c
	}
	state := u64(0x9E3779B97F4A7C15)
	for round in 0 ..< 400 {
		state ~= state << 13
		state ~= state >> 7
		state ~= state << 17
		n := 1 + int(state % u64(len(conns)))
		picked: [40]int
		for i in 0 ..< len(picked) { picked[i] = i }
		for i := len(picked) - 1; i > 0; i -= 1 {
			state ~= state << 13
			state ~= state >> 7
			state ~= state << 17
			j := int(state % u64(i + 1))
			picked[i], picked[j] = picked[j], picked[i]
		}
		socket_order_clock = u32(state >> 32)
		blocks := (n + 3) / 4
		for i in 0 ..< n {
			age: u32
			switch round % 4 {
			case 0: age = u32(state >> uint(i)) & 7
			case 1: age = u32(i)
			case 2: age = u32(n - 1 - i)
			case: age = u32(1000 - (blocks - 1 - i / 4) * 4 - i % 4)
			}
			conns[picked[i]].served = socket_order_clock - age
		}
		ready: [42]linux.EPoll_Event
		length := 0
		listener := int(state % u64(n))
		for i in 0 ..< n {
			if i == listener {
				ready[length] = socket_order_test_event(1, 0, {.IN})
				length += 1
			}
			c := &conns[picked[i]]
			ready[length] = socket_order_test_event(c.fd, u32(c.id), {.IN})
			length += 1
		}
		ready[length] = socket_order_test_event(45, 9, {.IN})
		length += 1
		used: [40]bool
		expected: [40]int
		next := socket_order_clock + 1
		for slot in 0 ..< n {
			best := -1
			for i in 0 ..< n {
				if !used[i] && (best < 0 || conns[picked[i]].served - next < conns[picked[best]].served - next) { best = i }
			}
			used[best] = true
			expected[slot] = picked[best]
		}
		clock := socket_order_clock
		socket_order_events(ready[:length])
		slot := 0
		for event, i in ready[:length] {
			fd := linux.Fd(u32(event.data.u64))
			if fd == 45 {
				testing.expect(t, i == length - 1)
				continue
			}
			if fd == 1 {
				testing.expect(t, i == listener)
				continue
			}
			c := &conns[expected[slot]]
			testing.expect(t, fd == c.fd && c.served == clock + 1 + u32(slot))
			slot += 1
		}
		testing.expect(t, slot == n && socket_order_clock == clock + u32(n))
	}
}
