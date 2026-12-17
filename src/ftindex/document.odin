package ftindex

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "../doctable"
import "../label"
import "../numindex"
import "../postings"
import "../roaring"
import "../tagindex"
import "../termdict"
import "../termstats"
import "../text"

Value :: struct {
	name:  string,
	value: string,
}

Field_Input :: struct {
	values: []Value,
	invalid: string,
	loose: bool,
}

Outcome :: enum u8 {
	Indexed,
	Rejected,
}

Content_Size :: struct {
	text_entries: int,
	term_bytes:   int,
	positions:    int,
	tag_entries:  int,
	tag_bytes:    int,
	numbers:      int,
	missing:      int,
}

Added :: struct {
	outcome:  Outcome,
	id:       u32,
	replaced: u32,
	size:     Content_Size,
}

Occurrence :: struct {
	term:     u32,
	field:    u32,
	position: u32,
	stem:     bool,
}

Work :: struct {
	terms:       text.Terms,
	table:       map[string]u32,
	texts:       [dynamic]string,
	occurrences: [dynamic]Occurrence,
	sorted:      [dynamic]Occurrence,
	starts:      [dynamic]u32,
	fill:        [dynamic]u32,
	counts:      [dynamic]u32,
	positions:   [dynamic]u32,
	trie:        [dynamic]u8,
	tags:        Tag_Pieces,
	fields:      [dynamic][]Value,
	points:      [dynamic]Geo_Point,
	point_start: [dynamic]int,
	tag_ids:     [dynamic]termdict.Id,
	forward:     [dynamic]u32,
	packed:      [dynamic]u8,
}

work_init :: proc(w: ^Work, allocator: runtime.Allocator) {
	text.terms_init(&w.terms, allocator)
	w.table = make(map[string]u32, 64, allocator)
	w.texts = make([dynamic]string, allocator)
	w.occurrences = make([dynamic]Occurrence, allocator)
	w.sorted = make([dynamic]Occurrence, allocator)
	w.starts = make([dynamic]u32, allocator)
	w.fill = make([dynamic]u32, allocator)
	w.counts = make([dynamic]u32, allocator)
	w.positions = make([dynamic]u32, allocator)
	w.trie = make([dynamic]u8, allocator)
	tag_pieces_init(&w.tags, allocator)
	w.fields = make([dynamic][]Value, allocator)
	w.points = make([dynamic]Geo_Point, allocator)
	w.point_start = make([dynamic]int, allocator)
	w.tag_ids = make([dynamic]termdict.Id, allocator)
	w.forward = make([dynamic]u32, allocator)
	w.packed = make([dynamic]u8, allocator)
}

work_destroy :: proc(w: ^Work) {
	text.terms_destroy(&w.terms)
	delete(w.table)
	delete(w.texts)
	delete(w.occurrences)
	delete(w.sorted)
	delete(w.starts)
	delete(w.fill)
	delete(w.counts)
	delete(w.positions)
	delete(w.trie)
	tag_pieces_destroy(&w.tags)
	delete(w.fields)
	delete(w.points)
	delete(w.point_start)
	delete(w.tag_ids)
	delete(w.forward)
	delete(w.packed)
}

release_work :: proc(ix: ^Index) {
	write_fence(ix)
	work_destroy(&ix.work)
	work_init(&ix.work, ix.allocator)
	text.analyzer_destroy(&ix.analyzer)
	text.analyzer_init(&ix.analyzer, &ix.stop, &ix.stemmers, ix.allocator)
}

work_reset :: proc(w: ^Work) {
	text.terms_clear(&w.terms)
	clear(&w.table)
	clear(&w.texts)
	clear(&w.occurrences)
	clear(&w.sorted)
	clear(&w.starts)
	clear(&w.counts)
	clear(&w.positions)
}

find_value :: proc "contextless" (values: []Value, name: string) -> int {
	for v, i in values {
		if v.name == name {
			return i
		}
	}
	return -1
}

set_error :: proc(e: ^Field_Errors, message: string, key: string, allocator: runtime.Allocator) {
	e.failures += 1
	delete(e.last_error, allocator)
	delete(e.last_key, allocator)
	e.last_error = strings.clone(message, allocator)
	e.last_key = strings.clone(key, allocator)
}

reject_field :: proc(ix: ^Index, field: int, key: string, message: string) {
	set_error(&ix.slots[field].errors, message, key, ix.allocator)
	set_error(&ix.errors, message, key, ix.allocator)
}

