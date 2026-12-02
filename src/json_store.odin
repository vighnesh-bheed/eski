package main

import "base:intrinsics"
import "base:runtime"
import "base:sanitizer"
import "jsondoc"

JSON_SMALL_BYTES :: 504
JSON_CHUNK_BYTES :: 48
JSON_CHUNK_LIMIT :: 1 << 30
JSON_GROWTH_LIMIT :: 1 << 16
JSON_ADDRESS_BITS :: 48
JSON_SPARE_STEPS :: 4
JSON_IDLE_BYTES :: 128
JSON_LOAD_BYTES :: 1 << 20
JSON_CHECK_STEPS :: 4096

Json_Root :: struct #raw_union {
	root: ^jsondoc.Value,
	record: [^]u8,
}

Json_Object :: struct {
	doc:   Json_Root,
	bytes: int,
	chunk: ^Json_Chunk,
	spare: uintptr,
	using layout: bit_field u64 {
		live: int | 47,
		stamp: u64 | 12,
		waiting: bool | 1,
		encoded: bool | 1,
		editing: bool | 1,
		loaded: bool | 1,
	},
}

json_object_allocator :: #force_inline proc "contextless" (object: ^Json_Object) -> runtime.Allocator {
	return {procedure = json_edit_allocator if object.editing else json_allocator, data = object}
}

json_object_document :: #force_inline proc "contextless" (object: ^Json_Object, view: ^Json_Record_View = nil) -> jsondoc.Document {
	return {root = json_read_root(object, view), allocator = json_object_allocator(object)}
}

json_execute :: proc(object: ^Json_Object, op: jsondoc.Operation, args: []string, protocol: int, allocator: runtime.Allocator, wrong_type := false) -> jsondoc.Outcome {
	if (json_write(op) && !json_record_open(object)) || (json_needs_edit(op, args) && !json_object_edit(object)) {
		return {jsondoc.reply_error(jsondoc.OUT_OF_MEMORY), false}
	}
	view: Json_Record_View = ---
	doc := json_object_document(object, &view)
	out := jsondoc.execute(&doc, op, args, protocol, allocator, wrong_type)
	if json_write(op) {
		object.doc.root = doc.root
	}
	return out
}

json_needs_edit :: #force_inline proc "contextless" (op: jsondoc.Operation, args: []string) -> bool {
	#partial switch op {
	case .Num_Incr, .Num_Mult, .Num_Pow, .Toggle, .Set, .Merge:
		return false
	case .Str_Append:
		return len(args) == 0 || args[len(args) - 1] != `""`
	case .Del, .Forget:
		return len(args) > 0 && args[0] != "$" && args[0] != "."
	}
	return json_write(op)
}

Json_Chunk :: struct {
	next: ^Json_Chunk,
	size: u32,
	used: u32,
}

@(private = "file")
Json_Large :: struct {
	base: rawptr,
	held: int,
}

Json_Counts :: struct {
	heap_allocs, heap_frees, block_allocs, block_frees, compactions: int,
}

json_counts: Json_Counts

json_heap_budget := -1

json_heap_allowed :: #force_inline proc "contextless" () -> bool {
	when ODIN_TEST {
		if json_heap_budget == 0 {
			return false
		}
		if json_heap_budget > 0 {
			json_heap_budget -= 1
		}
	}
	return true
}

json_count :: #force_inline proc "contextless" (heap_allocs := 0, heap_frees := 0, block_allocs := 0, block_frees := 0, compactions := 0) {
	when ODIN_TEST {
		json_counts.heap_allocs += heap_allocs
		json_counts.heap_frees += heap_frees
		json_counts.block_allocs += block_allocs
		json_counts.block_frees += block_frees
		json_counts.compactions += compactions
	}
}

json_chunks_bytes :: proc "contextless" (head: ^Json_Chunk) -> int {
	if head == nil {
		return 0
	}
	behind := 0
	if head.next != nil {
		behind = (^int)(uintptr(head) + size_of(Json_Chunk))^
	}
	return behind + size_of(Json_Chunk) + int(head.size)
}

