package main

import "core:mem"
import "core:strings"
import dt "doctable"
import fi "ftindex"
import fq "ftquery"
import ht "hashtype"
import "text"

Search_Snippet_Options :: struct {
	on: bool,
	fields: [][]u8,
	tags: Maybe([2]string),
	separator: Maybe(string),
	fragments: Maybe(int),
	length: Maybe(int),
}

Search_Snippet :: struct {
	highlight, summary: Search_Snippet_Options,
	work: ^Search_Snippet_Work,
	deferred: bool,
	parsed: ^fq.Parsed,
	started, deadline: u64,
}

SEARCH_SNIPPET_GAP :: 45

search_snippet_parse :: proc(snippet: ^Search_Snippet, highlight: bool, argv: [][]u8, at: ^int, allocator: mem.Allocator) -> string {
	out := &snippet.highlight if highlight else &snippet.summary
	out.on = true
	if snippet.started == 0 {
		snippet.started = mono_posix_ns()
	}
	for at^ < len(argv) {
		token := argv[at^]
		switch {
		case eq_nocase(token, "fields"):
			at^ += 1
			fields, err := search_counted_args(argv, at, "FIELDS", allocator)
			if err != "" { return err }
			out.fields = fields
		case highlight && eq_nocase(token, "tags"):
			if len(argv) - at^ < 3 {
				return "SEARCH_PARSE_ARGS TAGS requires two arguments"
			}
			out.tags = [2]string{string(argv[at^+1]), string(argv[at^+2])}
			at^ += 3
		case !highlight && eq_nocase(token, "separator"):
			if len(argv) - at^ < 2 {
				return search_argument_error("SEPARATOR", SEARCH_MISSING_ARGUMENT, allocator)
			}
			out.separator = string(argv[at^+1])
			at^ += 2
		case !highlight && (eq_nocase(token, "frags") || eq_nocase(token, "len")):
			frags := eq_nocase(token, "frags")
			name := "FRAGS" if frags else "LEN"
			if len(argv) - at^ < 2 { return search_argument_error(name, SEARCH_MISSING_ARGUMENT, allocator) }
			value, ok := search_number(argv[at^+1])
			if !ok { return search_argument_error(name, SEARCH_INVALID_ARGUMENT, allocator) }
			if value < 0 || value > i64(max(i32)) { return search_argument_error(name, SEARCH_ARGUMENT_BOUNDS, allocator) }
			if frags { out.fragments = int(value) } else { out.length = int(value) }
			at^ += 2
		case:
			return ""
		}
	}
	return ""
}

search_snippet_select :: proc(opt: ^Search_Snippet_Options, source, name: string) -> bool {
	if !opt.on {
		return false
	}
	if len(opt.fields) == 0 {
		return true
	}
	for field in opt.fields {
		if string(field) == source || string(field) == name {
			return true
		}
	}
	return false
}

search_snippet_validate :: proc(index: ^Search_Index, request: ^Search_Request) -> string {
	if index.spec.on_json && !request.has_return && !request.no_content &&
	   (request.snippet.highlight.on || request.snippet.summary.on) {
		return "SEARCH_QUERY_BAD HIGHLIGHT/SUMMARIZE on JSON indexes requires RETURN with explicit field names"
	}
	if request.has_return || request.no_content {
		return ""
	}
	variants := [2]^Search_Snippet_Options{&request.snippet.summary, &request.snippet.highlight}
	for variant in variants {
		for name in variant.fields {
			found := false
			for field in index.spec.definition.fields {
				if field.name == string(name) {
					found = true
					break
				}
			}
			if !found {
				return ft_error("SEARCH_PROP_NOT_FOUND No such property `", string(name), "`")
			}
		}
	}
	return ""
}

SEARCH_SNIPPET_DEFER_ROWS :: 256

search_snippet_defer :: proc(request: ^Search_Request, parsed: ^fq.Parsed, knn: bool) {
	wanted := request.snippet.highlight.on || request.snippet.summary.on
	if knn || !wanted || !request.execute_options.track_matches || request.execute_options.explain_scores || search_order_whole() {
		return
	}
	if labels_on || request.has_in_keys || (!request.no_content && request.count > SEARCH_SNIPPET_DEFER_ROWS) {
		return
	}
	db := search_scope_db(search_scope())
	if db == nil || db.expires != 0 || ht.registry_len(db.hreg) != 0 {
		return
	}
	recorded := false
	for node in parsed.query.nodes {
		#partial switch node.kind {
		case .Vector:
			return
		case .Token, .Phrase, .Prefix, .Suffix, .Infix, .Fuzzy, .Wildcard_Pattern, .Tag:
			recorded = true
		}
	}
	if !recorded {
		return
	}
	request.execute_options.track_matches = false
	request.snippet.deferred = true
	request.snippet.parsed = parsed
}