validate :: proc(ix: ^Index, key: string, values: []Value, inputs: []Field_Input, field_limit: int) -> bool {
	w := &ix.work
	clear(&w.fields)
	clear(&w.points)
	clear(&w.point_start)
	for f, i in ix.definition.fields {
		input: Field_Input
		if i < field_limit {
			if inputs != nil {
				input = inputs[i]
			} else if at := find_value(values, f.source); at >= 0 {
				input.values = values[at:at+1]
			}
		}
		append(&w.fields, input.values)
		append(&w.point_start, len(w.points))
		if f.no_index {
			continue
		}
		if input.invalid != "" {
			reject_field(ix, i, key, input.invalid)
			return false
		}
		for value in input.values {
			point: Geo_Point
			error: string
			#partial switch f.kind {
			case .Numeric:
				ok: bool
				point.lon, ok = number_parse(value.value)
				if !ok {
					error = fmt.tprintf("SEARCH_NUMERIC_VALUE_INVALID Invalid numeric value: '%s'", value.value)
				}
			case .Geo:
				point, error = geo_parse_point(value.value)
			case .Vector:
				want := f.vector.dim * vector_elem_size(f.vector.elem)
				if len(value.value) != want {
					error = fmt.tprintf("SEARCH_VECTOR_BLOB_SIZE_MISMATCH Could not add vector with blob size %d (expected size %d)", len(value.value), want)
				}
			}
			if error != "" {
				reject_field(ix, i, key, error)
				return false
			}
			if f.kind == .Numeric || f.kind == .Geo {
				append(&w.points, point)
			}
		}
	}
	return true
}

term_slot :: proc(w: ^Work, bytes: []u8) -> u32 {
	s := string(bytes)
	if at, ok := w.table[s]; ok {
		return at
	}
	at := u32(len(w.texts))
	append(&w.texts, s)
	w.table[s] = at
	return at
}

Analysis :: struct {
	length:        u32,
	max_frequency: u32,
	language:      text.Language,
}

analyze_document :: proc(ix: ^Index, values: []Value) -> (a: Analysis) {
	w := &ix.work
	work_reset(w)
	def := &ix.definition
	a.language = def.language
	if len(def.language_field) > 0 {
		at := find_value(values, def.language_field)
		a.language = document_language(values[at].value if at >= 0 else "", at >= 0, def.language)
	}
	position := u32(0)
	length := u64(0)
	fields: [TEXT_FIELDS_MAX]struct{first, last: int}
	for field, ordinal in ix.text_fields {
		f := &def.fields[field]
		if f.no_index {
			continue
		}
		fields[ordinal].first = len(w.terms.list)
		for value, i in w.fields[field] {
			if i != 0 {
				position += 100
			}
			raw := transmute([]u8)value.value
			if len(raw) == 0 && f.index_empty {
				position += 1
				append(&w.terms.list, text.Term{position = position})
			} else {
				position = text.analyze(&ix.analyzer, raw, text.Field{language = a.language, stem = !f.no_stem, base = position}, &w.terms)
			}
		}
		fields[ordinal].last = len(w.terms.list)
	}
	for field, ordinal in ix.text_fields {
		range := fields[ordinal]
		weight := frequency_weight(def.fields[field].weight)
		for term in w.terms.list[range.first:range.last] {
			bytes := text.term_bytes(&w.terms, term)
			if term.kind == .Original {
				length += u64(weight)
				if len(bytes) == 0 && !def.fields[field].index_empty {
					continue
				}
			}
			slot := term_slot(w, bytes)
			append(&w.occurrences, Occurrence{term = slot, field = u32(ordinal), position = term.position, stem = term.kind == .Stem})
		}
	}
	a.length = u32(min(length, u64(max(u32))))
	group_occurrences(ix)
	for i in 0 ..< len(w.texts) {
		f := term_frequency(ix, i)
		a.max_frequency = max(a.max_frequency, f)
	}
	return a
}

group_occurrences :: proc(ix: ^Index) {
	w := &ix.work
	n := len(w.texts)
	resize(&w.starts, n + 1)
	for &s in w.starts {
		s = 0
	}
	for o in w.occurrences {
		w.starts[o.term + 1] += 1
	}
	for i in 1 ..= n {
		w.starts[i] += w.starts[i - 1]
	}
	resize(&w.sorted, len(w.occurrences))
	resize(&w.fill, n)
	copy(w.fill[:], w.starts[:n])
	for o in w.occurrences {
		w.sorted[w.fill[o.term]] = o
		w.fill[o.term] += 1
	}
}

