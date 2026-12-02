package jsondoc

import "base:intrinsics"
import "base:runtime"
import "core:mem"

MAX_TEXT_BYTES :: 512 * 1024 * 1024
MAX_ITEMS :: 16 * 1024 * 1024
MAX_DEPTH :: 127
MAX_PATH_STEPS :: 1024
MAP_MEMBERS :: 16
INLINE_TEXT :: 8

OUT_OF_MEMORY :: "ERR out of memory"
SIZE_LIMIT :: "ERR JSON size limit exceeded"
DEPTH_LIMIT :: "ERR recursion limit exceeded"

Null :: struct {}

Array :: struct {
	items: []^Value,
	room: int,
}

MEMBER_LONG :: 0xffff
MEMBER_EDITED_LONG :: MEMBER_LONG - 1
EDIT_MEMBER_BYTES :: size_of(string) + size_of(^Value)

edit_allocator: mem.Allocator_Proc
edit_name_length: proc "contextless" (name: rawptr) -> int

edit_layout :: #force_inline proc "contextless" (allocator: mem.Allocator) -> bool {
	return edit_allocator != nil && allocator.procedure == edit_allocator
}

member_width :: #force_inline proc "contextless" (editing: bool) -> int {
	return EDIT_MEMBER_BYTES if editing else size_of(Member)
}

Member :: struct {
	label: u64,
	value: ^Value,
}

member_name :: #force_inline proc "contextless" (m: Member) -> string {
	size := int(m.label >> 48)
	bytes := ([^]u8)(uintptr(m.label & (1 << 48 - 1)))
	if size == MEMBER_LONG {
		size = (^int)(uintptr(bytes) - size_of(int))^
	} else if size == MEMBER_EDITED_LONG {
		size = edit_name_length(bytes)
	}
	return string(bytes[:size])
}

member_name_bytes :: #force_inline proc "contextless" (m: Member) -> (rawptr, int) {
	size := int(m.label >> 48)
	bytes := uintptr(m.label & (1 << 48 - 1))
	if size == MEMBER_LONG {
		return rawptr(bytes - size_of(int)), (^int)(bytes - size_of(int))^ + size_of(int)
	}
	if size == MEMBER_EDITED_LONG {
		size = edit_name_length(rawptr(bytes))
	}
	return rawptr(bytes), size
}

member_make :: proc(name: string, value: ^Value, allocator: mem.Allocator) -> (Member, bool) {
	if len(name) < MEMBER_EDITED_LONG || edit_layout(allocator) {
		at := uintptr(raw_data(name))
		if at >> 48 != 0 {
			return {}, false
		}
		return {u64(at) | u64(min(len(name), MEMBER_EDITED_LONG)) << 48, value}, true
	}
	block, err := mem.alloc(len(name) + size_of(int), align_of(int), allocator)
	if err != nil || block == nil || uintptr(block) >> 48 != 0 {
		if block != nil {
			mem.free_with_size(block, len(name) + size_of(int), allocator)
		}
		return {}, false
	}
	(^int)(block)^ = len(name)
	bytes := uintptr(block) + size_of(int)
	intrinsics.mem_copy_non_overlapping(rawptr(bytes), raw_data(name), len(name))
	return {u64(bytes) | MEMBER_LONG << 48, value}, true
}

member_free_name :: proc(m: Member, allocator: mem.Allocator) {
	if block, size := member_name_bytes(m); size > 0 {
		mem.free_with_size(block, size, allocator)
	}
}

Object :: struct {
	members: []Member,
	room: int,
	by_name: ^map[string]int,
}

items_reserve :: proc(a: ^Array, room: int, allocator: mem.Allocator) -> bool {
	if room <= a.room {
		return true
	}
	p, err := mem.resize(raw_data(a.items), a.room * size_of(^Value), room * size_of(^Value), align_of(^Value), allocator)
	if err != nil {
		return false
	}
	a.items = ([^]^Value)(p)[:len(a.items)]
	a.room = room
	return true
}

members_reserve :: proc(o: ^Object, room: int, allocator: mem.Allocator) -> bool {
	if room <= o.room {
		return true
	}
	width := member_width(edit_layout(allocator))
	p, err := mem.resize(raw_data(o.members), o.room * width, room * width, align_of(Member), allocator)
	if err != nil {
		return false
	}
	o.members = ([^]Member)(p)[:len(o.members)]
	o.room = room
	return true
}

Data :: union {
	Null,
	bool,
	i64,
	u64,
	f64,
	string,
	^Array,
	^Object,
	^Packed,
}

Kind :: enum u8 {
	Nil, Null, False, True, Signed, Unsigned, Double, Text, Array, Object, Packed,
}

