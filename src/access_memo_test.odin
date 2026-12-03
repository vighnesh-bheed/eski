package main

import "base:runtime"
import "core:testing"
import lb "label"

@(test)
owner_memo_is_connection_local_and_forgets_dropped_entries :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	saved_conns := srv.conns
	srv.conns = make([dynamic]^Conn, 3)
	defer {
		delete(srv.conns)
		srv.conns = saved_conns
	}
	first_conn, second_conn, uncached := Conn{fd = 1}, Conn{fd = 2}, Conn{fd = -1}
	srv.conns[first_conn.fd] = &first_conn
	srv.conns[second_conn.fd] = &second_conn
	first_state, second_state := access_conn(&first_conn), access_conn(&second_conn)
	uncached_state := access_conn(&uncached)
	defer {
		access_conn_closed(&first_conn)
		access_conn_closed(&second_conn)
		access_conn_closed(&uncached)
	}
	name := transmute([]u8)string("memo-owner-one")
	first, first_err := owner_intern(name, &first_conn)
	testing.expect(t, first_err == .None && first != nil)
	if first == nil {
		return
	}
	number := first.number
	defer owner_drop(number)
	other, other_err := owner_intern(transmute([]u8)string("memo-owner-two"), &second_conn)
	testing.expect(t, other_err == .None && other != nil && other != first)
	if other == nil {
		return
	}
	defer owner_drop(other.number)
	again, again_err := owner_intern(name, &uncached)
	testing.expect(t, again_err == .None && again == first && uncached_state.memos.owner == nil)
	testing.expect(t, first_state.memos.owner == first && second_state.memos.owner == other)
	testing.expect(t, owner_drop(number))
	testing.expect(t, first_state.memos.owner == nil && second_state.memos.owner == other)
	testing.expect(t, owner_lookup(name) == nil && owner_entry(number) == nil)
	fresh, fresh_err := owner_intern(name, &first_conn)
	testing.expect(t, fresh_err == .None && fresh != nil)
	if fresh == nil {
		return
	}
	defer owner_drop(fresh.number)
	testing.expect(t, fresh.number != number && fresh.text == "memo-owner-one")
	testing.expect(t, owner_entry(fresh.number) == fresh && first_state.memos.owner == fresh)
	bad, bad_err := owner_intern(transmute([]u8)string("bad owner"), &first_conn)
	testing.expect(t, bad == nil && bad_err == .Invalid_Text)
	still, still_err := owner_intern(name, &first_conn)
	testing.expect(t, still_err == .None && still == fresh)
	access_user_changed(&first_conn)
	testing.expect(t, first_state.memos.owner == nil && second_state.memos.owner == other)
}

@(test)
label_spec_answers_like_the_lookup_it_replaces :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	label_spec_init()
	for slot in cmd_table {
		if slot.cmd != nil {
			testing.expect(t, label_spec_slot(slot.cmd).cmd == slot.cmd)
		}
	}
	unregistered := Command{name = "get"}
	testing.expect(t, label_spec(&unregistered, {}) == cmd_spec_lookup(&unregistered, {}))
	testing.expect(t, label_spec_slot(&unregistered).cmd == nil)
	shapes := [?][]string{{}, {"x"}, {"get"}, {"help", "y"}, {"list"}, {"set", "a", "b"}, {"kill"}, {"flush"}}
	seen := 0
	for _ in 0 ..< 2 {
		for &slot in cmd_table {
			if slot.cmd == nil {
				continue
			}
			seen += 1
			for shape in shapes {
				argv := make([][]u8, len(shape) + 1, context.temp_allocator)
				argv[0] = transmute([]u8)slot.cmd.name
				for word, i in shape {
					argv[i + 1] = transmute([]u8)word
				}
				testing.expect(t, label_spec(slot.cmd, argv) == cmd_spec_lookup(slot.cmd, argv))
			}
		}
	}
	testing.expect(t, seen > 0)
}

@(test)
owner_stream_lazy_reseeds_for_every_changed_input :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	access_init()
	saved_secret := label_stream_secret
	saved_entry, saved_label := owner_stream_pending_entry, owner_stream_pending_label
	saved_pending, saved_seed := owner_stream_pending, owner_stream_pending_seed
	defer {
		label_stream_secret = saved_secret
		owner_stream_pending_entry, owner_stream_pending_label = saved_entry, saved_label
		owner_stream_pending, owner_stream_pending_seed = saved_pending, saved_seed
	}
	a, a_err := owner_intern(transmute([]u8)string("memo-stream-a"))
	b, b_err := owner_intern(transmute([]u8)string("memo-stream-b"))
	testing.expect(t, a_err == .None && b_err == .None && a != nil && b != nil)
	if a == nil || b == nil {
		return
	}
	defer {
		owner_drop(a.number)
		owner_drop(b.number)
	}
	first_conn, second_conn: Conn
	first_state, second_state := access_conn(&first_conn), access_conn(&second_conn)
	defer {
		access_conn_closed(&first_conn)
		access_conn_closed(&second_conn)
	}
	steps := [?]^Owner_Entry{a, a, b, a, a, b, b}
	for e, i in steps {
		if i == 4 {
			label_stream_secret += 0x1234_5678
		}
		want: Label_Stream
		owner_stream_seed(e, lb.BOTTOM_ID, &want)
		memo := &first_state.memos.seed if i < 5 else &second_state.memos.seed
		other := &second_state.memos.seed if i < 5 else &first_state.memos.seed
		saved_other := other^
		got := owner_stream_lazy(e, lb.BOTTOM_ID, memo)
		testing.expect(t, got == &owner_stream_pending && got^ == want && owner_stream_pending_seed == want)
		testing.expect(t, owner_stream_pending_entry == e && owner_stream_pending_label == lb.BOTTOM_ID)
		testing.expect(t, memo.seed == want && other^ == saved_other)
		got.main += 1
	}
	memo := second_state.memos.seed
	owner_stream_lazy(a, lb.BOTTOM_ID)
	testing.expect(t, second_state.memos.seed == memo)
	access_user_changed(&second_conn)
	testing.expect(t, second_state.memos.seed == Owner_Stream_Memo{} && first_state.memos.seed.owner == a.number)
}