term_run :: proc "contextless" (ix: ^Index, term: int) -> []Occurrence {
	w := &ix.work
	return w.sorted[w.starts[term]:w.starts[term + 1]]
}

term_frequency :: proc(ix: ^Index, term: int) -> u32 {
	total := u64(0)
	for o in term_run(ix, term) {
		if o.stem {
			total += 1
			continue
		}
		field := ix.text_fields[o.field]
		total += u64(frequency_weight(ix.definition.fields[field].weight))
	}
	return u32(min(total, u64(max(u32))))
}

term_posting :: proc(ix: ^Index, term: int, doc: u32) -> postings.Posting {
	w := &ix.work
	clear(&w.counts)
	clear(&w.positions)
	run := term_run(ix, term)
	mask := postings.Fields(0)
	last := max(u32)
	for o in run {
		if o.field != last {
			mask |= postings.Fields(1) << o.field
			append(&w.counts, 0)
			last = o.field
		}
		w.counts[len(w.counts) - 1] += 1
		append(&w.positions, o.position)
	}
	return postings.Posting{doc = doc, frequency = term_frequency(ix, term), fields = mask, counts = w.counts[:], positions = w.positions[:]}
}

listed_term :: proc(w: ^Work, term: string) -> bool {
	if len(term) == 0 {
		return false
	}
	clear(&w.trie)
	return text.trie_form(transmute([]u8)term, &w.trie)
}

ensure_list :: proc(ix: ^Index, id: termdict.Id) -> (^postings.List, Error) {
	for int(id) >= len(ix.lists) {
		if _, e := append(&ix.lists, nil); e != nil {
			return nil, .Out_Of_Memory
		}
		if _, e := append(&ix.term_fields, 0); e != nil {
			return nil, .Out_Of_Memory
		}
	}
	if ix.lists[id] == nil {
		l, e := new(postings.List, ix.allocator)
		if e != nil {
			return nil, .Out_Of_Memory
		}
		postings.init(l, ix.layout, ix.allocator)
		ix.lists[id] = l
	}
	return ix.lists[id], .None
}

forward_term :: proc(fw: ^[dynamic]u32, stats: ^termstats.Stats, id: u32, doc_label: label.Id) -> Error {
	if fw != nil {
		if _, err := append(fw, id); err != nil {
			return .Out_Of_Memory
		}
	}
	if termstats.term_add(stats, id, doc_label) != .None {
		if fw != nil {
			pop(fw)
		}
		return .Out_Of_Memory
	}
	return .None
}

forward_group :: proc(fw: ^[dynamic]u32, field: int) -> (at: int, ok: bool) {
	at = len(fw^)
	if _, err := append(fw, u32(field), 0); err != nil {
		return 0, false
	}
	return at, true
}

forward_length :: #force_inline proc "contextless" (block: [^]u8) -> int {
	return int(u32(block[0]) | u32(block[1]) << 8 | u32(block[2]) << 16 | u32(block[3]) << 24)
}

varint_put :: proc(out: ^[dynamic]u8, value: u32) -> bool {
	v := value
	for v >= 0x80 {
		if _, e := append(out, u8(v) | 0x80); e != nil {
			return false
		}
		v >>= 7
	}
	_, e := append(out, u8(v))
	return e == nil
}

varint_get :: proc "contextless" (bytes: []u8, at: ^int) -> u32 {
	value, shift := u32(0), uint(0)
	for at^ < len(bytes) && shift < 32 {
		b := bytes[at^]
		at^ += 1
		value |= u32(b & 0x7f) << shift
		if b < 0x80 {
			break
		}
		shift += 7
	}
	return value
}

