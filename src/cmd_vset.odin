package main

import "base:runtime"
import "hnsw"
import va "vsetargs"
import vt "vsettype"

VSET_MODULE_NAME :: va.MODULE_NAME
VSET_MODULE_VERSION :: va.MODULE_VERSION
ERR_VSET_NO_KEY :: "ERR key does not exist"
ERR_VSET_COPY :: "ERR not supported for this module key"
ERR_VSET_COUNT_RANGE :: "ERR COUNT value is out of range"
VSET_REPLY_CHUNK :: 1024
VSET_SCRATCH_KEEP :: 1 << 16

vset_force_single_threaded: bool

vset_scratch: vt.Scratch
vset_hits: [dynamic]vt.Hit
vset_slots: [dynamic]u32
vset_links: [dynamic]u32
vset_floats: [dynamic]f32

vset_heap :: #force_inline proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

vset_scratch_get :: proc() -> ^vt.Scratch {
	if !vset_scratch.ready {
		vt.scratch_init(&vset_scratch, vset_heap())
	}
	return &vset_scratch
}

vset_object_release :: proc "contextless" (obj: rawptr) -> int {
	s := cast(vt.Vset)obj
	if s == nil {
		return 0
	}
	n := vt.memory_usage(s)
	context = runtime.default_context()
	vt.destroy(s)
	return n
}

vset_object_acct :: proc "contextless" (obj: rawptr) -> int {
	return vt.memory_usage(cast(vt.Vset)obj)
}

vset_object_moved :: proc "contextless" (obj: rawptr) -> int {
	if labels_on {
		return vt.charges_total(cast(vt.Vset)obj)
	}
	return vt.memory_usage(cast(vt.Vset)obj)
}

vset_object_card :: proc "contextless" (obj: rawptr) -> int {
	return vt.card(cast(vt.Vset)obj)
}

vset_attach :: proc "contextless" (e: ^Entry, s: vt.Vset) {
	entry_object_attach(e, s, .Vectorset, .Raw, vt.memory_usage(s))
}

vset_sync :: proc "contextless" (db: ^Db, s: vt.Vset, before: int) {
	object_account(db, vt.memory_usage(s) - before)
}

vset_lookup :: proc(key: []u8, read: bool) -> (e: ^Entry, s: vt.Vset, wrong: bool) {
	e = db_find_read(key) if read else db_find(key)
	if e == nil {
		return
	}
	if entry_type(e) != .Vectorset {
		return e, nil, true
	}
	return e, cast(vt.Vset)entry_object(e, .Vectorset), false
}

vset_quant :: proc "contextless" (q: va.Quant) -> vt.Quant {
	switch q {
	case .Q8:
		return .Q8
	case .Noquant:
		return .NOQUANT
	case .Bin:
		return .BIN
	}
	return .Q8
}

@(private = "file")
vset_text_int :: proc "contextless" (buf: ^[24]u8, v: int) -> string {
	n := format_i64(raw_data(buf[:]), i64(v))
	return string(buf[:n])
}

vset_reply_parse_error :: proc(c: ^Conn, err: va.Error) {
	reply_error_parts(c, err.text, err.near)
}

vset_propagate :: proc(c: ^Conn, argv: [][]u8, changed: bool) {
	pst.dirty_explicit = true
	if changed {
		pst.dirty += 1
	}
	aof_emit_explicit(c, argv, changed)
}

vset_reply_attribute :: proc(c: ^Conn, s: vt.Vset, slot: u32) {
	if text, ok := vt.element_attribute(s, slot); ok {
		reply_bulk_str(c, text)
	} else {
		reply_null(c)
	}
}

vset_trim :: proc() {
	if cap(vset_hits) > VSET_SCRATCH_KEEP {
		delete(vset_hits)
		vset_hits = nil
	}
	if cap(vset_slots) > VSET_SCRATCH_KEEP {
		delete(vset_slots)
		vset_slots = nil
	}
	if cap(vset_links) > VSET_SCRATCH_KEEP {
		delete(vset_links)
		vset_links = nil
	}
	if cap(vset_floats) > VSET_SCRATCH_KEEP {
		delete(vset_floats)
		vset_floats = nil
	}
}

