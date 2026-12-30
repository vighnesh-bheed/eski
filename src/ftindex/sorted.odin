package ftindex

import "base:runtime"
import "core:mem"
import "core:strings"
import "../doctable"
import "../text"

SORTED_PAGE_SHIFT :: 10

SORTED_PAGE_SIZE :: 1 << SORTED_PAGE_SHIFT

SORTED_PAGE_FIRST :: 16

SORTED_TEXT_MAX :: 256

SORTED_UNKNOWN :: u32(0)

SORTED_ABSENT :: u32(1)

SORTED_FIRST :: u32(2)

SORTED_NUMBER_UNKNOWN :: u64(0x7ff8_0000_0000_00a1)

SORTED_NUMBER_ABSENT :: u64(0x7ff8_0000_0000_00a2)

SORTED_DOCUMENT_CHARGE :: 16

SORTED_VALUE_CHARGE :: 256

SORTED_BYTE_CHARGE :: 4

Sorted_Kind :: enum u8 {
	None,
	Number,
	Text,
}

Sorted_Page :: struct {
	data:    rawptr,
	held:    u32,
	present: u32,
}

Sorted_Entry :: struct {
	raw:    string,
	folded: string,
	refs:   u32,
	shared: bool,
}

Sorted_Column :: struct {
	kind:    Sorted_Kind,
	pages:   [dynamic]Sorted_Page,
	table:   map[string]u32,
	entries: [dynamic]Sorted_Entry,
	free:    [dynamic]u32,
	known:   int,
	absent:  int,
}

Sorted :: struct {
	columns: []Sorted_Column,
	fold:    [dynamic]u8,
	wanted:  int,
	values:  int,
}

#assert(size_of(Sorted) == 72)

sorted_kind :: proc "contextless" (f: ^Field) -> Sorted_Kind {
	if !f.sortable {
		return .None
	}
	#partial switch f.kind {
	case .Numeric:
		return .Number
	case .Text, .Tag:
		return .Text
	}
	return .None
}

sorted_wanted :: proc "contextless" (d: ^Definition) -> bool {
	for &f in d.fields {
		if sorted_kind(&f) != .None {
			return true
		}
	}
	return false
}

sorted_make :: proc(ix: ^Index, allocator: runtime.Allocator) -> Error {
	if !sorted_wanted(&ix.definition) {
		return .None
	}
	s, e := new(Sorted, allocator)
	if e != nil {
		return .Out_Of_Memory
	}
	columns, ce := make([]Sorted_Column, len(ix.definition.fields), allocator)
	if ce != nil {
		free(s, allocator)
		return .Out_Of_Memory
	}
	s.columns = columns
	s.fold = make([dynamic]u8, allocator)
	for &f, i in ix.definition.fields {
		c := &s.columns[i]
		c.kind = sorted_kind(&f)
		if c.kind == .None {
			continue
		}
		s.wanted += 1
		c.pages = make([dynamic]Sorted_Page, 0, 0, allocator)
		if c.kind == .Text {
			c.table = make(map[string]u32, allocator)
			c.entries = make([dynamic]Sorted_Entry, 0, 0, allocator)
			c.free = make([dynamic]u32, 0, 0, allocator)
		}
	}
	ix.sorted = s
	return .None
}

sorted_value_charge :: #force_inline proc "contextless" (raw: string) -> int {
	return SORTED_VALUE_CHARGE + SORTED_BYTE_CHARGE * len(raw)
}

sorted_charge :: proc "contextless" (ix: ^Index, docs: int) -> int {
	s := ix.sorted
	if s == nil {
		return 0
	}
	return s.values + SORTED_DOCUMENT_CHARGE * s.wanted * docs
}

sorted_width :: #force_inline proc "contextless" (c: ^Sorted_Column) -> int {
	return 8 if c.kind == .Number else 4
}

sorted_destroy :: proc(ix: ^Index) {
	s := ix.sorted
	if s == nil {
		return
	}
	a := s.fold.allocator
	for &c in s.columns {
		if c.kind == .None {
			continue
		}
		for &page in c.pages {
			if page.data != nil {
				mem.free_with_size(page.data, int(page.held) * sorted_width(&c), a)
			}
		}
		delete(c.pages)
		if c.kind == .Text {
			for &entry in c.entries {
				if entry.refs == 0 {
					continue
				}
				if !entry.shared {
					delete(entry.folded, a)
				}
				delete(entry.raw, a)
			}
			delete(c.table)
			delete(c.entries)
			delete(c.free)
		}
	}
	delete(s.columns, a)
	delete(s.fold)
	free(s, a)
	ix.sorted = nil
}

