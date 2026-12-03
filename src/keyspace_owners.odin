package main

import "base:intrinsics"
import ht "hashtype"
import lb "label"
import ow "owner"
import st "settype"
import zt "zsettype"

ERR_OWNER_PARTITIONS :: "ERR owner partition limit reached"
OWNER_SAMPLE_BUCKETS :: 48

Owner_Active :: enum u8 {
	Expire,
	Field,
	Hash_Resize,
	Set_Resize,
	Zset_Resize,
	Rehash,
}

Owner_Weight :: enum u8 {
	Keys,
	Expires,
}

Owner_Ctx :: struct {
	hreg: ht.Registry,
	sctx: st.Context,
	zctx: zt.Context,
}

owner_compact := true

Owner_Dup :: struct {
	reader:     lb.Id,
	valid:      bool,
	shared_gen: u64,
	own_gen:    u64,
	keys:       int,
	expires:    int,
}

Owner_Counts :: struct {
	keys:     i64,
	elements: i64,
	bytes:    i64,
}

Owner_Info :: struct {
	keys:       i64,
	elements:   i64,
	bytes:      i64,
	partitions: i64,
	labels:     i64,
	quota:      i64,
}

Owner_Totals :: struct {
	holding:    i64,
	partitions: i64,
	bytes:      i64,
}

owner_active_next: [Owner_Active]int
owner_parts_total: int
owner_keys_total: int
owner_expires_total: int
owner_bytes_total: int
owner_struct_bytes: int
owner_global_bytes: int
owner_holding: int
owner_draw: u64 = 0x9E37_79B9_7F4A_7C15
owner_stream_cur: ^Label_Stream
owner_stream_spare: Label_Stream
owner_stream_cur_label: lb.Id
owner_stream_pending: Label_Stream
owner_stream_pending_seed: Label_Stream
owner_stream_pending_label: lb.Id
owner_stream_probe: Label_Stream

Owner_Stream_Memo :: struct {
	seed:   Label_Stream,
	owner:  ow.Owner,
	label:  lb.Id,
	secret: u64,
}

owner_fresh_cap :: proc "contextless" (n: int) -> int {
	if n <= 0 {
		return 0
	}
	c := 8
	for c < n {
		c *= 2
	}
	return c
}

owner_copies_bytes :: #force_inline proc "contextless" (cp: ^Label_Copies) -> int {
	return size_of(Label_Copies) + len(cp.name) + cap(cp.copies) * size_of(Label_Copy)
}

owner_registry_bytes :: #force_inline proc "contextless" (m: ^map[string]^Label_Copies) -> int {
	return size_of(map[string]^Label_Copies) + cap(m^) * (size_of(string) + size_of(^Label_Copies) + 8)
}

owner_part_bytes :: #force_inline proc "contextless" (p: ^Db) -> int {
	return key_table_charge(p) + p.heap_bytes
}

owner_part_tables :: #force_inline proc "contextless" (p: ^Db) -> int {
	return p.t[0].size + p.t[1].size
}

owner_bucket_of :: #force_inline proc "contextless" (w: int) -> u8 {
	return u8(63 - intrinsics.count_leading_zeros(u64(w)))
}

owner_rand :: #force_inline proc "contextless" () -> u64 {
	owner_draw += 0x9E37_79B9_7F4A_7C15
	z := owner_draw
	z = (z ~ (z >> 30)) * 0xBF58_476D_1CE4_E5B9
	z = (z ~ (z >> 27)) * 0x94D0_49BB_1331_11EB
	return z ~ (z >> 31)
}

owner_text_hash :: proc "contextless" (text: string) -> u64 {
	h: u64 = 0xCBF2_9CE4_8422_2325
	for i in 0 ..< len(text) {
		h = (h ~ u64(text[i])) * 0x0000_0100_0000_01B3
	}
	return h
}

owner_object_unbind :: proc(vp: ^Val_Handle) {
	obj := rawptr(vp.ref.addr)
	#partial switch vp.slab.info.type {
	case .Set:
		st.maintenance_cancel(st.Set(obj))
	case .Zset:
		zt.maintenance_cancel(zt.Zset(obj))
	case .Hash:
		ht.maintenance_cancel(ht.Hash(obj))
	}
}
