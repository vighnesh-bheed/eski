package vsettype

import "core:fmt"
import "core:slice"
import "core:testing"

reencode_decodes :: proc(t: ^testing.T, s: Vset, sc: ^Scratch, what: string) -> bool {
	again := g_bytes(s)
	defer delete(again)
	back, err := deserialize(again, sc)
	if back != nil {
		testing.expect_value(t, card(back), card(s))
		destroy(back)
	}
	return testing.expectf(t, err == .None, "%s: the set's own payload decodes with %v", what, err)
}

v1_rewrite :: proc(blob: []u8, m: u64, uid: u64) -> []u8 {
	d := Decoder{data = blob, at = 5}
	dim, _ := decoder_varint(&d)
	input, _ := decoder_varint(&d)
	decoder_varint(&d)
	count, _ := decoder_varint(&d)
	decoder_varint(&d)
	b: [dynamic]u8
	append(&b, ..blob[:5])
	cw_var(&b, dim)
	cw_var(&b, input)
	cw_var(&b, m)
	cw_var(&b, count)
	cw_var(&b, uid)
	append(&b, ..blob[d.at:])
	return b[:]
}

v1_counter :: proc(blob: []u8) -> u64 {
	d := Decoder{data = blob, at = 5}
	for _ in 0 ..< 4 {
		decoder_varint(&d)
	}
	uid, _ := decoder_varint(&d)
	return uid
}

v1_second_sequence_copies_first :: proc(blob: []u8, s: Vset) -> []u8 {
	d := Decoder{data = blob, at = 5}
	for _ in 0 ..< 5 {
		decoder_varint(&d)
	}
	ranged := s.arena.elem == .Int8
	spans: [2][2]int
	for i in 0 ..< 2 {
		spans[i][0] = d.at
		decoder_varint(&d)
		spans[i][1] = d.at
		n, _ := decoder_varint(&d)
		decoder_take(&d, int(n))
		decoder_take(&d, s.arena.stride)
		decoder_take(&d, 4)
		if ranged {
			decoder_take(&d, 4)
		}
		code, _ := decoder_varint(&d)
		if code > 0 {
			decoder_take(&d, int(code) - 1)
		}
	}
	b: [dynamic]u8
	append(&b, ..blob[:spans[1][0]])
	append(&b, ..blob[spans[0][0]:spans[0][1]])
	append(&b, ..blob[spans[1][1]:])
	return b[:]
}

refuses_with :: proc(t: ^testing.T, what: string, data: []u8, want: Decode_Error, sc: ^Scratch) {
	live := blocks_live
	back, err := deserialize(data, sc)
	if back != nil {
		destroy(back)
	}
	testing.expectf(t, err == want, "%s: decoded with %v, wanted %v", what, err, want)
	testing.expectf(t, blocks_live == live, "%s: %d blocks of the set's own allocator left behind", what, blocks_live - live)
}

@(test)
node_counter_stays_below_the_limit_in_the_core_codec :: proc(t: ^testing.T) {
	sc: Scratch
	scratch_init(&sc)
	defer scratch_destroy(&sc)
	s := g_build(t, G_Shape{.Q8, 6, 4, 80, 0}, 0xC01, &sc)
	defer destroy(s)
	blob := g_bytes(s)
	defer delete(blob)
	v1, _ := serialize_v1_bytes(s)
	defer delete(v1)
	for v in ([]u64{CODEC_UID_LIMIT, CODEC_UID_LIMIT + 1, max(u64)}) {
		c := craft_parse(blob)
		c.node_uid = v
		data := craft_emit(&c)
		refuses_with(t, fmt.tprintf("version 2 with the counter at %d", v), data, .Bad_Header, &sc)
		delete(data)
		craft_destroy(&c)
		old := v1_rewrite(v1, 4, v)
		refuses_with(t, fmt.tprintf("version 1 with the counter at %d", v), old, .Bad_Header, &sc)
		delete(old)
	}
	free_all(context.temp_allocator)
}

