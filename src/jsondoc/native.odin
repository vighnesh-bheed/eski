package jsondoc

import "core:math"
import "core:mem"
import "core:strconv"
import "core:unicode/utf8"
import "../rdb"

Native_Kind :: enum u8 {
	Null, False, True, Signed, Unsigned, Double, Text, Array, Object,
}

native_measure :: proc(v: ^Value, nodes: ^int) -> int {
	nodes^ += 1
	size := 1
	#partial switch data in value_data(v) {
	case i64, u64, f64:
		size += 8
	case string:
		size += 8 + len(data)
	case ^Packed:
		size += 8
		for i in 0 ..< int(data.count) {
			slot: Value
			size += native_measure(packed_item(v, i, &slot), nodes)
		}
	case ^Array:
		size += 8
		for child in data.items {
			size += native_measure(child, nodes)
		}
	case ^Object:
		size += 8
		for member in data.members {
			size += 8 + len(member_name(member)) + native_measure(member.value, nodes)
		}
	}
	return size
}

Native_Sink :: struct {
	data: rawptr,
	write: proc (data: rawptr, bytes: []u8),
}

native_write_tag :: proc (sink: Native_Sink, kind: Native_Kind, format := Float_Format.Normal) {
	tag := [1]u8{u8(kind) | (u8(format) << 4)}
	sink.write(sink.data, tag[:])
}

native_write_word :: proc (sink: Native_Sink, word: u64) {
	bytes: [8]u8
	for &byte, i in bytes {
		byte = u8(word >> (8 * uint(i)))
	}
	sink.write(sink.data, bytes[:])
}

native_write_text :: proc (sink: Native_Sink, text: string) {
	native_write_word(sink, u64(len(text)))
	sink.write(sink.data, transmute([]u8)text)
}

native_write :: proc (sink: Native_Sink, v: ^Value) {
	switch data in value_data(v) {
	case Null:
		native_write_tag(sink, .Null)
	case bool:
		native_write_tag(sink, .True if data else .False)
	case i64:
		native_write_tag(sink, .Signed)
		native_write_word(sink, u64(data))
	case u64:
		native_write_tag(sink, .Unsigned)
		native_write_word(sink, data)
	case f64:
		native_write_tag(sink, .Double, v.narrow)
		native_write_word(sink, transmute(u64)data)
	case string:
		native_write_tag(sink, .Text)
		native_write_text(sink, data)
	case ^Packed:
		native_write_tag(sink, .Array, v.narrow)
		native_write_word(sink, u64(data.count))
		for i in 0 ..< int(data.count) {
			slot: Value
			native_write(sink, packed_item(v, i, &slot))
		}
	case ^Array:
		native_write_tag(sink, .Array, v.narrow)
		native_write_word(sink, u64(len(data.items)))
		for child in data.items {
			native_write(sink, child)
		}
	case ^Object:
		native_write_tag(sink, .Object)
		native_write_word(sink, u64(len(data.members)))
		for member in data.members {
			native_write_text(sink, member_name(member))
			native_write(sink, member.value)
		}
	}
}

Native_Reader :: struct {
	rdb: ^rdb.Reader,
	end: i64,
	allocator: mem.Allocator,
	reserve: int,
}

native_remaining :: proc(r: ^Native_Reader) -> i64 {
	return r.end - rdb.reader_offset(r.rdb)
}

native_read_text :: proc(r: ^Native_Reader) -> (string, bool) {
	if native_remaining(r) < 8 {
		return "", false
	}
	size, ok := rdb.get_ms(r.rdb)
	if !ok {
		return "", false
	}
	return native_read_text_sized(r, size)
}

native_read_text_sized :: proc(r: ^Native_Reader, size: i64) -> (string, bool) {
	if size < 0 || size > MAX_TEXT_BYTES || size > native_remaining(r) {
		return "", false
	}
	if size == 0 {
		return "", true
	}
	bytes, err := make([]u8, int(size), r.allocator)
	if err != nil {
		return "", false
	}
	if !rdb.take_into(r.rdb, raw_data(bytes), len(bytes)) || !utf8.valid_string(string(bytes)) {
		delete(bytes, r.allocator)
		return "", false
	}
	return string(bytes), true
}

native_read_node :: proc(r: ^Native_Reader, depth: int) -> ^Value {
	if native_remaining(r) < 1 {
		return nil
	}
	tag, read := rdb.get_u8(r.rdb)
	if !read {
		return nil
	}
	return native_read_tagged(r, tag, depth, false, 0)
}

