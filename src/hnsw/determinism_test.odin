package hnsw

Graph_Snapshot :: struct {
	levels: [dynamic]i32,
	links:  [dynamic]u32,
	entry:  u32,
	top:    int,
}

snapshot_destroy :: proc(g: ^Graph_Snapshot) {
	delete(g.levels)
	delete(g.links)
}

snapshot_take :: proc(ix: ^Index) -> (g: Graph_Snapshot) {
	g.entry = ix.entry
	g.top = ix.max_level
	buf := make([]u32, ix.m0)
	defer delete(buf)
	for i in 0 ..< ix.slots {
		slot := u32(i)
		level := node_level(ix, slot)
		append(&g.levels, i32(level))
		for l in 0 ..< node_layers(ix, slot) {
			links := links_top_first(ix, slot, l, buf)
			append(&g.links, u32(len(links)))
			append(&g.links, ..links)
		}
	}
	return g
}

snapshot_equal :: proc(a, b: ^Graph_Snapshot) -> bool {
	if a.entry != b.entry || a.top != b.top || len(a.levels) != len(b.levels) || len(a.links) != len(b.links) {
		return false
	}
	for v, i in a.levels {
		if b.levels[i] != v {
			return false
		}
	}
	for v, i in a.links {
		if b.links[i] != v {
			return false
		}
	}
	return true
}