@(private = "file")
json_chunk_add :: proc "contextless" (object: ^Json_Object, need: int, exact: bool) -> ^Json_Chunk {
	behind := object.chunk
	size := need
	if !exact {
		size = need + max(min(object.live >> 5, JSON_GROWTH_LIMIT), JSON_CHUNK_BYTES)
	}
	size = min(size, JSON_CHUNK_LIMIT)
	if behind != nil {
		size += size_of(int)
	}
	size = (size + 7) &~ 7
	total := size_of(Json_Chunk) + size
	if !json_heap_allowed() {
		return nil
	}
	chunk := cast(^Json_Chunk)runtime.heap_alloc(total, false)
	if chunk == nil {
		return nil
	}
	if (uintptr(chunk) + uintptr(total) - 1) >> JSON_ADDRESS_BITS != 0 {
		runtime.heap_free(chunk)
		return nil
	}
	chunk^ = {behind, u32(size), 0}
	sanitizer.address_poison_rawptr(rawptr(uintptr(chunk) + size_of(Json_Chunk)), size)
	if behind != nil {
		note := (^int)(uintptr(chunk) + size_of(Json_Chunk))
		sanitizer.address_unpoison_rawptr(note, size_of(int))
		note^ = json_chunks_bytes(behind)
		chunk.used = size_of(int)
	}
	object.chunk = chunk
	object.bytes += total
	heap_slack_add(chunk, total)
	json_count(heap_allocs = 1)
	return chunk
}

@(private = "file")
json_chunks_free :: proc "contextless" (object: ^Json_Object, first: ^Json_Chunk) {
	for chunk := first; chunk != nil; {
		next := chunk.next
		total := size_of(Json_Chunk) + int(chunk.size)
		object.bytes -= total
		heap_slack_drop(chunk, total)
		sanitizer.address_unpoison_rawptr(rawptr(uintptr(chunk) + size_of(Json_Chunk)), int(chunk.size))
		runtime.heap_free(chunk)
		json_count(heap_frees = 1)
		chunk = next
	}
}

@(private = "file", no_sanitize_address)
json_small_alloc :: proc "contextless" (object: ^Json_Object, n, size: int) -> rawptr {
	link := &object.spare
	for _ in 0 ..< JSON_SPARE_STEPS {
		word := link^
		if word == 0 {
			break
		}
		block := (^uintptr)(word & (1 << JSON_ADDRESS_BITS - 1))
		if int(word >> JSON_ADDRESS_BITS) == n >> 3 {
			link^ = block^
			object.live += n
			sanitizer.address_unpoison_rawptr(block, size)
			json_count(block_allocs = 1)
			return block
		}
		link = block
	}
	chunk := object.chunk
	if chunk == nil || int(chunk.size - chunk.used) < n {
		chunk = json_chunk_add(object, n, false)
		if chunk == nil {
			return nil
		}
	}
	p := rawptr(uintptr(chunk) + size_of(Json_Chunk) + uintptr(chunk.used))
	chunk.used += u32(n)
	object.live += n
	sanitizer.address_unpoison_rawptr(p, size)
	json_count(block_allocs = 1)
	return p
}

@(private = "file", no_sanitize_address)
json_small_free :: proc "contextless" (object: ^Json_Object, p: rawptr, n: int) {
	when ODIN_DEBUG {
		when .Address in ODIN_SANITIZER_FLAGS {
			assert_contextless(!sanitizer.address_is_poisoned(p), "a JSON block was released twice")
		} else {
			word := object.spare
			for _ in 0 ..< JSON_CHECK_STEPS {
				if word == 0 {
					break
				}
				block := word & (1 << JSON_ADDRESS_BITS - 1)
				assert_contextless(block != uintptr(p), "a JSON block was released twice")
				word = (^uintptr)(block)^
			}
		}
	}
	(^uintptr)(p)^ = object.spare
	object.spare = uintptr(p) | uintptr(n >> 3) << JSON_ADDRESS_BITS
	object.live -= n
	sanitizer.address_poison_rawptr(p, n)
	json_count(block_frees = 1)
}

