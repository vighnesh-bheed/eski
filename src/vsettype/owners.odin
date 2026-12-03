package vsettype

import "../hnsw"
import lbl "../label"
import "../rax"

OWNER_PART_BASE :: u32(1) << 16
SCAN_STALE :: max(u64)

Compact_Block :: struct {
	using head: Part_Head,
	charge:     Charge,
	uid:        u64,
	seed:       u64,
	tally:      Tally,
}

Owner_Slot :: struct {
	owner: Owner,
	scope: ^Owner_Scope,
}

Owner_Scope :: struct {
	charge:      Charge,
	names:       ^rax.Rax,
	parts:       [^]^Part_Head,
	using own:   Name_Set,
	seen_shared: u64,
	owner:       Owner,
	part_len:    u16,
	part_cap:    u16,
	collide:     bool,
}

Owner_Index :: struct {
	ledger:     Ledger,
	index:      Charge,
	parts:      [^]^Part_Head,
	free:       [^]u32,
	slots:      [^]Owner_Slot,
	part_cap:   u32,
	part_high:  u32,
	free_len:   u32,
	free_cap:   u32,
	slot_cap:   u32,
	slot_len:   u32,
	rax_bytes:  int,
	shared_gen: u64,
}

owner_part_by_id :: #force_inline proc "contextless" (idx: ^Owner_Index, id: u32) -> ^Part_Head {
	if idx == nil {
		return nil
	}
	local := id - OWNER_PART_BASE
	if local >= idx.part_high {
		return nil
	}
	return idx.parts[local]
}

owner_home :: #force_inline proc "contextless" (o: Owner, mask: u32) -> u32 {
	return u32(mix64(u64(o))) & mask
}

owner_scope :: proc "contextless" (s: Vset, o: Owner) -> ^Owner_Scope {
	if s == nil || s.lab == nil || o == SHARED {
		return nil
	}
	idx := s.lab.owners
	if idx == nil || idx.slot_len == 0 {
		return nil
	}
	mask := idx.slot_cap - 1
	i := owner_home(o, mask)
	for {
		sl := &idx.slots[i]
		if sl.owner == o {
			return sl.scope
		}
		if sl.owner == SHARED {
			return nil
		}
		i = (i + 1) & mask
	}
}

owners_detach :: proc(s: Vset) {
	idx := s.lab.owners
	if idx == nil {
		return
	}
	charge_free(&idx.index, idx.parts)
	charge_free(&idx.index, idx.free)
	charge_free(&idx.index, idx.slots)
	block_free(&s.ledger, idx)
	s.lab.owners = nil
}

scope_index :: proc "contextless" (scope: ^Owner_Scope) -> Name_Index {
	if scope == nil {
		return {}
	}
	return Name_Index{tree = scope.names, set = &scope.own, charge = &scope.charge, stale = &scope.seen_shared}
}

scope_lower :: proc "contextless" (scope: ^Owner_Scope, l: lbl.Id) -> int {
	lo, hi := 0, int(scope.part_len)
	for lo < hi {
		mid := (lo + hi) / 2
		if scope.parts[mid].label < l {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

scope_part_at :: proc "contextless" (scope: ^Owner_Scope, l: lbl.Id) -> ^Part_Head {
	if scope == nil {
		return nil
	}
	i := scope_lower(scope, l)
	if i < int(scope.part_len) && scope.parts[i].label == l {
		return scope.parts[i]
	}
	return nil
}

scope_replace :: proc "contextless" (s: Vset, old: ^Part_Head, fresh: ^Part_Head) {
	idx := s.lab.owners
	idx.parts[fresh.id - OWNER_PART_BASE] = fresh
	scope := owner_scope(s, fresh.owner)
	if i := scope_lower(scope, fresh.label); i < int(scope.part_len) && scope.parts[i] == old {
		scope.parts[i] = fresh
	}
}

part_uid :: #force_inline proc "contextless" (p: ^Part_Head) -> u64 {
	if p.kind == .Compact {
		return (^Compact_Block)(p).uid
	}
	return part_graph(p).node_uid
}

part_uid_bump :: #force_inline proc "contextless" (p: ^Part_Head) -> u64 {
	if p.kind == .Compact {
		blk := (^Compact_Block)(p)
		blk.uid += 1
		return blk.uid
	}
	g := part_graph(p)
	g.node_uid += 1
	return g.node_uid
}

owner_graduate :: proc(s: Vset, p: ^Part_Head, sc: ^Scratch) -> Error {
	idx := s.lab.owners
	compact := (^Compact_Block)(p)
	blk := (^Part_Block)(block_alloc(&idx.ledger, size_of(Part_Block), align_of(Part_Block), true))
	if blk == nil {
		return .Out_Of_Memory
	}
	blk.head = compact.head
	blk.kind = .Block
	blk.charge = Charge{bytes = compact.charge.bytes, root = &idx.ledger}
	alloc := charge_allocator(&blk.charge)
	blk.arena.allocator = alloc
	if hnsw.init(&blk.graph, graph_params(s.graph.m, compact.seed), graph_distance, &blk.part, alloc) != .None {
		block_free(&idx.ledger, blk)
		return .Out_Of_Memory
	}
	blk.graph.node_uid = compact.uid
	if part_graduate(s, &blk.part, sc) != .None {
		hnsw.destroy(&blk.graph)
		block_free(&idx.ledger, blk)
		return .Out_Of_Memory
	}
	blk.tally = Tally{content = compact.tally.content}
	tally_levels_refresh(&blk.head)
	scope_replace(s, p, &blk.head)
	block_free(&idx.ledger, compact)
	return .None
}

owners_destroy :: proc(s: Vset) {
	idx := s.lab.owners
	for i in 0 ..< idx.slot_cap {
		sl := idx.slots[i]
		if sl.owner == SHARED {
			continue
		}
		scope := sl.scope
		for j in 0 ..< scope.part_len {
			p := scope.parts[j]
			part_release_all(s, p)
			block_free(&idx.ledger, p)
		}
		for j in 0 ..< scope.multi_len {
			charge_free(&scope.charge, scope.multis[j])
		}
		charge_free(&scope.charge, scope.multis)
		charge_free(&scope.charge, scope.parts)
		rax.destroy(scope.names)
		block_free(&idx.ledger, scope)
	}
	owners_detach(s)
}