forward_store :: proc(ix: ^Index, id: u32, words: []u32) -> bool {
	if len(words) < 2 || (len(words) == 2 && words[1] == 0) {
		return true
	}
	out := &ix.work.packed
	clear(out)
	if _, e := append(out, 0, 0, 0, 0); e != nil {
		return false
	}
	count := int(words[1])
	terms := words[2:2 + count]
	if count <= 16 {
		for i in 1 ..< count {
			v := terms[i]
			j := i
			for j > 0 && terms[j - 1] > v {
				terms[j] = terms[j - 1]
				j -= 1
			}
			terms[j] = v
		}
	} else {
		slice.sort(terms)
	}
	varint_put(out, u32(count)) or_return
	previous := u32(0)
	for term in terms {
		varint_put(out, term - previous) or_return
		previous = term
	}
	at := 2 + count
	for at + 2 <= len(words) {
		field := words[at]
		count = int(words[at + 1])
		at += 2
		varint_put(out, field) or_return
		varint_put(out, u32(count)) or_return
		if ix.slots[field].tag != nil {
			for value in words[at:at + count] {
				varint_put(out, value) or_return
			}
			at += count
		} else {
			for word in words[at:at + 2 * count] {
				if _, e := append(out, u8(word), u8(word >> 8), u8(word >> 16), u8(word >> 24)); e != nil {
					return false
				}
			}
			at += 2 * count
		}
	}
	total := len(out^)
	out^[0], out^[1], out^[2], out^[3] = u8(total), u8(total >> 8), u8(total >> 16), u8(total >> 24)
	d := doctable.slot(&ix.docs, id)
	if d == nil || d.aux != nil {
		return false
	}
	block, e := make([]u8, total, ix.allocator)
	if e != nil {
		return false
	}
	copy(block, out^[:])
	d.aux = raw_data(block)
	return true
}

forward_release :: proc(ix: ^Index, id: u32, doc_label: label.Id) {
	for &s in ix.slots {
		roaring.remove(&s.missing, id)
	}
	d := doctable.slot(&ix.docs, id)
	if d == nil || d.aux == nil {
		return
	}
	block := d.aux
	bytes := block[:forward_length(block)]
	at := 4
	count := int(varint_get(bytes, &at))
	term := u32(0)
	for _ in 0 ..< count {
		term += varint_get(bytes, &at)
		termstats.term_remove(&ix.stats, term, doc_label)
		ix.records -= 1
		if termstats.term_total(&ix.stats, term) == 0 {
			append(&ix.dead_terms, term)
		} else {
			mark_dirty(ix, term)
		}
	}
	for at < len(bytes) {
		field := varint_get(bytes, &at)
		count = int(varint_get(bytes, &at))
		s := &ix.slots[field]
		if s.tag != nil {
			for _ in 0 ..< count {
				value := varint_get(bytes, &at)
				termstats.term_remove(&s.tag.stats, value, doc_label)
				removed, emptied := tagindex.remove_id(&s.tag.values, termdict.Id(value), id)
				if removed {
					ix.records -= 1
				}
				if emptied {
					append(&ix.dead_tags, Dead_Tag{field, value})
				}
			}
		} else {
			for _ in 0 ..< count {
				bits := u64(0)
				for k in 0 ..< 8 {
					bits |= u64(bytes[at + k]) << (8 * uint(k))
				}
				at += 8
				if s.numbers != nil && numindex.remove(s.numbers, id, transmute(f64)bits) {
					ix.records -= 1
				}
			}
		}
	}
	delete(bytes, ix.allocator)
	d.aux = nil
}

mark_dirty :: proc(ix: ^Index, term: u32) {
	roaring.add(&ix.dirty, term)
	s := &ix.sweep
	if s.partial && s.term == term {
		s.tainted = true
	}
}

drop_term :: proc(ix: ^Index, term: u32) {
	s := &ix.sweep
	if s.partial && s.term == term {
		postings.destroy(&s.fresh)
		s.fresh = {}
		s.partial = false
		if s.rows != nil {
			postings.cursor_rewind(s.rows, nil)
		}
	}
	l := ix.lists[term]
	ix.postings -= postings.length(l)
	termdict.remove(&ix.terms, termdict.Id(term))
	termstats.term_forget(&ix.stats, term)
	postings.destroy(l)
	free(l, ix.allocator)
	ix.lists[term] = nil
	ix.term_fields[term] = 0
	roaring.remove(&ix.dirty, term)
}