PACKED_WORDS :: 9
PACKED_ITEMS :: 4096

Packed :: struct {
	count: u32,
	width: u8,
	tag: u8,
	spare: u16,
}

packed_tag :: #force_inline proc "contextless" (v: ^Value) -> u8 {
	if v.kind == .Text {
		return u8(Kind.Text) | (u8(v.charge - 8) << 4)
	}
	return u8(v.kind) | (u8(v.narrow) << 4)
}

tag_charge :: #force_inline proc "contextless" (tag: u8) -> int {
	#partial switch Kind(tag & 15) {
	case .Text:
		return 8 + int(tag >> 4)
	case .Unsigned, .Double:
		return 16
	case:
		return 8
	}
}

packed_bytes :: #force_inline proc "contextless" (count, width: int) -> int {
	return size_of(Packed) + count * width
}

packed_data :: #force_inline proc "contextless" (p: ^Packed) -> [^]u8 {
	return ([^]u8)(uintptr(p) + size_of(Packed))
}

Packed_Plan :: struct {
	tag: u8,
	started, mixed, wide, widest: bool,
	lo, hi: i64,
}

half_exact :: #force_inline proc "contextless" (bits: u64) -> bool {
	if bits << 1 == 0 {
		return true
	}
	exponent := int((bits >> 52) & 0x7ff) - 1023
	return -14 <= exponent && exponent <= 15 && bits & (1 << 42 - 1) == 0
}

half_pack :: #force_inline proc "contextless" (bits: u64) -> u16 {
	sign := u16(bits >> 63) << 15
	if bits << 1 == 0 {
		return sign
	}
	exponent := u16(int((bits >> 52) & 0x7ff) - 1023 + 15)
	return sign | exponent << 10 | u16((bits >> 42) & 1023)
}

half_unpack :: #force_inline proc "contextless" (half: u16) -> u64 {
	sign := u64(half >> 15) << 63
	if half << 1 == 0 {
		return sign
	}
	exponent := u64(int((half >> 10) & 31) - 15 + 1023)
	return sign | exponent << 52 | u64(half & 1023) << 42
}

plan_add :: #force_inline proc "contextless" (plan: ^Packed_Plan, item: ^Value) -> bool {
	#partial switch item.kind {
	case .Signed, .Unsigned, .Double:
	case .Null, .False, .True:
		if item.narrow != .Normal {
			return false
		}
		plan.mixed = true
	case .Text:
		if item.narrow != .Normal || item.charge - 8 > INLINE_TEXT {
			return false
		}
		plan.mixed = true
	case:
		return false
	}
	tag := packed_tag(item)
	if !plan.started {
		plan.started = true
		plan.tag = tag
		plan.lo, plan.hi = max(i64), min(i64)
	}
	plan.mixed = plan.mixed || tag != plan.tag
	if item.kind == .Double {
		if !plan.wide && !half_exact(item.payload) {
			plan.wide = true
		}
		if plan.wide && !plan.widest && transmute(u64)f64(f32(transmute(f64)item.payload)) != item.payload {
			plan.widest = true
		}
	} else if item.kind == .Signed {
		plan.lo, plan.hi = min(plan.lo, i64(item.payload)), max(plan.hi, i64(item.payload))
	}
	return true
}

plan_width :: proc "contextless" (plan: ^Packed_Plan) -> int {
	if plan.mixed {
		return PACKED_WORDS
	}
	#partial switch Kind(plan.tag & 15) {
	case .Double:
		if !plan.wide {
			return 2
		}
		if !plan.widest {
			return 4
		}
	case .Signed:
		if plan.lo >= i64(min(i8)) && plan.hi <= i64(max(i8)) {
			return 1
		}
		if plan.lo >= i64(min(i16)) && plan.hi <= i64(max(i16)) {
			return 2
		}
		if plan.lo >= i64(min(i32)) && plan.hi <= i64(max(i32)) {
			return 4
		}
	case:
	}
	return 8
}

packed_plan :: proc "contextless" (items: []^Value) -> (width: int, tag: u8, ok: bool) {
	if len(items) == 0 || len(items) > PACKED_ITEMS {
		return 0, 0, false
	}
	plan: Packed_Plan
	for item in items {
		if !plan_add(&plan, item) {
			return 0, 0, false
		}
	}
	width = plan_width(&plan)
	return width, 0 if width == PACKED_WORDS else plan.tag, true
}

packed_pair :: #force_inline proc "contextless" (word: u64, tag: u8) -> (v: Value) {
	v.kind = Kind(tag & 15)
	if v.kind != .Text {
		v.narrow = Float_Format(tag >> 4)
	}
	v.charge = tag_charge(tag)
	v.payload = word
	return
}