@(private = "file")
json_large_alloc :: proc "contextless" (object: ^Json_Object, size, alignment: int, zero: bool) -> rawptr {
	aligned_to := max(alignment, align_of(Json_Large))
	overhead := size_of(Json_Large) + aligned_to - 1
	if size > max(int) - overhead || !json_heap_allowed() {
		return nil
	}
	held := size + overhead
	base := runtime.heap_alloc(held, zero)
	if base == nil {
		return nil
	}
	addr := (uintptr(base) + uintptr(overhead)) & ~uintptr(aligned_to - 1)
	header := (^Json_Large)(addr - size_of(Json_Large))
	header^ = {base, held}
	object.bytes += held
	heap_slack_add(base, held)
	json_count(heap_allocs = 1, block_allocs = 1)
	return rawptr(addr)
}

@(private = "file")
json_large_free :: proc "contextless" (object: ^Json_Object, p: rawptr) {
	header := (^Json_Large)(uintptr(p) - size_of(Json_Large))
	base, held := header.base, header.held
	object.bytes -= held
	heap_slack_drop(base, held)
	runtime.heap_free(base)
	json_count(heap_frees = 1, block_frees = 1)
}

json_allocator :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	object := cast(^Json_Object)data
	switch mode {
	case .Query_Features:
		if old_memory != nil {
			(cast(^runtime.Allocator_Mode_Set)old_memory)^ = {.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed, .Free, .Query_Features}
		}
		return nil, .None
	case .Free_All, .Query_Info:
		return nil, .Mode_Not_Implemented
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed, .Free:
	}
	if old_memory != nil && old_size <= 0 {
		return nil, .Invalid_Argument
	}
	if mode != .Free && old_memory != nil && size > 0 && size <= JSON_SMALL_BYTES && old_size <= JSON_SMALL_BYTES {
		n, old_n := (size + 7) &~ 7, (old_size + 7) &~ 7
		if n <= old_n {
			if n < old_n {
				json_count(block_allocs = 1)
				json_small_free(object, rawptr(uintptr(old_memory) + uintptr(n)), old_n - n)
			}
			sanitizer.address_poison_rawptr(old_memory, n)
			sanitizer.address_unpoison_rawptr(old_memory, size)
			if mode == .Resize && size > old_size {
				intrinsics.mem_zero(rawptr(uintptr(old_memory) + uintptr(old_size)), size - old_size)
			}
			return ([^]byte)(old_memory)[:size], .None
		}
	}

	bytes: []byte
	if mode != .Free && size > 0 {
		zero := mode == .Alloc || mode == .Resize
		p: rawptr
		if size <= JSON_SMALL_BYTES {
			if alignment > align_of(uintptr) {
				return nil, .Invalid_Argument
			}
			p = json_small_alloc(object, (size + 7) &~ 7, size)
			if p != nil && zero {
				intrinsics.mem_zero(p, size)
			}
		} else {
			p = json_large_alloc(object, size, alignment, zero)
		}
		if p == nil {
			return nil, .Out_Of_Memory
		}
		bytes = ([^]byte)(p)[:size]
	}
	if old_memory != nil {
		if len(bytes) != 0 {
			intrinsics.mem_copy_non_overlapping(raw_data(bytes), old_memory, min(size, old_size))
		}
		if old_size <= JSON_SMALL_BYTES {
			json_small_free(object, old_memory, (old_size + 7) &~ 7)
		} else {
			json_large_free(object, old_memory)
		}
	}
	return bytes, .None
}

json_block_held :: proc "contextless" (p: rawptr, size: int) -> int {
	if size > JSON_SMALL_BYTES {
		if p == nil {
			return size + size_of(Json_Large) + align_of(Json_Large) - 1
		}
		return (^Json_Large)(uintptr(p) - size_of(Json_Large)).held
	}
	return (size + 7) &~ 7
}

json_edit_allocator :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	return json_allocator(data, mode, size, alignment, old_memory, old_size, loc)
}

json_name_length :: proc "contextless" (name: rawptr) -> int {
	return (^Json_Large)(uintptr(name) - size_of(Json_Large)).held - size_of(Json_Large) - align_of(Json_Large) + 1
}

