package main

import "base:runtime"
import ht "hashtype"
import st "settype"
import zt "zsettype"

Owner_Test_Part :: struct {
	db:   Db,
	hreg: ht.Registry,
	sctx: st.Context,
	zctx: zt.Context,
}

owner_test_bytes :: proc(s: string) -> []u8 {
	return raw_data(s)[:len(s)]
}

owner_test_heap_db_free :: proc(db: ^Db) {
	db_flush_in(db, false)
	free((^Owner_Test_Part)(db), runtime.heap_allocator())
}