packed_from_pairs :: proc(words: []u64, tags: []u8, narrow: Float_Format, allocator: mem.Allocator) -> ^Value {
	plan: Packed_Plan
	total := 8
	for word, i in words {
		item := packed_pair(word, tags[i])
		plan_add(&plan, &item)
		total += item.charge
	}
	width := plan_width(&plan)
	v := new_value(nil, allocator)
	if v == nil {
		return nil
	}
	block, err := mem.alloc(packed_bytes(len(words), width), align_of(Packed), allocator)
	if err != nil || block == nil {
		free_node(v, allocator)
		return nil
	}
	p := (^Packed)(block)
	p^ = {count = u32(len(words)), width = u8(width), tag = 0 if width == PACKED_WORDS else plan.tag}
	for word, i in words {
		item := packed_pair(word, tags[i])
		packed_store(p, i, &item)
	}
	v.charge = total
	v.narrow = narrow
	v.kind = .Packed
	v.payload = u64(uintptr(p))
	return v
}

packed_store :: proc "contextless" (p: ^Packed, i: int, item: ^Value) {
	data := packed_data(p)
	if p.width == PACKED_WORDS {
		word := item.payload
		if item.borrowed_text {
			word = 0
			text, _ := value_data(item).(string)
			intrinsics.mem_copy_non_overlapping(&word, raw_data(text), len(text))
		}
		intrinsics.mem_copy_non_overlapping(&data[i * 8], &word, 8)
		data[int(p.count) * 8 + i] = packed_tag(item)
		return
	}
	width := int(p.width)
	if Kind(p.tag & 15) == .Double {
		n := transmute(f64)item.payload
		switch width {
		case 2:
			h := half_pack(item.payload)
			intrinsics.mem_copy_non_overlapping(&data[i * 2], &h, 2)
		case 4:
			s := f32(n)
			intrinsics.mem_copy_non_overlapping(&data[i * 4], &s, 4)
		case:
			intrinsics.mem_copy_non_overlapping(&data[i * 8], &n, 8)
		}
		return
	}
	word := item.payload
	intrinsics.mem_copy_non_overlapping(&data[i * width], &word, width)
}

packed_item :: proc "contextless" (v: ^Value, i: int, slot: ^Value) -> ^Value {
	p := (^Packed)(uintptr(v.payload))
	data := packed_data(p)
	tag := p.tag
	word: u64
	if p.width == PACKED_WORDS {
		intrinsics.mem_copy_non_overlapping(&word, &data[i * 8], 8)
		tag = data[int(p.count) * 8 + i]
	} else if Kind(tag & 15) == .Double {
		switch p.width {
		case 2:
			h: u16
			intrinsics.mem_copy_non_overlapping(&h, &data[i * 2], 2)
			word = half_unpack(h)
		case 4:
			s: f32
			intrinsics.mem_copy_non_overlapping(&s, &data[i * 4], 4)
			word = transmute(u64)f64(s)
		case:
			intrinsics.mem_copy_non_overlapping(&word, &data[i * 8], 8)
		}
	} else {
		switch p.width {
		case 1:
			word = u64(i64((^i8)(&data[i])^))
		case 2:
			n: i16
			intrinsics.mem_copy_non_overlapping(&n, &data[i * 2], 2)
			word = u64(i64(n))
		case 4:
			n: i32
			intrinsics.mem_copy_non_overlapping(&n, &data[i * 4], 4)
			word = u64(i64(n))
		case:
			intrinsics.mem_copy_non_overlapping(&word, &data[i * 8], 8)
		}
	}
	slot^ = {}
	slot.parent = v
	slot.kind = Kind(tag & 15)
	if slot.kind != .Text {
		slot.narrow = Float_Format(tag >> 4)
	}
	slot.charge = tag_charge(tag)
	slot.payload = word
	return slot
}

packed_charge :: proc "contextless" (v: ^Value) -> int {
	p := (^Packed)(uintptr(v.payload))
	count := int(p.count)
	if p.width != PACKED_WORDS {
		return 8 + count * (8 if Kind(p.tag & 15) == .Signed else 16)
	}
	total := 8
	tags := packed_data(p)[count * 8:]
	for i in 0 ..< count {
		total += tag_charge(tags[i])
	}
	return total
}

as_packed :: #force_inline proc "contextless" (v: ^Value) -> ^Packed {
	if v == nil || v.kind != .Packed {
		return nil
	}
	return (^Packed)(uintptr(v.payload))
}

is_array :: #force_inline proc "contextless" (v: ^Value) -> bool {
	return v != nil && (v.kind == .Array || v.kind == .Packed)
}