search_snippet_deadline :: proc(request: ^Search_Request, carry: ^Search_Deadline_Carry) {
	carried := carry^
	carry^ = {}
	request.snippet.deadline = 0
	timeout := u64(request.timeout_ms.? or_else ft_config_numbers[.Timeout])
	if timeout == 0 {
		return
	}
	if !carried.armed && carried.deadline != 0 {
		request.snippet.deadline = carried.deadline
		return
	}
	start := request.snippet.started
	request.snippet.deadline = start + min(timeout, (max(u64) - start) / 1_000_000) * 1_000_000
}

Search_Page_View :: struct {
	view:  Search_Query_View,
	ids:   []u32,
	shift: uint,
}

#assert(offset_of(Search_Query_View, state) == 0)

#assert(offset_of(Search_Page_View, view) == 0)

SEARCH_PAGE_HASH :: u32(0x9E3779B1)

search_page_accept :: proc(ctx: rawptr, data: ^fi.Index, id: u32, key: string) -> bool {
	page := (^Search_Page_View)(ctx)
	mask := u32(len(page.ids) - 1)
	at := (id * SEARCH_PAGE_HASH) >> page.shift
	for {
		held := page.ids[at & mask]
		if held == id {
			break
		}
		if held == 0 {
			search_work_note(.Page_Rejects)
			return false
		}
		at += 1
	}
	return search_accept_document(ctx, data, id, key)
}

search_page_ids :: proc(page: ^Search_Page_View, rows: []Search_Row) {
	if len(page.view.view.indexes) != 1 || page.view.view.ctx != rawptr(page) {
		return
	}
	data := page.view.view.indexes[0]
	for &row in rows {
		doc := dt.get(&data.docs, row.id)
		if doc == nil || doc.key != row.key {
			return
		}
	}
	bits: uint = 1
	for 1 << bits < 2 * len(rows) {
		bits += 1
	}
	page.ids = make([]u32, 1 << bits, context.temp_allocator)
	page.shift = 32 - bits
	mask := u32(len(page.ids) - 1)
	for &row in rows {
		at := (row.id * SEARCH_PAGE_HASH) >> page.shift
		for page.ids[at & mask] != 0 && page.ids[at & mask] != row.id {
			at += 1
		}
		page.ids[at & mask] = row.id
	}
	page.view.view.accept = search_page_accept
}

search_snippet_matches :: proc(c: ^Conn, page: ^Search_Page_View, index: ^Search_Index, request: ^Search_Request, rows: []Search_Row, walker: ^Search_Walker = nil) -> bool {
	a := context.temp_allocator
	view := &page.view
	search_work_note(.Second_Passes)
	keys := make([][]u8, len(rows), a)
	for &row, i in rows {
		keys[i] = transmute([]u8)row.key
	}
	if !search_query_view_open(view, index, search_scope(), request.timeout_ms, keys) {
		reply_error(c, SEARCH_OUT_OF_MEMORY)
		return false
	}
	if view.state.deadline != 0 && request.snippet.deadline != 0 {
		view.state.deadline = request.snippet.deadline
	}
	when ODIN_TEST {
		search_deadline_seen[1] = view.state.deadline
	}
	search_page_ids(page, rows)
	options := request.execute_options
	options.unscored_wildcard = request.has_in_keys
	options.track_matches = true
	options.view = &view.view
	options.builtin_patterns = true
	for data, ordinal in view.view.indexes {
		result, problem, query_error := search_walk_query(walker, .Highlight, view, ordinal, request.snippet.parsed, options)
		if problem == .None && search_deadline_reached(&view.state) {
			problem = .Timeout
		}
		if problem != .None {
			search_execution_error(c, problem, query_error)
			fi.result_destroy(&result)
			return false
		}
		if len(result.matches) == 0 {
			fi.result_destroy(&result)
			continue
		}
		scope := view.state.scopes[data]
		for &row in rows {
			if row.scope != scope {
				continue
			}
			if id, found := dt.lookup(&data.docs, row.key); found {
				if words, tracked := result.matches[id]; tracked {
					row.matches = words
				}
			}
		}
		if view.results == nil {
			view.results = make([dynamic]fi.Result, a)
		}
		append(&view.results, result)
	}
	return true
}

Search_Span :: struct {
	start, end: int,
}

Search_Snippet_Work :: struct {
	tok:      text.Doc_Tokenizer,
	folded:   [dynamic]u8,
	stem_buf: [dynamic]u8,
	words:    [dynamic]Search_Span,
	matches:  [dynamic]int,
	stemmers: text.Stemmers,
}

search_snippet_work :: proc(snippet: ^Search_Snippet) -> ^Search_Snippet_Work {
	if snippet.work == nil {
		a := context.temp_allocator
		work := new(Search_Snippet_Work, a)
		text.doc_tokenizer_init(&work.tok, a)
		work.folded = make([dynamic]u8, a)
		work.stem_buf = make([dynamic]u8, a)
		work.words = make([dynamic]Search_Span, a)
		work.matches = make([dynamic]int, a)
		fi.install_stemmers(&work.stemmers)
		snippet.work = work
	}
	return snippet.work
}