json_reserve :: proc "contextless" (allocator: runtime.Allocator, source: ^jsondoc.Value) {
	if allocator.procedure != json_allocator && allocator.procedure != json_edit_allocator {
		return
	}
	object := cast(^Json_Object)allocator.data
	need := jsondoc.clone_footprint(source, JSON_SMALL_BYTES, object.editing)
	chunk := object.chunk
	if need > 0 && (chunk == nil || int(chunk.size - chunk.used) < need) {
		json_chunk_add(object, need, true)
	}
}

@(init)
json_store_init :: proc "contextless" () {
	jsondoc.document_reserve = json_reserve
	jsondoc.document_swap = json_swap
	jsondoc.document_edit = json_edit_set
	jsondoc.edit_allocator = json_edit_allocator
	jsondoc.edit_name_length = json_name_length
}

json_object_idle :: proc "contextless" (object: ^Json_Object) -> (idle: int, large: int) {
	head := object.chunk
	small := json_chunks_bytes(head)
	large = object.bytes - size_of(Json_Object) - small
	if head == nil {
		return 0, large
	}
	return small - size_of(Json_Chunk) - int(head.size - head.used) - object.live, large
}

json_object_rebuild :: proc(object: ^Json_Object, source: ^jsondoc.Value, editing := false, native_order := false) -> bool {
	old_root := object.doc.root
	old_chunk, old_spare, old_live, old_editing := object.chunk, object.spare, object.live, object.editing
	object.chunk, object.spare, object.live, object.editing = nil, 0, 0, editing
	allocator := json_object_allocator(object)
	if !native_order {
		json_reserve(allocator, source)
	}
	fresh := jsondoc.clone(source, allocator, native_order)
	if fresh == nil {
		assert(object.live == 0)
		json_chunks_free(object, object.chunk)
		object.chunk, object.spare, object.live, object.editing = old_chunk, old_spare, old_live, old_editing
		return false
	}
	new_chunk, new_spare, new_live := object.chunk, object.spare, object.live
	object.chunk, object.spare, object.live, object.editing = old_chunk, old_spare, old_live, old_editing
	jsondoc.release(old_root, json_object_allocator(object))
	assert(object.live == 0)
	json_chunks_free(object, old_chunk)
	object.chunk, object.spare, object.live, object.editing = new_chunk, new_spare, new_live, editing
	object.doc.root = fresh
	object.loaded = false
	return true
}

json_object_edit :: proc(object: ^Json_Object) -> bool {
	if object.doc.root == nil || object.editing {
		return true
	}
	loaded := object.loaded
	if !json_object_rebuild(object, object.doc.root, true, loaded) {
		return false
	}
	if loaded && object.bytes + size_of(runtime.Allocator) <= JSON_LOAD_BYTES {
		json_object_rebuild(object, object.doc.root, true)
	}
	return true
}

json_edit_set :: proc(doc: ^jsondoc.Document, path: jsondoc.Path, source: ^jsondoc.Value, merge: bool) -> bool {
	if doc.allocator.procedure != json_allocator {
		return true
	}
	object := (^Json_Object)(doc.allocator.data)
	if object.doc.root != doc.root {
		return true
	}
	if !merge && !jsondoc.is_container(source) {
		value := doc.root
		for step in path.expr.steps {
			if step.descend || step.kind != .Name || jsondoc.as_object(value) == nil {
				value = nil
				break
			}
			value = jsondoc.object_lookup(jsondoc.as_object(value), step.name)
			if value == nil {
				break
			}
		}
		if value != nil && !jsondoc.is_container(value) {
			before, _ := jsondoc.value_data(value).(string)
			after, _ := jsondoc.value_data(source).(string)
			if len(before) <= jsondoc.INLINE_TEXT && len(after) <= jsondoc.INLINE_TEXT ||
			   len(before) == len(after) ||
			   len(before) > jsondoc.INLINE_TEXT && len(after) > jsondoc.INLINE_TEXT &&
			   max(len(before), len(after)) <= JSON_SMALL_BYTES && (len(before) + 7) / 8 == (len(after) + 7) / 8 {
				return true
			}
		}
	}
	if !json_object_edit(object) {
		return false
	}
	doc^ = json_object_document(object)
	return true
}