@(test)
node_counter_cannot_be_driven_past_the_limit_by_writes :: proc(t: ^testing.T) {
	sc: Scratch
	scratch_init(&sc)
	defer scratch_destroy(&sc)
	s := g_build(t, G_Shape{.Q8, 6, 4, 80, 0}, 0xC02, &sc)
	defer destroy(s)
	blob := g_bytes(s)
	defer delete(blob)
	v1, _ := serialize_v1_bytes(s)
	defer delete(v1)
	forms := [2][]u8{blob, nil}
	c := craft_parse(blob)
	c.node_uid = CODEC_UID_LIMIT - 3
	forms[0] = craft_emit(&c)
	craft_destroy(&c)
	forms[1] = v1_rewrite(v1, 4, CODEC_UID_LIMIT - 3)
	defer delete(forms[0])
	defer delete(forms[1])
	for data, form in forms {
		what := "version 2" if form == 0 else "version 1"
		back, err := deserialize(data, &sc)
		if !testing.expectf(t, err == .None, "%s: the counter just below the limit is accepted, got %v", what, err) {
			continue
		}
		accepted, refused := 0, 0
		x := make([]f32, 6, context.temp_allocator)
		names: [dynamic]string
		defer delete(names)
		for i in 0 ..< 6 {
			for &v, k in x {
				v = f32((i * 7 + k * 3) % 11) / 10 - 0.5
			}
			name := fmt.aprintf("late%d", i)
			append(&names, name)
			req := Add_Request{name = transmute([]u8)name, vector = x, quant = .Q8, m = 4}
			_, f := add(back, &req, &sc)
			if f.err == .None {
				accepted += 1
			} else {
				testing.expect_value(t, f.err, Error.Out_Of_Memory)
				refused += 1
			}
			existing := element_name(back, back.order[0])
			again := Add_Request{name = existing, vector = x, quant = .Q8, m = 4}
			_, uf := add(back, &again, &sc)
			if uf.err != .None {
				testing.expect_value(t, uf.err, Error.Out_Of_Memory)
			}
			reencode_decodes(t, back, &sc, fmt.tprintf("%s after write %d", what, i))
			testing.expectf(t, part_uid(&back.core) < CODEC_UID_LIMIT, "%s: the counter reached %d", what, part_uid(&back.core))
		}
		testing.expectf(t, accepted > 0 && refused > 0, "%s: %d writes accepted, %d refused", what, accepted, refused)
		for n in names {
			delete(n)
		}
		clear(&names)
		destroy(back)
		free_all(context.temp_allocator)
	}
}

@(test)
node_counter_of_an_owner_block_cannot_pass_the_limit :: proc(t: ^testing.T) {
	w: Scoped_World
	world_init(&w)
	defer world_destroy(&w)
	sc: Scratch
	scratch_init(&sc)
	defer scratch_destroy(&sc)
	r := Test_Rng{state = 0xB10C}
	s: Vset
	world_writes(&w, &s, &r, 700, &sc)
	defer destroy(s)
	ctx: Save_Context
	parts: [dynamic]Saved_Part
	save_parts(s, &ctx, &parts)
	save_context_destroy(&ctx)
	defer saved_destroy(&parts)
	at := -1
	for p, i in parts {
		c := craft_parse(p.data)
		if p.scope.owner != SHARED && c.mode == 1 && at < 0 {
			at = i
		}
		craft_destroy(&c)
	}
	if !testing.expect(t, at >= 0, "an owner partition in flat form exists") {
		return
	}
	scope := parts[at].scope
	c := craft_parse(parts[at].data)
	c.node_uid = CODEC_UID_LIMIT - 3
	edited := slice.clone(parts[:])
	defer delete(edited)
	edited[at].data = craft_emit(&c)
	defer delete(edited[at].data)
	craft_destroy(&c)
	back, err := load_parts(t, edited)
	if !testing.expect_value(t, err, Decode_Error.None) {
		return
	}
	defer destroy(back)
	p := part_at_scope(back, scope.label, scope.owner)
	testing.expect_value(t, p.kind, Part_Kind.Compact)
	a := owner_access(&w.l, int(scope.label), scope.owner)
	testing.expect_value(t, a.label, scope.label)
	x := []f32{0.2, 0.4, -0.1, 0.3}
	accepted, refused := 0, 0
	for i in 0 ..< 6 {
		_, f := labelled_add(back, &a, fmt.tprintf("late%d", i), x, &sc)
		if f.err == .None {
			accepted += 1
		} else {
			testing.expect_value(t, f.err, Error.Out_Of_Memory)
			refused += 1
		}
		ctx2: Save_Context
		again: [dynamic]Saved_Part
		save_parts(back, &ctx2, &again)
		save_context_destroy(&ctx2)
		reloaded, rerr := load_parts(t, again[:])
		testing.expectf(t, rerr == .None, "after write %d the owner block's partitions load with %v", i, rerr)
		if reloaded != nil {
			destroy(reloaded)
		}
		saved_destroy(&again)
		free_all(context.temp_allocator)
	}
	testing.expectf(t, accepted > 0 && refused > 0, "%d writes accepted, %d refused", accepted, refused)
	testing.expect(t, part_uid(p) < CODEC_UID_LIMIT)
}