vset_output_over :: proc(c: ^Conn) -> bool {
	return c.fd >= 0 && c.kind == .Redis && obuf_normal_limited && obuf_class_over(c, .Normal, &c.obuf_soft)
}

@(private = "file")
vset_layer_list :: proc(s: vt.Vset, slot: u32, layer: int, layers: int, out: ^[dynamic]u32) {
	clear(out)
	g := &s.graph
	if layer != layers - 1 {
		append(out, ..vt.layer_links(s, slot, layer, &vset_links))
		return
	}
	limit := max(g.m0, 1)
	base := slot
	if hnsw.is_twin(g, slot) {
		base = hnsw.twin_head(g, slot)
		append(out, base)
	}
	links := vt.layer_links(s, base, vt.link_layers(s, base) - 1, &vset_links)
	for other in links {
		if len(out) >= limit {
			return
		}
		if other != slot {
			append(out, other)
		}
		for t := hnsw.next_twin(g, other); t != hnsw.NONE && len(out) < limit; t = hnsw.next_twin(g, t) {
			if t != slot {
				append(out, t)
			}
		}
	}
	for t := hnsw.next_twin(g, base); t != hnsw.NONE && len(out) < limit; t = hnsw.next_twin(g, t) {
		if t != slot {
			append(out, t)
		}
	}
}

@(private = "file")
vset_bound :: proc "contextless" (b: va.Lex_Bound) -> vt.Lex_Bound {
	switch b.kind {
	case .Min:
		return {kind = .Min}
	case .Max:
		return {kind = .Max}
	case .Inclusive:
		return {kind = .Inclusive, value = b.value}
	case .Exclusive:
		return {kind = .Exclusive, value = b.value}
	}
	return {kind = .Min}
}

@(private = "file")
vset_query_check :: proc "contextless" (s: vt.Vset, req: ^va.Vsim_Request) -> vt.Failure {
	switch req.query {
	case .Element:
		if !vt.contains(s, req.element) {
			return vt.failure(.Element_Not_Found)
		}
	case .Vector:
		n := len(req.vector)
		if n == s.dim {
			return {}
		}
		if s.input_dim > 0 {
			if n != s.input_dim {
				return vt.failure(.Projection_Input_Mismatch, n, s.input_dim)
			}
			return {}
		}
		return vt.failure(.Dimension_Mismatch, n, s.dim)
	}
	return {}
}

vset_reply_hits :: proc(c: ^Conn, s: vt.Vset, hits: []vt.Hit, scores: bool, attribs: bool) {
	n := len(hits)
	switch {
	case scores && attribs:
		if c.resp >= RESP3 {
			reply_map(c, n)
		} else {
			reply_array(c, 3 * n)
		}
		for h in hits {
			reply_bulk(c, vt.element_name(s, h.slot))
			if c.resp >= RESP3 {
				reply_array(c, 2)
			}
			reply_double(c, h.score)
			vset_reply_attribute(c, s, h.slot)
		}
	case scores:
		reply_map(c, n)
		for h in hits {
			reply_bulk(c, vt.element_name(s, h.slot))
			reply_double(c, h.score)
		}
	case attribs:
		reply_map(c, n)
		for h in hits {
			reply_bulk(c, vt.element_name(s, h.slot))
			vset_reply_attribute(c, s, h.slot)
		}
	case:
		reply_array(c, n)
		for h in hits {
			reply_bulk(c, vt.element_name(s, h.slot))
		}
	}
}

ERR_MODULE_NOT_ALLOWED :: "ERR MODULE command not allowed. If the enable-module-command option is set to \"local\", you can run it from a local connection, otherwise you need to set this option in the configuration file, and then restart the server."
ERR_MODULE_LOAD :: "ERR Error loading the extension. Please check the server logs."
ERR_MODULE_UNLOAD_BUILTIN :: "ERR Error unloading module: the module can't be unloaded"
ERR_MODULE_UNLOAD_UNKNOWN :: "ERR Error unloading module: no such module with that name"