native_tag_valid :: proc(tag: u8) -> (Native_Kind, Float_Format, bool) {
	kind := Native_Kind(tag & 15)
	format := Float_Format(tag >> 4)
	if kind > .Object || format > .FP64 || (format != .Normal && kind != .Array && kind != .Double) {
		return kind, format, false
	}
	return kind, format, true
}

native_read_number :: proc(r: ^Native_Reader, kind: Native_Kind, format: Float_Format) -> (data: Data, ok: bool) {
	if native_remaining(r) < 8 {
		return nil, false
	}
	bits, read := rdb.get_ms(r.rdb)
	if !read {
		return nil, false
	}
	#partial switch kind {
	case .Signed:
		return bits, true
	case .Unsigned:
		if bits >= 0 {
			return nil, false
		}
		return u64(bits), true
	case .Double:
		number := transmute(f64)bits
		if math.is_inf(number) || math.is_nan(number) || transmute(i64)round_narrow(number, format) != bits {
			return nil, false
		}
		return number, true
	case:
	}
	return nil, false
}

native_read_tagged :: proc(r: ^Native_Reader, tag: u8, depth: int, sized: bool, size: i64) -> ^Value {
	kind, format, valid := native_tag_valid(tag)
	if !valid {
		return nil
	}
	if kind == .Array || kind == .Object {
		return native_read_container(r, kind, format, depth)
	}
	data: Data
	switch kind {
	case .Null:
		data = Null{}
	case .False, .True:
		data = kind == .True
	case .Signed, .Unsigned, .Double:
		number, ok := native_read_number(r, kind, format)
		if !ok {
			return nil
		}
		data = number
	case .Text:
		value: string
		ok: bool
		if sized {
			value, ok = native_read_text_sized(r, size)
		} else {
			value, ok = native_read_text(r)
		}
		if !ok {
			return nil
		}
		return text_value(value, r.allocator)
	case .Array, .Object:
	}
	v := new_value(data, r.allocator)
	if v == nil {
		release_data(data, r.allocator)
		return nil
	}
	v.narrow = format
	return v
}

Native_Scalars :: enum {
	Failed, Packed, Stopped,
}

Native_Pending :: struct {
	tag: u8,
	sized: bool,
	size: i64,
}

native_read_scalars :: proc(r: ^Native_Reader, count: int, format: Float_Format) -> (v: ^Value, next: Native_Pending, state: Native_Scalars) {
	words: [PACKED_ITEMS]u64 = ---
	tags: [PACKED_ITEMS]u8 = ---
	done := 0
	stopped := false
	for done < count {
		tag: u8
		read := false
		if native_remaining(r) >= 1 {
			tag, read = rdb.get_u8(r.rdb)
		}
		kind, item_format, valid := native_tag_valid(tag)
		if !read || !valid {
			return nil, {}, .Failed
		}
		item: Value
		#partial switch kind {
		case .Null:
			item = scalar(Null{})
		case .False, .True:
			item = scalar(kind == .True)
		case .Signed, .Unsigned, .Double:
			data, ok := native_read_number(r, kind, item_format)
			if !ok {
				return nil, {}, .Failed
			}
			item = scalar(data)
			item.narrow = item_format
		case .Text:
			size: i64
			ok := false
			if native_remaining(r) >= 8 {
				size, ok = rdb.get_ms(r.rdb)
			}
			if !ok || size < 0 || size > MAX_TEXT_BYTES || size > native_remaining(r) {
				return nil, {}, .Failed
			}
			if size > INLINE_TEXT {
				next = {tag, true, size}
				stopped = true
				break
			}
			short: [INLINE_TEXT]u8
			if size > 0 && (!rdb.take_into(r.rdb, raw_data(short[:]), int(size)) || !utf8.valid_string(string(short[:size]))) {
				return nil, {}, .Failed
			}
			item = scalar(string(short[:size]))
		case:
			next = {tag, false, 0}
			stopped = true
		}
		if stopped {
			break
		}
		words[done] = item.payload
		tags[done] = packed_tag(&item)
		done += 1
	}
	if !stopped {
		host := packed_from_pairs(words[:count], tags[:count], format, r.allocator)
		if host == nil {
			return nil, {}, .Failed
		}
		return host, {}, .Packed
	}
	out := make_array(r.allocator)
	if out != nil && !items_reserve(as_array(out), done, r.allocator) {
		release(out, r.allocator)
		out = nil
	}
	if out != nil {
		out.narrow = format
		for i in 0 ..< done {
			item, item_err := new(Value, r.allocator)
			if item_err == nil {
				item^ = packed_pair(words[i], tags[i])
			}
			if item_err != nil || array_add(out, item, r.allocator) != "" {
				if item_err == nil {
					free_node(item, r.allocator)
				}
				release(out, r.allocator)
				out = nil
				break
			}
		}
	}
	if out == nil {
		return nil, {}, .Failed
	}
	return out, next, .Stopped
}