settle :: proc(ix: ^Index) {
	if len(ix.dead_terms) > 0 {
		slice.sort(ix.dead_terms[:])
		last := max(u32)
		for term in ix.dead_terms {
			if term == last {
				continue
			}
			last = term
			if int(term) >= len(ix.lists) || ix.lists[term] == nil {
				continue
			}
			if termstats.term_total(&ix.stats, term) != 0 {
				mark_dirty(ix, term)
				continue
			}
			drop_term(ix, term)
		}
		clear(&ix.dead_terms)
	}
	if len(ix.dead_tags) > 0 {
		slice.sort_by(ix.dead_tags[:], proc(a, b: Dead_Tag) -> bool {
			return a.slot < b.slot || (a.slot == b.slot && a.id < b.id)
		})
		for dead in ix.dead_tags {
			tagindex.drop_empty(&ix.slots[dead.slot].tag.values, termdict.Id(dead.id))
		}
		clear(&ix.dead_tags)
	}
}

add :: proc(ix: ^Index, key: string, values: []Value, doc_label := label.BOTTOM_ID, measure := false, field_limit := max(int), inputs: []Field_Input = nil) -> (result: Added, err: Error) {
	write_fence(ix)
	result, err = add_document(ix, key, values, doc_label, measure, field_limit, inputs)
	if ix.tracked {
		if result.outcome == .Indexed && result.id != 0 && !forward_store(ix, result.id, ix.work.forward[:]) && err == .None {
			err = .Out_Of_Memory
		}
		settle(ix)
	}
	return result, err
}

add_document :: proc(ix: ^Index, key: string, values: []Value, doc_label: label.Id, measure: bool, field_limit: int, inputs: []Field_Input) -> (result: Added, err: Error) {
	if !validate(ix, key, values, inputs, field_limit) {
		result.outcome = .Rejected
		result.replaced = drop_key(ix, key)
		return result, .None
	}
	a := analyze_document(ix, values)
	def := &ix.definition
	score := def.score
	if len(def.score_field) > 0 {
		at := find_value(values, def.score_field)
		score = document_score(values[at].value if at >= 0 else "", at >= 0, def.score)
	}
	id, replaced, de := doctable.add(&ix.docs, key, doctable.Fields{length = a.length, max_frequency = a.max_frequency, score = score, label = doc_label})
	switch de {
	case .None:
	case .Out_Of_Memory:
		return result, .Out_Of_Memory
	case .Ids_Exhausted:
		return result, .Ids_Exhausted
	case .Not_Found:
		return result, .Invalid_Definition
	}
	w := &ix.work
	clear(&w.forward)
	result.id = id
	result.replaced = replaced
	fw: ^[dynamic]u32
	if ix.tracked {
		if _, e := append(&w.forward, 0, 0); e != nil {
			return result, .Out_Of_Memory
		}
		fw = &w.forward
	}
	if replaced != 0 {
		forget_document(ix, replaced)
	}
	if termstats.document_add(&ix.stats, doc_label, a.length) != .None {
		return result, .Out_Of_Memory
	}
	if measure {
		result.size.text_entries = len(w.texts)
		result.size.positions = len(w.occurrences)
	}
	for t, i in w.texts {
		if measure {
			result.size.term_bytes += len(t)
		}
		tid, known := termdict.lookup(&ix.terms, t)
		if !known {
			inserted, _, te := termdict.insert(&ix.terms, t, listed_term(w, t))
			switch te {
			case .None:
			case .Out_Of_Memory:
				return result, .Out_Of_Memory
			case .Too_Many_Terms:
				return result, .Too_Many_Terms
			}
			tid = inserted
		}
		list := ensure_list(ix, tid) or_return
		posting := term_posting(ix, i, id)
		if postings.append_posting(list, posting) != .None {
			return result, .Out_Of_Memory
		}
		ix.postings += 1
		ix.term_fields[tid] |= posting.fields
		if e := forward_term(fw, &ix.stats, u32(tid), doc_label); e != .None {
			return result, e
		}
		if fw != nil {
			fw^[1] += 1
		}
		ix.records += 1
	}
	for &f, i in def.fields {
		s := &ix.slots[i]
		input := w.fields[i]
		if i >= field_limit {
			break
		}
		if ix.sorted != nil {
			if e := sorted_write(ix, id, i, input); e != .None {
				return result, e
			}
		}
		if f.kind == .Numeric && (len(input) > 1 || (inputs != nil && inputs[i].loose)) {
			s.loose = true
		}
		if len(input) == 0 {
			if f.index_missing {
				roaring.add(&s.missing, id)
				if measure {
					result.size.missing += 1
				}
			}
			continue
		}
		if f.no_index {
			continue
		}
		#partial switch f.kind {
		case .Tag:
			tag_pieces_clear(&w.tags)
			for value in input {
				tag_split(&w.tags, transmute([]u8)value.value, f.separator, f.case_sensitive, f.index_empty)
			}
			group := -1
			for k in 0 ..< tag_piece_count(&w.tags) {
				value := tag_piece(&w.tags, k)
				if measure {
					result.size.tag_entries += 1
					result.size.tag_bytes += len(value)
				}
				vid, te := tagindex.add(&s.tag.values, value, id)
				if te != .None {
					return result, .Out_Of_Memory
				}
				if fw != nil && group < 0 {
					at, ok := forward_group(fw, i)
					if !ok {
						return result, .Out_Of_Memory
					}
					group = at
				}
				if e := forward_term(fw, &s.tag.stats, u32(vid), doc_label); e != .None {
					return result, e
				}
				if fw != nil {
					fw^[group + 1] += 1
				}
				ix.records += 1
			}
		case .Numeric:
			group := -1
			for j in 0 ..< len(input) {
				number := w.points[w.point_start[i] + j].lon
				added, error := numindex.add(s.numbers, id, number)
				if error != .None {
					return result, .Out_Of_Memory
				}
				ix.records += int(added)
				if measure {
					result.size.numbers += int(added)
				}
				if added && fw != nil {
					if group < 0 {
						at, ok := forward_group(fw, i)
						if !ok {
							return result, .Out_Of_Memory
						}
						group = at
					}
					bits := transmute(u64)number
					if _, e := append(fw, u32(bits), u32(bits >> 32)); e != nil {
						return result, .Out_Of_Memory
					}
					fw^[group + 1] += 1
				}
			}
		case .Geo:
			start := w.point_start[i]
			s.locations[id] = w.points[start]
			if len(input) > 1 {
				if s.extra_locations == nil {
					s.extra_locations = make(map[u32][]Geo_Point, ix.allocator)
				}
				points := make([]Geo_Point, len(input) - 1, ix.allocator)
				copy(points, w.points[start+1:start+len(input)])
				s.extra_locations[id] = points
			}
			ix.records += len(input)
			if measure {
				result.size.numbers += len(input)
			}
		case .Vector:
			for value in input {
				if e := s.vector.add(s.vector.ctx, id, transmute([]u8)value.value); e != .None {
					return result, .Ids_Exhausted if e == .Ids_Exhausted else .Vector_Source
				}
			}
		}
	}
	return result, .None
}