array_count :: #force_inline proc "contextless" (v: ^Value) -> (int, bool) {
	if v == nil {
		return 0, false
	}
	if v.kind == .Array {
		return len((^Array)(uintptr(v.payload)).items), true
	}
	if v.kind == .Packed {
		return int((^Packed)(uintptr(v.payload)).count), true
	}
	return 0, false
}

array_item :: #force_inline proc "contextless" (v: ^Value, i: int, slot: ^Value) -> ^Value {
	if v.kind == .Array {
		return (^Array)(uintptr(v.payload)).items[i]
	}
	return packed_item(v, i, slot)
}

first_item :: proc(v: ^Value, allocator: mem.Allocator) -> ^Value {
	count, listed := array_count(v)
	if !listed || count == 0 {
		return v
	}
	if v.kind == .Array {
		return (^Array)(uintptr(v.payload)).items[0]
	}
	slot, err := new(Value, allocator)
	if err != nil {
		return nil
	}
	return packed_item(v, 0, slot)
}

packed_make :: proc(items: []^Value, width: int, tag: u8, narrow: Float_Format, allocator: mem.Allocator) -> ^Value {
	v := new_value(nil, allocator)
	if v == nil {
		return nil
	}
	block, err := mem.alloc(packed_bytes(len(items), width), align_of(Packed), allocator)
	if err != nil || block == nil {
		free_node(v, allocator)
		return nil
	}
	p := (^Packed)(block)
	p^ = {count = u32(len(items)), width = u8(width), tag = tag}
	total := 8
	for item, i in items {
		packed_store(p, i, item)
		total += item.charge
	}
	v.charge = total
	v.narrow = narrow
	v.kind = .Packed
	v.payload = u64(uintptr(p))
	return v
}

array_unpack :: proc(v: ^Value, allocator: mem.Allocator) -> bool {
	p := as_packed(v)
	if p == nil {
		return true
	}
	count := int(p.count)
	a, err := new(Array, allocator)
	if err != nil {
		return false
	}
	if !items_reserve(a, count, allocator) {
		free_node(a, allocator)
		return false
	}
	for i in 0 ..< count {
		item, item_err := new(Value, allocator)
		if item_err != nil {
			for made in raw_data(a.items)[:i] {
				free_node(made, allocator)
			}
			mem.free_with_size(raw_data(a.items), a.room * size_of(^Value), allocator)
			free_node(a, allocator)
			return false
		}
		packed_item(v, i, item)
		raw_data(a.items)[i] = item
	}
	a.items = raw_data(a.items)[:count]
	mem.free_with_size(p, packed_bytes(count, int(p.width)), allocator)
	v.kind = .Array
	v.payload = u64(uintptr(a))
	return true
}

Value :: struct {
	parent: ^Value,
	using metadata: bit_field u64 {
		charge: int | 52,
		kind: Kind | 4,
		narrow: Float_Format | 3,
		detached: bool | 1,
		borrowed_text: bool | 1,
	},
	payload: u64,
}

value_data :: #force_inline proc "contextless" (v: ^Value) -> Data {
	switch v.kind {
	case .Nil:
		return nil
	case .Null:
		return Null{}
	case .False:
		return false
	case .True:
		return true
	case .Signed:
		return i64(v.payload)
	case .Unsigned:
		return v.payload
	case .Double:
		return transmute(f64)v.payload
	case .Text:
		size := v.charge - 8
		if size <= INLINE_TEXT && !v.borrowed_text {
			return string(([^]u8)(&v.payload)[:size])
		}
		return string(([^]u8)(uintptr(v.payload))[:size])
	case .Array:
		return (^Array)(uintptr(v.payload))
	case .Object:
		return (^Object)(uintptr(v.payload))
	case .Packed:
		return (^Packed)(uintptr(v.payload))
	}
	return nil
}

set_data :: #force_inline proc "contextless" (v: ^Value, data: Data) {
	v.borrowed_text = false
	switch d in data {
	case Null:
		v.kind = .Null
		v.payload = 0
	case bool:
		v.kind = .True if d else .False
		v.payload = 0
	case i64:
		v.kind = .Signed
		v.payload = u64(d)
	case u64:
		v.kind = .Unsigned
		v.payload = d
	case f64:
		v.kind = .Double
		v.payload = transmute(u64)d
	case string:
		assert_contextless(v.charge == 8 + len(d))
		v.kind = .Text
		if len(d) <= INLINE_TEXT {
			word: u64
			intrinsics.mem_copy(&word, raw_data(d), len(d))
			v.payload = word
		} else {
			v.payload = u64(uintptr(raw_data(d)))
		}
	case ^Array:
		v.kind = .Array
		v.payload = u64(uintptr(d))
	case ^Object:
		v.kind = .Object
		v.payload = u64(uintptr(d))
	case ^Packed:
		v.kind = .Packed
		v.payload = u64(uintptr(d))
	case:
		v.kind = .Nil
		v.payload = 0
	}
}