native_read_container :: proc(r: ^Native_Reader, kind: Native_Kind, format: Float_Format, depth: int) -> ^Value {
	if depth >= MAX_DEPTH || native_remaining(r) < 8 {
		return nil
	}
	count, ok := rdb.get_ms(r.rdb)
	minimum := i64(9) if kind == .Object else 1
	if !ok || count < 0 || count > MAX_ITEMS || count > native_remaining(r) / minimum {
		return nil
	}
	v: ^Value
	pending: Native_Pending
	resumed := false
	if kind == .Array && count > 0 && count <= PACKED_ITEMS && !edit_layout(r.allocator) {
		scalars, next, state := native_read_scalars(r, int(count), format)
		switch state {
		case .Failed:
			return nil
		case .Packed:
			return scalars
		case .Stopped:
			v, pending, resumed = scalars, next, true
		}
	} else {
		v = make_object(r.allocator) if kind == .Object else make_array(r.allocator)
		if v == nil {
			return nil
		}
		v.narrow = format
	}
	success := false
	defer if !success {
		release(v, r.allocator)
	}
	slot := member_width(edit_layout(r.allocator)) if kind == .Object else size_of(^Value)
	if wanted := int(count) * slot; wanted <= r.reserve {
		r.reserve -= wanted
		reserved := members_reserve(as_object(v), int(count), r.allocator) if kind == .Object else items_reserve(as_array(v), int(count), r.allocator)
		if !reserved {
			return nil
		}
	}
	already, _ := array_count(v)
	for _ in already ..< int(count) {
		name: string
		if kind == .Object {
			name, ok = native_read_text(r)
			if !ok {
				return nil
			}
			if object_index(as_object(v), name) >= 0 {
				free_text(name, r.allocator)
				return nil
			}
		}
		child: ^Value
		if resumed {
			child = native_read_tagged(r, pending.tag, depth + 1, pending.sized, pending.size)
		} else {
			child = native_read_node(r, depth + 1)
		}
		resumed = false
		if child == nil {
			free_text(name, r.allocator)
			return nil
		}
		err := object_add(v, name, child, r.allocator) if kind == .Object else array_add(v, child, r.allocator)
		if err != "" {
			free_text(name, r.allocator)
			release(child, r.allocator)
			return nil
		}
	}
	success = true
	return v
}

native_read :: proc(r: ^rdb.Reader, size: u64, allocator: mem.Allocator) -> ^Value {
	remaining := rdb.reader_remaining(r)
	offset := rdb.reader_offset(r)
	if size == 0 || remaining < 0 || size > u64(remaining) || size > u64(max(i64) - offset) {
		return nil
	}
	reader := Native_Reader{r, offset + i64(size), allocator, int(min(size, u64(max(int) / size_of(^Value)))) * size_of(^Value)}
	v := native_read_node(&reader, 0)
	if native_remaining(&reader) != 0 {
		release(v, allocator)
		return nil
	}
	return v
}

text_preserves_value :: proc(v: ^Value) -> bool {
	if v.narrow != .Normal {
		return false
	}
	#partial switch data in value_data(v) {
	case f64:
		buffer: [64]u8
		value, ok := strconv.parse_f64(json_double(buffer[:], data))
		return ok && transmute(u64)value == transmute(u64)data
	case ^Packed:
		for i in 0 ..< int(data.count) {
			slot: Value
			if !text_preserves_value(packed_item(v, i, &slot)) {
				return false
			}
		}
	case ^Array:
		for child in data.items {
			if !text_preserves_value(child) {
				return false
			}
		}
	case ^Object:
		for member in data.members {
			if !text_preserves_value(member.value) {
				return false
			}
		}
	}
	return true
}
