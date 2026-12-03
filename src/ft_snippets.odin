package main

import "core:mem"
import "core:strings"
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
	search_deadline_carry = {true, 0}
}

search_snippet_deadline :: proc(request: ^Search_Request) {
	carried := search_deadline_carry
	search_deadline_carry = {}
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

SEARCH_PAGE_HASH :: u32(0x9E3779B1)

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