Document :: struct {
	root: ^Value,
	allocator: mem.Allocator,
}

init :: proc(allocator := context.allocator) -> Document {
	return {allocator = allocator}
}

destroy :: proc(doc: ^Document) {
	release(doc.root, doc.allocator)
	doc.root = nil
}

replace_root :: proc(doc: ^Document, v: ^Value) {
	release(doc.root, doc.allocator)
	doc.root = v
}

charge :: proc(v: ^Value) -> int {
	return 0 if v == nil else v.charge
}

Held_Proc :: #type proc "contextless" (p: rawptr, size: int) -> int

@(thread_local)
debug_held: Held_Proc

@(thread_local)
debug_path: bool

@(thread_local)
debug_editing: bool

Value_Held_Proc :: #type proc "contextless" (v: ^Value) -> int

@(thread_local)
debug_value: Value_Held_Proc

Reserve_Proc :: #type proc "contextless" (allocator: mem.Allocator, source: ^Value)

document_reserve: Reserve_Proc

Swap_Result :: enum {
	Skipped, Done, Failed,
}

Swap_Proc :: #type proc(doc: ^Document, source: ^Value) -> Swap_Result

document_swap: Swap_Proc

document_edit: proc(doc: ^Document, path: Path, source: ^Value, merge: bool) -> bool

reserve_clone :: proc(source: ^Value, allocator: mem.Allocator) {
	if document_reserve != nil {
		document_reserve(allocator, source)
	}
}

block_footprint :: proc "contextless" (size, limit: int) -> int {
	return 0 if size > limit else (size + 7) &~ 7
}

clone_footprint :: proc "contextless" (v: ^Value, limit: int, editing := false) -> int {
	if v == nil {
		return 0
	}
	total := block_footprint(size_of(Value), limit)
	#partial switch node in value_data(v) {
	case string:
		if len(node) > INLINE_TEXT {
			total += block_footprint(len(node), limit)
		}
	case ^Array:
		if width, _, packs := packed_plan(node.items); packs && !editing {
			total += block_footprint(packed_bytes(len(node.items), width), limit)
			break
		}
		total += block_footprint(size_of(Array), limit) + block_footprint(len(node.items) * size_of(^Value), limit)
		for child in node.items {
			total += clone_footprint(child, limit, editing)
		}
	case ^Packed:
		count := int(node.count)
		if editing {
			total += block_footprint(size_of(Array), limit) + block_footprint(count * size_of(^Value), limit) + count * block_footprint(size_of(Value), limit)
		} else {
			total += block_footprint(packed_bytes(count, int(node.width)), limit)
		}
	case ^Object:
		total += block_footprint(size_of(Object), limit) + block_footprint(len(node.members) * member_width(editing), limit)
		if len(node.members) > MAP_MEMBERS {
			total += block_footprint(size_of(map[string]int), limit)
		}
		for member in node.members {
			_, name_size := member_name_bytes(member)
			total += block_footprint(name_size, limit) + clone_footprint(member.value, limit, editing)
		}
	case:
	}
	return total
}

free_node :: proc(p: ^$T, allocator: mem.Allocator) {
	mem.free_with_size(p, size_of(T), allocator)
}

debug_memory :: proc(v: ^Value) -> int {
	if debug_held == nil {
		return charge(v)
	}
	if debug_value != nil && v != nil {
		return debug_value(v)
	}
	return held_memory(v, debug_held, debug_path, debug_editing)
}

held_memory :: proc(v: ^Value, held: Held_Proc, path := false, editing := false) -> int {
	if v == nil {
		return 0
	}
	if host := as_packed(v.parent); host != nil && !path {
		return int(host.width)
	}
	total := held(v, size_of(Value))
	#partial switch node in value_data(v) {
	case ^Packed:
		if path {
			count := int(node.count)
			return total + held(nil, size_of(Array)) + held(nil, count * size_of(^Value)) + count * held(nil, size_of(Value))
		}
		total += held(node, packed_bytes(int(node.count), int(node.width)))
	case string:
		if len(node) > INLINE_TEXT {
			total += held(raw_data(node), len(node))
		}
	case ^Array:
		total += held(node, size_of(Array))
		if node.room > 0 {
			total += held(raw_data(node.items), node.room * size_of(^Value))
		}
		for child in node.items {
			total += held_memory(child, held, path, editing)
		}
	case ^Object:
		total += held(node, size_of(Object))
		if node.room > 0 {
			if path {
				total += held(nil, node.room * EDIT_MEMBER_BYTES)
			} else {
				total += held(raw_data(node.members), node.room * member_width(editing))
			}
		}
		if node.by_name != nil {
			total += held(node.by_name, size_of(map[string]int))
			raw := transmute(runtime.Raw_Map)node.by_name^
			if data := runtime.map_data(raw); data != 0 {
				total += held(rawptr(data), int(runtime.map_total_allocation_size(uintptr(runtime.map_cap(raw)), runtime.map_info(map[string]int))))
			}
		}
		for member in node.members {
			if path {
				total += held(nil, len(member_name(member)))
			} else if block, name_size := member_name_bytes(member); name_size > 0 {
				total += held(block, name_size)
			}
			total += held_memory(member.value, held, path, editing)
		}
	case:
	}
	return total
}