@(private = "file")
module_help_lines := [?]string {
	"MODULE <subcommand> [<arg> [value] [opt] ...]. Subcommands are:",
	"LIST",
	"    Return a list of loaded modules.",
	"LOAD <path> [<arg> ...]",
	"    Load a module library from <path>, passing to it any optional arguments.",
	"LOADEX <path> [[CONFIG NAME VALUE] [CONFIG NAME VALUE]] [ARGS ...]",
	"    Load a module library from <path>, while passing it module configurations and optional arguments.",
	"UNLOAD <name>",
	"    Unload a module.",
	"HELP",
	"    Print this help.",
}

@(private = "file")
reply_builtin_module :: proc(c: ^Conn, name: string, version: i64) {
	reply_map(c, 4)
	reply_bulk_str(c, "name")
	reply_bulk_str(c, name)
	reply_bulk_str(c, "ver")
	reply_int(c, version)
	reply_bulk_str(c, "path")
	reply_bulk_str(c, "")
	reply_bulk_str(c, "args")
	reply_array(c, 0)
}

vset_refs: [dynamic]vt.Ref

vset_view :: proc(s: vt.Vset, a: ^vt.Access) -> (v: vt.View, ok: bool) {
	err: vt.Error
	v, err = vt.view_open(s, a, vset_scratch_get())
	return v, err == .None && vt.view_exists(&v)
}

vset_presence_add :: proc(key: []u8, s: vt.Vset) {
	fresh, _ := db_upsert(key)
	entry_object_attach(fresh, s, .Vectorset, .Raw, 0)
}

vset_reply_named_attribute :: proc(c: ^Conn, s: vt.Vset, h: vt.Hit) {
	if text, ok := vt.hit_attribute(s, h); ok {
		reply_bulk_str(c, text)
	} else {
		reply_null(c)
	}
}

vset_reply_named_hits :: proc(c: ^Conn, s: vt.Vset, hits: []vt.Hit, scores: bool, attribs: bool) {
	n := len(hits)
	switch {
	case scores && attribs:
		if c.resp >= RESP3 {
			reply_map(c, n)
		} else {
			reply_array(c, 3 * n)
		}
		for h in hits {
			reply_bulk(c, vt.hit_name(s, h))
			if c.resp >= RESP3 {
				reply_array(c, 2)
			}
			reply_double(c, h.score)
			vset_reply_named_attribute(c, s, h)
		}
	case scores:
		reply_map(c, n)
		for h in hits {
			reply_bulk(c, vt.hit_name(s, h))
			reply_double(c, h.score)
		}
	case attribs:
		reply_map(c, n)
		for h in hits {
			reply_bulk(c, vt.hit_name(s, h))
			vset_reply_named_attribute(c, s, h)
		}
	case:
		reply_array(c, n)
		for h in hits {
			reply_bulk(c, vt.hit_name(s, h))
		}
	}
}

vset_search_request :: proc "contextless" (req: ^va.Vsim_Request) -> vt.Search_Request {
	return vt.Search_Request {
		kind        = .Element if req.query == .Element else .Vector,
		vector      = req.vector,
		element     = req.element,
		count       = int(req.count),
		ef          = int(req.ef),
		epsilon     = req.epsilon,
		use_epsilon = req.epsilon > 0,
		filter      = string(req.filter_text),
		use_filter  = req.has_filter,
		filter_ef   = int(req.filter_ef),
		truth       = req.truth,
	}
}

vset_names_cas :: proc "contextless" (argv: [][]u8) -> bool {
	for arg in argv[1:] {
		if len(arg) == 3 && (arg[0] | 0x20) == 'c' && (arg[1] | 0x20) == 'a' && (arg[2] | 0x20) == 's' {
			return true
		}
	}
	return false
}

vset_add_request :: proc "contextless" (req: ^va.Vadd_Request) -> vt.Add_Request {
	return vt.Add_Request {
		name     = req.element,
		vector   = req.vector,
		quant    = vset_quant(req.quant),
		reduce   = int(req.reduce),
		m        = int(req.m),
		ef       = int(req.ef),
		attr     = req.attributes,
		set_attr = req.set_attributes,
	}
}