forget_document :: proc(ix: ^Index, id: u32) {
	d := doctable.slot(&ix.docs, id)
	if d == nil {
		return
	}
	termstats.document_remove(&ix.stats, d.label, d.length)
	if ix.tracked {
		forward_release(ix, id, d.label)
	}
	if ix.sorted != nil {
		sorted_forget(ix, id)
	}
	for &s in ix.slots {
		if _, exists := s.locations[id]; exists {
			delete_key(&s.locations, id)
			ix.records -= 1
			if points, multi := s.extra_locations[id]; multi {
				ix.records -= len(points)
				delete(points, ix.allocator)
				delete_key(&s.extra_locations, id)
				if len(s.extra_locations) == 0 {
					delete(s.extra_locations)
					s.extra_locations = nil
				} else if len(s.extra_locations) * 4 < cap(s.extra_locations) {
					shrink(&s.extra_locations)
				}
			}
			if len(s.locations) * 4 < cap(s.locations) {
				shrink(&s.locations)
			}
		}
		if s.vector != nil {
			s.vector.remove(s.vector.ctx, id)
		}
	}
}

drop_key :: proc(ix: ^Index, key: string) -> u32 {
	id, err := doctable.remove(&ix.docs, key)
	if err != .None {
		return 0
	}
	forget_document(ix, id)
	if ix.tracked {
		settle(ix)
	}
	return id
}

remove :: proc(ix: ^Index, key: string) -> (id: u32, found: bool) {
	write_fence(ix)
	id = drop_key(ix, key)
	return id, id != 0
}

reject :: proc(ix: ^Index, key: string) -> (id: u32, found: bool) {
	write_fence(ix)
	ix.errors.failures += 1
	id = drop_key(ix, key)
	return id, id != 0
}