sorted_room :: proc(s: ^Sorted, c: ^Sorted_Column, id: u32) -> (page: ^Sorted_Page, ok: bool) {
	at := int(id >> SORTED_PAGE_SHIFT)
	if at >= len(c.pages) {
		if at + 1 > cap(c.pages) && reserve(&c.pages, max(2 * cap(c.pages), at + 1)) != nil {
			return nil, false
		}
		if resize(&c.pages, at + 1) != nil {
			return nil, false
		}
	}
	page = &c.pages[at]
	off := id & (SORTED_PAGE_SIZE - 1)
	if off < page.held {
		return page, true
	}
	want := u32(SORTED_PAGE_FIRST)
	for want <= off {
		want *= 2
	}
	width := sorted_width(c)
	block, e := mem.alloc_bytes_non_zeroed(int(want) * width, 8, s.fold.allocator)
	if e != nil || len(block) == 0 {
		return nil, false
	}
	fresh := raw_data(block)
	if c.kind == .Number {
		values := ([^]u64)(fresh)
		old := ([^]u64)(page.data)
		for i in 0 ..< page.held {
			values[i] = old[i]
		}
		for i in page.held ..< want {
			values[i] = SORTED_NUMBER_UNKNOWN
		}
	} else {
		values := ([^]u32)(fresh)
		old := ([^]u32)(page.data)
		for i in 0 ..< page.held {
			values[i] = old[i]
		}
		for i in page.held ..< want {
			values[i] = SORTED_UNKNOWN
		}
	}
	if page.data != nil {
		mem.free_with_size(page.data, int(page.held) * width, s.fold.allocator)
	}
	page.data = fresh
	page.held = want
	return page, true
}

sorted_intern :: proc(s: ^Sorted, c: ^Sorted_Column, raw: string) -> (at: u32, ok: bool) {
	if found, exists := c.table[raw]; exists {
		c.entries[found].refs += 1
		return found, true
	}
	owned, oe := strings.clone(raw, s.fold.allocator)
	if oe != nil {
		return 0, false
	}
	entry := Sorted_Entry{raw = owned, folded = owned, refs = 1, shared = true}
	clear(&s.fold)
	text.fold(transmute([]u8)raw, nil, &s.fold)
	if string(s.fold[:]) != raw {
		folded, fe := strings.clone(string(s.fold[:]), s.fold.allocator)
		if fe != nil {
			delete(owned, s.fold.allocator)
			return 0, false
		}
		entry.folded, entry.shared = folded, false
	}
	if len(c.free) > 0 {
		at = pop(&c.free)
		c.entries[at] = entry
	} else {
		at = u32(len(c.entries))
		if _, e := append(&c.entries, entry); e != nil {
			if !entry.shared {
				delete(entry.folded, s.fold.allocator)
			}
			delete(owned, s.fold.allocator)
			return 0, false
		}
	}
	c.table[owned] = at
	s.values += sorted_value_charge(owned)
	return at, true
}

sorted_release :: proc(s: ^Sorted, c: ^Sorted_Column, at: u32) {
	entry := &c.entries[at]
	if entry.refs > 1 {
		entry.refs -= 1
		return
	}
	s.values -= sorted_value_charge(entry.raw)
	delete_key(&c.table, entry.raw)
	if !entry.shared {
		delete(entry.folded, s.fold.allocator)
	}
	delete(entry.raw, s.fold.allocator)
	entry^ = {}
	append(&c.free, at)
}

sorted_write :: proc(ix: ^Index, id: u32, field: int, input: []Value) -> Error {
	s := ix.sorted
	c := &s.columns[field]
	if c.kind == .None || len(input) > 1 {
		return .None
	}
	if c.kind == .Number {
		bits := SORTED_NUMBER_ABSENT
		if len(input) == 1 {
			number: f64
			parsed: bool
			if ix.definition.fields[field].no_index {
				number, parsed = number_parse(input[0].value)
			} else {
				number, parsed = ix.work.points[ix.work.point_start[field]].lon, true
			}
			if parsed {
				bits = transmute(u64)number
			}
		}
		page, ok := sorted_room(s, c, id)
		if !ok {
			return .Out_Of_Memory
		}
		([^]u64)(page.data)[id & (SORTED_PAGE_SIZE - 1)] = bits
		page.present += 1
		c.known += 1
		c.absent += int(bits == SORTED_NUMBER_ABSENT)
		return .None
	}
	state := SORTED_ABSENT
	if len(input) == 1 {
		raw := input[0].value
		if len(raw) > SORTED_TEXT_MAX {
			return .None
		}
		at, ok := sorted_intern(s, c, raw)
		if !ok {
			return .Out_Of_Memory
		}
		state = at + SORTED_FIRST
	}
	page, ok := sorted_room(s, c, id)
	if !ok {
		if state >= SORTED_FIRST {
			sorted_release(s, c, state - SORTED_FIRST)
		}
		return .Out_Of_Memory
	}
	([^]u32)(page.data)[id & (SORTED_PAGE_SIZE - 1)] = state
	page.present += 1
	c.known += 1
	c.absent += int(state == SORTED_ABSENT)
	return .None
}