content_memory :: proc(v: ^Value) -> int {
	if v == nil {
		return 0
	}
	total := local_charge(value_data(v))
	#partial switch node in value_data(v) {
	case ^Packed:
		return packed_charge(v)
	case ^Array:
		for child in node.items {
			total += content_memory(child)
		}
	case ^Object:
		for member in node.members {
			total += member_charge(member_name(member)) + content_memory(member.value)
		}
	case:
	}
	return total
}

local_charge :: proc(data: Data) -> int {
	#partial switch v in data {
	case string:
		return 8 + len(v)
	case u64, f64:
		return 16
	case:
		return 8
	}
}

member_charge :: proc "contextless" (name: string) -> int {
	return 8 + len(name)
}

adjust_charge :: proc(v: ^Value, delta: int) {
	for node := v; node != nil; node = node.parent {
		node.charge += delta
	}
}

scalar :: proc(data: Data) -> (v: Value) {
	v.charge = local_charge(data)
	set_data(&v, data)
	return
}

new_value :: proc(data: Data, allocator: mem.Allocator) -> ^Value {
	value, err := new(Value, allocator)
	if err != nil {
		return nil
	}
	value.charge = local_charge(data)
	set_data(value, data)
	return value
}

copy_text :: proc(s: string, allocator: mem.Allocator) -> (string, bool) {
	if len(s) == 0 {
		return "", true
	}
	buf, err := make([]u8, len(s), allocator)
	if err != nil {
		return "", false
	}
	copy(buf, s)
	return string(buf), true
}

free_text :: proc(s: string, allocator: mem.Allocator) {
	if len(s) > 0 {
		delete(s, allocator)
	}
}

make_array :: proc(allocator: mem.Allocator) -> ^Value {
	v := new_value(nil, allocator)
	if v == nil {
		return nil
	}
	a, err := new(Array, allocator)
	if err != nil {
		free_node(v, allocator)
		return nil
	}
	set_data(v, a)
	return v
}

make_object :: proc(allocator: mem.Allocator) -> ^Value {
	v := new_value(nil, allocator)
	if v == nil {
		return nil
	}
	o, err := new(Object, allocator)
	if err != nil {
		free_node(v, allocator)
		return nil
	}
	set_data(v, o)
	return v
}

text_value :: proc(owned: string, allocator: mem.Allocator) -> ^Value {
	v := new_value(owned, allocator)
	if v == nil || len(owned) <= INLINE_TEXT {
		free_text(owned, allocator)
	}
	return v
}

text_refit :: proc(v: ^Value, old: string, size: int, allocator: mem.Allocator) -> []u8 {
	p, err := mem.resize(raw_data(old), len(old), size, 1, allocator)
	if err != nil || p == nil {
		return nil
	}
	room := ([^]u8)(p)[:size]
	adjust_charge(v, size - len(old))
	v.narrow = .Normal
	set_data(v, string(room))
	return room
}

release_data :: proc(data: Data, allocator: mem.Allocator) {
	#partial switch v in data {
	case string:
		if len(v) > INLINE_TEXT {
			free_text(v, allocator)
		}
	case ^Array:
		for item in v.items {
			release(item, allocator)
		}
		mem.free_with_size(raw_data(v.items), v.room * size_of(^Value), allocator)
		free_node(v, allocator)
	case ^Object:
		if v.by_name != nil {
			delete(v.by_name^)
			free_node(v.by_name, allocator)
		}
		for member in v.members {
			member_free_name(member, allocator)
			release(member.value, allocator)
		}
		mem.free_with_size(raw_data(v.members), v.room * member_width(edit_layout(allocator)), allocator)
		free_node(v, allocator)
	case ^Packed:
		mem.free_with_size(v, packed_bytes(int(v.count), int(v.width)), allocator)
	case:
	}
}