rename :: proc(ix: ^Index, from, to: string) -> (id: u32, found: bool) {
	write_fence(ix)
	rid, replaced, err := doctable.rename(&ix.docs, from, to)
	if err == .None && replaced != 0 {
		forget_document(ix, replaced)
		if ix.tracked {
			settle(ix)
		}
	}
	return rid, err == .None
}

lookup :: proc(ix: ^Index, key: string) -> (u32, bool) {
	return doctable.lookup(&ix.docs, key)
}

list_fields :: proc(l: ^postings.List) -> postings.Fields {
	c: postings.Cursor
	postings.cursor_init(&c, l, nil, 0, context.temp_allocator)
	defer postings.cursor_destroy(&c)
	mask := postings.Fields(0)
	for d := postings.next(&c); d != postings.END; d = postings.next(&c) {
		mask |= postings.fields_of(&c)
	}
	return mask
}

Collect_Context :: struct {
	ix:    ^Index,
	term:  u32,
	stats: ^termstats.Stats,
}

collect :: proc(ix: ^Index) -> (removed: int, err: Error) {
	write_fence(ix)
	deleted := &ix.docs.deleted
	if roaring.is_empty(deleted) {
		return 0, .None
	}
	if ix.tracked {
		return sweep_whole(ix)
	}
	ix.upkeep.collections += 1
	for l, tid in ix.lists {
		if l == nil {
			continue
		}
		ix.upkeep.lists += 1
		ix.upkeep.postings += postings.length(l)
		ctx := Collect_Context{ix = ix, term = u32(tid), stats = &ix.stats}
		dropped, ce := postings.collect(l, deleted, proc(ctx: rawptr, doc: u32) {
			x := (^Collect_Context)(ctx)
			d := doctable.slot(&x.ix.docs, doc)
			if d != nil {
				termstats.term_remove(x.stats, x.term, d.label)
			}
		}, &ctx)
		if ce != .None {
			return removed, .Out_Of_Memory
		}
		ix.records -= dropped
		ix.postings -= dropped
		if postings.length(l) == 0 {
			termdict.remove(&ix.terms, termdict.Id(tid))
			termstats.term_forget(&ix.stats, u32(tid))
			postings.destroy(l)
			free(l, ix.allocator)
			ix.lists[tid] = nil
			ix.term_fields[tid] = 0
		} else if dropped > 0 {
			ix.term_fields[tid] = list_fields(l)
		}
	}
	for &s in ix.slots {
		if s.tag != nil {
			ctx := Collect_Context{ix = ix, stats = &s.tag.stats}
			dropped, te := tagindex.collect(&s.tag.values, deleted, proc(ctx: rawptr, value: termdict.Id, doc: u32) {
				x := (^Collect_Context)(ctx)
				d := doctable.slot(&x.ix.docs, doc)
				if d != nil {
					termstats.term_remove(x.stats, u32(value), d.label)
				}
			}, &ctx)
			if te != .None {
				return removed, .Out_Of_Memory
			}
			ix.records -= dropped
		}
		if s.numbers != nil {
			ix.records -= numindex.collect(s.numbers, deleted)
		}
		if !roaring.is_empty(&s.missing) {
			if roaring.combine_into(.Andnot, &s.missing, deleted) != .None {
				return removed, .Out_Of_Memory
			}
		}
	}
	removed = doctable.collect(&ix.docs)
	return removed, .None
}

trim :: proc(ix: ^Index) {
	write_fence(ix)
	for l in ix.lists {
		if l != nil {
			postings.trim(l)
		}
	}
	for &s in ix.slots {
		if s.numbers != nil {
			numindex.trim(s.numbers)
		}
	}
}

collect_dirty :: proc(ix: ^Index) -> (removed: int, err: Error) {
	write_fence(ix)
	return sweep_whole(ix)
}

@(private = "file")
sweep_whole :: proc(ix: ^Index) -> (removed: int, err: Error) {
	for ix.sweep.active || !roaring.is_empty(&ix.docs.deleted) {
		if !ix.sweep.active {
			collect_begin(ix) or_return
		}
		collect_step(ix, max(int)) or_return
		removed += ix.sweep.freed
	}
	return removed, .None
}

upkeep :: proc(ix: ^Index) -> (worked: bool, err: Error) {
	write_fence(ix)
	if !ix.sweep.active {
		if !collect_due(ix) {
			return false, .None
		}
		collect_begin(ix) or_return
	}
	budget := ix.sweep.budget
	if doctable.pending(&ix.docs) >= 2 * collect_threshold(ix) {
		budget = max(int)
	}
	collect_step(ix, budget) or_return
	return true, .None
}