json_object_compact :: proc(object: ^Json_Object) -> bool {
	if object.doc.root == nil || !json_object_rebuild(object, object.doc.root) {
		return false
	}
	json_count(compactions = 1)
	return true
}

json_swap :: proc(doc: ^jsondoc.Document, source: ^jsondoc.Value) -> jsondoc.Swap_Result {
	if doc.allocator.procedure != json_allocator && doc.allocator.procedure != json_edit_allocator {
		return .Skipped
	}
	object := cast(^Json_Object)doc.allocator.data
	if object.doc.root != doc.root {
		return .Skipped
	}
	if !json_object_rebuild(object, source) {
		return .Failed
	}
	doc.root = object.doc.root
	doc.allocator = json_object_allocator(object)
	return .Done
}

json_object_settle :: proc "contextless" (object: ^Json_Object, strict := false) {
	if object.encoded || object.doc.root == nil {
		return
	}
	if strict {
		if object.bytes > JSON_LOAD_BYTES {
			return
		}
	} else {
		if object.spare == 0 && (object.chunk == nil || object.chunk.next == nil) {
			return
		}
		idle, large := json_object_idle(object)
		if idle < JSON_IDLE_BYTES || idle * 2 <= object.live + large {
			return
		}
	}
	context = runtime.default_context()
	json_object_compact(object)
}

json_object_new :: proc "contextless" () -> ^Json_Object {
	object := cast(^Json_Object)runtime.heap_alloc(size_of(Json_Object))
	if object != nil {
		object.bytes = size_of(Json_Object)
		heap_slack_add(object, size_of(Json_Object))
		json_count(heap_allocs = 1)
	}
	return object
}

json_object_dup :: proc(object: ^Json_Object) -> ^Json_Object {
	next := json_object_new()
	if next == nil {
		return nil
	}
	view: Json_Record_View = ---
	root := json_read_root(object, &view)
	json_reserve(json_object_allocator(next), root)
	next.doc.root = jsondoc.clone(root, json_object_allocator(next))
	if next.doc.root == nil {
		json_object_release(next)
		return nil
	}
	return next
}

json_object_clear_tree :: proc(object: ^Json_Object) {
	jsondoc.release(object.doc.root, json_object_allocator(object))
	object.doc.root = nil
	assert(object.live == 0)
	json_chunks_free(object, object.chunk)
	object.chunk = nil
	object.spare = 0
}

json_object_release :: proc "contextless" (pointer: rawptr) -> int {
	context = runtime.default_context()
	object := cast(^Json_Object)pointer
	held := object.bytes
	if object.encoded {
		json_record_free(object.doc.record, held - size_of(Json_Object))
		object.bytes = size_of(Json_Object)
	} else {
		json_object_clear_tree(object)
	}
	assert(object.bytes == size_of(Json_Object))
	heap_slack_drop(object, size_of(Json_Object))
	runtime.heap_free(object)
	json_count(heap_frees = 1)
	return held
}

json_object_at :: #force_inline proc "contextless" (entry: ^Entry) -> ^Json_Object {
	return cast(^Json_Object)entry_object(entry, .Json) if entry != nil else nil
}

json_object_attach :: proc "contextless" (entry: ^Entry, object: ^Json_Object, pack := true) {
	if pack {
		context = runtime.default_context()
		json_record_pack(object)
	}
	entry_object_attach(entry, object, .Json, .Raw, object.bytes)
	if search_active_in(entry.db) {
		search_document_changed(entry.db, key_bytes(entry.kp, &entry.db.slab), object, true)
	}
}

json_object_sync :: proc "contextless" (db: ^Db, object: ^Json_Object, previous_bytes, previous_charge: int) {
	json_object_settle(object)
	real := object.bytes - previous_bytes
	charge := json_object_content_memory(object) - previous_charge if labels_on else real
	object_charged(db, real, charge)
}

json_object_content_memory :: proc "contextless" (object: ^Json_Object) -> int {
	if object.encoded {
		return object.live
	}
	return object.doc.root.charge if object.doc.root != nil else 0
}