release :: proc(v: ^Value, allocator: mem.Allocator) {
	if v != nil {
		release_data(value_data(v), allocator)
		free_node(v, allocator)
	}
}

clone :: proc(v: ^Value, allocator: mem.Allocator, native_order := false) -> ^Value {
	if v == nil {
		return nil
	}
	#partial switch data in value_data(v) {
	case string:
		if native_order {
			s, ok := copy_text(data, allocator)
			return text_value(s, allocator) if ok else nil
		}
		if len(data) <= INLINE_TEXT {
			return new_value(data, allocator)
		}
		s, ok := copy_text(data, allocator)
		if !ok {
			return nil
		}
		out := new_value(s, allocator)
		if out == nil {
			free_text(s, allocator)
		}
		return out
	case ^Packed:
		if edit_layout(allocator) {
			return clone_array(v, int(data.count), allocator, native_order)
		}
		out := new_value(nil, allocator)
		if out == nil {
			return nil
		}
		size := packed_bytes(int(data.count), int(data.width))
		block, err := mem.alloc(size, align_of(Packed), allocator)
		if err != nil || block == nil {
			free_node(out, allocator)
			return nil
		}
		intrinsics.mem_copy_non_overlapping(block, data, size)
		out.charge = v.charge
		out.narrow = v.narrow
		out.kind = .Packed
		out.payload = u64(uintptr(block))
		return out
	case ^Array:
		if width, tag, packs := packed_plan(data.items); packs && !edit_layout(allocator) {
			return packed_make(data.items, width, tag, v.narrow, allocator)
		}
		return clone_array(v, len(data.items), allocator, native_order)
	case ^Object:
		out := make_object(allocator)
		if out == nil {
			return nil
		}
		if !members_reserve(as_object(out), len(data.members), allocator) {
			release(out, allocator)
			return nil
		}
		for member in data.members {
			name: string
			ok := true
			if native_order {
				name, ok = copy_text(member_name(member), allocator)
			}
			item := clone(member.value, allocator, native_order)
			if !native_order {
				name, ok = copy_text(member_name(member), allocator)
			}
			if item == nil || !ok || object_add(out, name, item, allocator) != "" {
				free_text(name, allocator)
				release(item, allocator)
				release(out, allocator)
				return nil
			}
		}
		return out
	case:
		out := new_value(value_data(v), allocator)
		if out != nil {
			out.narrow = v.narrow
		}
		return out
	}
}

clone_array :: proc(v: ^Value, count: int, allocator: mem.Allocator, native_order: bool) -> ^Value {
	out := make_array(allocator)
	if out == nil {
		return nil
	}
	out.narrow = v.narrow
	if !items_reserve(as_array(out), count, allocator) {
		release(out, allocator)
		return nil
	}
	for i in 0 ..< count {
		slot: Value
		item := clone(array_item(v, i, &slot), allocator, native_order)
		if item == nil || array_add(out, item, allocator) != "" {
			release(item, allocator)
			release(out, allocator)
			return nil
		}
	}
	return out
}

replace :: proc(v, replacement: ^Value, allocator: mem.Allocator) {
	old := value_data(v)
	adjust_charge(v, replacement.charge - v.charge)
	release_data(old, allocator)
	v.narrow = replacement.narrow
	set_data(v, value_data(replacement))
	#partial switch data in value_data(v) {
	case ^Array:
		for child in data.items {
			child.parent = v
		}
	case ^Object:
		for member in data.members {
			member.value.parent = v
		}
	case:
	}
	free_node(replacement, allocator)
}

array_add :: proc(v, item: ^Value, allocator: mem.Allocator) -> string {
	a := as_array(v)
	count := len(a.items)
	if count >= MAX_ITEMS {
		return SIZE_LIMIT
	}
	if !items_reserve(a, counts_capacity(count + 1, a.room), allocator) {
		return OUT_OF_MEMORY
	}
	a.items = raw_data(a.items)[:count + 1]
	a.items[count] = item
	item.parent = v
	adjust_charge(v, item.charge)
	return ""
}

array_remove :: proc(v: ^Value, index: int) -> ^Value {
	a := as_array(v)
	child := a.items[index]
	copy(a.items[index:], a.items[index + 1:])
	a.items = a.items[:len(a.items) - 1]
	child.parent = nil
	adjust_charge(v, -child.charge)
	return child
}

object_index :: proc(o: ^Object, name: string) -> int {
	if o.by_name != nil {
		index, found := o.by_name[name]
		return index if found else -1
	}
	for member, index in o.members {
		if member_name(member) == name {
			return index
		}
	}
	return -1
}