search_snippet_value :: proc(index: ^Search_Index, snippet: ^Search_Snippet, row: ^Search_Row, source, name, value: string) -> string {
	variant := snippet.highlight.on || snippet.summary.on
	if !variant || value == "" {
		return value
	}
	highlight := search_snippet_select(&snippet.highlight, source, name)
	summary := search_snippet_select(&snippet.summary, source, name)
	if !highlight && !summary {
		return value
	}
	field: ^fi.Field
	for &item in index.spec.definition.fields {
		if item.kind == .Text && item.name == name && item.source == source {
			field = &item
			break
		}
	}
	if field == nil {
		return value
	}
	fragments := snippet.summary.fragments.? or_else 3
	opening := max(1, snippet.summary.length.? or_else 20)
	if len(row.matches) == 0 && !summary {
		return value
	}
	if summary && fragments <= 0 {
		return ""
	}
	a := context.temp_allocator
	work := search_snippet_work(snippet)
	text.doc_tokenizer_reset(&work.tok, transmute([]u8)value)
	clear(&work.words)
	clear(&work.matches)
	token: text.Token
	stemmer := work.stemmers[index.spec.definition.language]
	stemming := !field.no_stem && stemmer != nil
	clusters, last_end := 0, 0
	for text.doc_tokenizer_next(&work.tok, &token) {
		if summary {
			if len(row.matches) == 0 && len(work.words) == opening {
				break
			}
			if clusters == fragments && token.start - last_end > SEARCH_SNIPPET_GAP {
				break
			}
		}
		search_work_note(.Tokens)
		append(&work.words, Search_Span{token.start, token.end})
		if len(row.matches) == 0 {
			continue
		}
		clear(&work.folded)
		text.fold(token.text, token.tail, &work.folded)
		hit := false
		stemmed, stem_ok := false, false
		stem: []u8
		for match in row.matches {
			if match == string(work.folded[:]) {
				hit = true
				break
			}
			if stemming && len(match) > 0 && match[0] == text.STEM_PREFIX {
				if !stemmed {
					resize(&work.stem_buf, 2 * len(work.folded) + 16)
					stem, stem_ok = stemmer(work.folded[:], work.stem_buf[:])
					stemmed = true
				}
				if stem_ok && string(stem) == match[1:] {
					hit = true
					break
				}
			}
		}
		if hit {
			if len(work.matches) == 0 || token.start - last_end > SEARCH_SNIPPET_GAP {
				clusters += 1
			}
			last_end = token.end
			append(&work.matches, len(work.words) - 1)
		}
	}
	words, matches := work.words[:], work.matches[:]
	tags := snippet.highlight.tags.? or_else [2]string{"<b>", "</b>"}
	if !highlight {
		tags = {}
	}
	out := strings.builder_make(a)
	if !summary {
		search_snippet_append(&out, value, words, matches, {0, len(value)}, tags)
		return strings.to_string(out)
	}
	separator := snippet.summary.separator.? or_else "... "
	length := min(10, snippet.summary.length.? or_else 20)
	if len(matches) == 0 {
		if len(words) != 0 {
			n := min(len(words), opening)
			strings.write_string(&out, value[:words[n-1].end])
			strings.write_string(&out, separator)
		}
		return strings.to_string(out)
	}
	for at, emitted := 0, 0; at < len(matches) && emitted < fragments; emitted += 1 {
		next := at + 1
		for next < len(matches) && words[matches[next]].start - words[matches[next-1]].end <= SEARCH_SNIPPET_GAP {
			next += 1
		}
		first, last := matches[at], matches[next-1]
		span := Search_Span{words[first].start, words[last].end}
		for i := first - 1; i >= 0 && words[first].start - words[i].start <= length; i -= 1 {
			span.start = words[i].start
		}
		for i := last + 1; i < len(words) && words[i].end - words[last].end < length; i += 1 {
			span.end = words[i].end
		}
		search_snippet_append(&out, value, words, matches[at:next], span, tags)
		strings.write_string(&out, separator)
		at = next
	}
	return strings.to_string(out)
}

search_snippet_append :: proc(out: ^strings.Builder, value: string, words: []Search_Span, matches: []int, span: Search_Span, tags: [2]string) {
	at := span.start
	for match in matches {
		word := words[match]
		if word.start < span.start || word.end > span.end {
			continue
		}
		strings.write_string(out, value[at:word.start])
		strings.write_string(out, tags[0])
		strings.write_string(out, value[word.start:word.end])
		strings.write_string(out, tags[1])
		at = word.end
	}
	strings.write_string(out, value[at:span.end])
}