sorted_forget :: proc(ix: ^Index, id: u32) {
	s := ix.sorted
	at := int(id >> SORTED_PAGE_SHIFT)
	off := id & (SORTED_PAGE_SIZE - 1)
	for &c in s.columns {
		if c.kind == .None || at >= len(c.pages) {
			continue
		}
		page := &c.pages[at]
		if off >= page.held {
			continue
		}
		if c.kind == .Number {
			slot := &([^]u64)(page.data)[off]
			if slot^ == SORTED_NUMBER_UNKNOWN {
				continue
			}
			c.absent -= int(slot^ == SORTED_NUMBER_ABSENT)
			slot^ = SORTED_NUMBER_UNKNOWN
		} else {
			slot := &([^]u32)(page.data)[off]
			if slot^ == SORTED_UNKNOWN {
				continue
			}
			if slot^ >= SORTED_FIRST {
				sorted_release(s, &c, slot^ - SORTED_FIRST)
			}
			c.absent -= int(slot^ == SORTED_ABSENT)
			slot^ = SORTED_UNKNOWN
		}
		c.known -= 1
		page.present -= 1
		if page.present == 0 {
			mem.free_with_size(page.data, int(page.held) * sorted_width(&c), s.fold.allocator)
			page.data = nil
			page.held = 0
		}
	}
}

sorted_column :: proc "contextless" (ix: ^Index, field: int) -> ^Sorted_Column {
	if ix == nil || ix.sorted == nil || field < 0 || field >= len(ix.sorted.columns) {
		return nil
	}
	c := &ix.sorted.columns[field]
	return c if c.kind != .None else nil
}

sorted_complete :: proc "contextless" (ix: ^Index, c: ^Sorted_Column) -> bool {
	return c.known == doctable.count(&ix.docs)
}

sorted_number :: #force_inline proc "contextless" (c: ^Sorted_Column, id: u32) -> u64 #no_bounds_check {
	at := int(id >> SORTED_PAGE_SHIFT)
	if at >= len(c.pages) {
		return SORTED_NUMBER_UNKNOWN
	}
	page := &c.pages[at]
	off := id & (SORTED_PAGE_SIZE - 1)
	if off >= page.held {
		return SORTED_NUMBER_UNKNOWN
	}
	return ([^]u64)(page.data)[off]
}

sorted_text :: #force_inline proc "contextless" (c: ^Sorted_Column, id: u32) -> u32 #no_bounds_check {
	at := int(id >> SORTED_PAGE_SHIFT)
	if at >= len(c.pages) {
		return SORTED_UNKNOWN
	}
	page := &c.pages[at]
	off := id & (SORTED_PAGE_SIZE - 1)
	if off >= page.held {
		return SORTED_UNKNOWN
	}
	return ([^]u32)(page.data)[off]
}

sorted_entry :: #force_inline proc "contextless" (c: ^Sorted_Column, state: u32) -> ^Sorted_Entry #no_bounds_check {
	return &c.entries[state - SORTED_FIRST]
}

sorted_bytes :: proc "contextless" (ix: ^Index) -> (pages, texts: int) {
	s := ix.sorted
	if s == nil {
		return
	}
	for &c in s.columns {
		for &page in c.pages {
			pages += int(page.held) * sorted_width(&c)
		}
		pages += cap(c.pages) * size_of(Sorted_Page)
		for &entry in c.entries {
			if entry.refs == 0 {
				continue
			}
			texts += len(entry.raw)
			if !entry.shared {
				texts += len(entry.folded)
			}
		}
		texts += cap(c.entries) * size_of(Sorted_Entry)
	}
	return
}