object_lookup :: proc(o: ^Object, name: string) -> ^Value {
	index := object_index(o, name)
	if index < 0 {
		return nil
	}
	return o.members[index].value
}

object_add :: proc(v: ^Value, name: string, item: ^Value, allocator: mem.Allocator) -> string {
	o := as_object(v)
	index := object_index(o, name)
	if index >= 0 {
		free_text(name, allocator)
		replace(o.members[index].value, item, allocator)
		return ""
	}
	count := len(o.members)
	if count >= MAX_ITEMS {
		return SIZE_LIMIT
	}
	if !members_reserve(o, counts_capacity(count + 1, o.room), allocator) {
		return OUT_OF_MEMORY
	}
	if o.by_name == nil && count >= MAP_MEMBERS {
		lookup, lookup_err := new(map[string]int, allocator)
		if lookup_err != nil {
			return OUT_OF_MEMORY
		}
		made, err := make(map[string]int, 16, allocator)
		if err != nil {
			free_node(lookup, allocator)
			return OUT_OF_MEMORY
		}
		lookup^ = made
		for member, pos in o.members {
			if map_insert(lookup, member_name(member), pos) == nil {
				delete(lookup^)
				free_node(lookup, allocator)
				return OUT_OF_MEMORY
			}
		}
		o.by_name = lookup
	}
	member, made := member_make(name, item, allocator)
	if !made {
		return OUT_OF_MEMORY
	}
	if o.by_name != nil && map_insert(o.by_name, member_name(member), count) == nil {
		if member.label >> 48 == MEMBER_LONG {
			member_free_name(member, allocator)
		}
		return OUT_OF_MEMORY
	}
	if member.label >> 48 == MEMBER_LONG {
		free_text(name, allocator)
	}
	o.members = raw_data(o.members)[:count + 1]
	o.members[count] = member
	item.parent = v
	adjust_charge(v, member_charge(member_name(member)) + item.charge)
	return ""
}

counts_capacity :: proc(need, capacity: int) -> int {
	if need <= capacity {
		return capacity
	}
	return max(need, min(MAX_ITEMS, max(4, capacity * 2)))
}

edit_capacity :: proc(need, capacity: int) -> int {
	if need <= capacity {
		return capacity
	}
	return max(need, min(MAX_ITEMS, capacity + max(2, capacity / 2)))
}

object_remove :: proc(v: ^Value, index: int, allocator: mem.Allocator) -> ^Value {
	o := as_object(v)
	member := o.members[index]
	name := member_name(member)
	last := len(o.members) - 1
	if o.by_name != nil {
		delete_key(o.by_name, name)
		if index < last {
			o.by_name[member_name(o.members[last])] = index
		}
	}
	o.members[index] = o.members[last]
	o.members = o.members[:last]
	adjust_charge(v, -member_charge(name) - member.value.charge)
	member_free_name(member, allocator)
	member.value.parent = nil
	return member.value
}

type_name :: proc(v: ^Value) -> string {
	#partial switch data in value_data(v) {
	case Null:
		return "null"
	case bool:
		return "boolean"
	case i64, u64:
		return "integer"
	case f64:
		return "number"
	case string:
		return "string"
	case ^Array, ^Packed:
		return "array"
	case ^Object:
		return "object"
	case:
		return ""
	}
}

number :: proc(v: ^Value) -> (f64, bool) {
	if v != nil {
		#partial switch n in value_data(v) {
		case i64:
			return f64(n), true
		case u64:
			return f64(n), true
		case f64:
			return n, true
		case:
		}
	}
	return 0, false
}

is_container :: proc(v: ^Value) -> bool {
	return is_array(v) || as_object(v) != nil
}

depth :: proc(v: ^Value) -> int {
	max_child := 0
	#partial switch a in value_data(v) {
	case ^Packed:
		return 1
	case ^Array:
		for child in a.items {
			max_child = max(max_child, depth(child))
		}
	case ^Object:
		for member in a.members {
			max_child = max(max_child, depth(member.value))
		}
	case:
		return 0
	}
	return 1 + max_child
}

parent_depth :: proc(v: ^Value) -> int {
	n := 0
	for p := v.parent; p != nil; p = p.parent {
		n += 1
	}
	return n
}

as_array :: proc(v: ^Value) -> ^Array {
	if v == nil {
		return nil
	}
	when ODIN_DEBUG || ODIN_TEST {
		assert(v.kind != .Packed)
	}
	if v.kind != .Array {
		return nil
	}
	return (^Array)(uintptr(v.payload))
}

as_object :: proc "contextless" (v: ^Value) -> ^Object {
	if v == nil {
		return nil
	}
	if v.kind != .Object {
		return nil
	}
	return (^Object)(uintptr(v.payload))
}