collect_begin :: proc(ix: ^Index) -> Error {
	s := &ix.sweep
	roaring.clear(&s.docs)
	if roaring.combine_into(.Or, &s.docs, &ix.docs.deleted) != .None {
		return .Out_Of_Memory
	}
	s.next, s.freed = 0, 0
	s.partial, s.freeing = false, false
	s.budget = max(COLLECT_STEP, 2 * (ix.postings + roaring.cardinality(&s.docs)) / collect_threshold(ix))
	s.active = true
	return .None
}

collect_step :: proc(ix: ^Index, budget: int) -> Error {
	s := &ix.sweep
	left := budget
	for !s.freeing {
		if left <= 0 {
			sweep_rows_bound(s)
			return .None
		}
		if !s.partial {
			it: roaring.Iterator
			roaring.iterator_init(&it, &ix.dirty)
			found, any := roaring.advance(&it, s.next)
			if !any {
				s.freeing = true
				sweep_rows_release(s)
				roaring.iterator_init(&s.cursor, &s.docs)
				break
			}
			s.next = found + 1
			if int(found) >= len(ix.lists) || ix.lists[found] == nil {
				roaring.remove(&ix.dirty, found)
				continue
			}
			s.term = found
			postings.init(&s.fresh, ix.lists[found].layout, ix.lists[found].blocks.allocator)
			s.partial, s.tainted = true, false
			s.last, s.fields, s.dropped = 0, 0, 0
			if s.rows != nil {
				postings.cursor_rewind(s.rows, nil)
			}
		}
		term := s.term
		l := ix.lists[term]
		if s.rows == nil {
			rows, re := new(postings.Cursor, runtime.heap_allocator())
			if re != nil {
				return .Out_Of_Memory
			}
			postings.cursor_init(rows, l, nil, 0, runtime.heap_allocator())
			s.rows = rows
		}
		last, visited, dropped, fields, done, e := postings.copy_live(l, &s.fresh, &ix.docs.deleted, s.last, left, kept = s.rows)
		ix.upkeep.postings += visited
		s.last = last
		s.dropped += dropped
		s.fields |= fields
		if e != .None {
			return .Out_Of_Memory
		}
		left -= max(visited, 1)
		if !done {
			sweep_rows_bound(s)
			return .None
		}
		ix.upkeep.lists += 1
		if s.dropped > 0 {
			postings.destroy(l)
			l^ = s.fresh
			postings.trim(l)
			ix.term_fields[term] = s.fields
			ix.postings -= s.dropped
		} else {
			postings.destroy(&s.fresh)
		}
		s.fresh = {}
		s.partial = false
		if !s.tainted {
			roaring.remove(&ix.dirty, term)
		}
	}
	for {
		if left <= 0 {
			return .None
		}
		id, ok := roaring.next(&s.cursor)
		if !ok {
			break
		}
		if doctable.release(&ix.docs, id) {
			s.freed += 1
		}
		left -= 1
	}
	if doctable.released(&ix.docs, &s.docs) != .None {
		return .Out_Of_Memory
	}
	roaring.clear(&s.docs)
	s.active, s.freeing = false, false
	ix.upkeep.collections += 1
	sweep_rows_release(s)
	return .None
}

sweep_rows_release :: proc(s: ^Sweep) {
	if s.rows != nil {
		postings.cursor_destroy(s.rows)
		free(s.rows, runtime.heap_allocator())
		s.rows = nil
	}
}

sweep_rows_bound :: proc(s: ^Sweep) {
	if s.rows != nil && postings.cursor_scratch_bytes(s.rows) > ROWS_KEPT_BYTES {
		sweep_rows_release(s)
	}
}

live_fields :: proc(l: ^postings.List, deleted: ^roaring.Bitmap, wanted: postings.Fields, allocator := context.temp_allocator) -> postings.Fields {
	c: postings.Cursor
	postings.cursor_init(&c, l, deleted, 0, allocator)
	defer postings.cursor_destroy(&c)
	mask := postings.Fields(0)
	for d := postings.next(&c); d != postings.END; d = postings.next(&c) {
		mask |= postings.fields_of(&c)
		if mask & wanted != 0 {
			break
		}
	}
	return mask
}
