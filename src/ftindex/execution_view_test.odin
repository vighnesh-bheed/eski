package ftindex

import "core:strings"
import "../retrieve"

View_Scorer :: struct {
	collection: retrieve.Collection,
	text_df, tag_df: u64,
}

view_scorer :: proc(state: ^View_Scorer) -> retrieve.Scorer {
	return retrieve.Scorer {
		ctx = state,
		begin = proc(ctx: rawptr, c: retrieve.Collection) {
			s := (^View_Scorer)(ctx)
			s^ = View_Scorer{collection = c}
		},
		prepare = proc(ctx: rawptr, term: retrieve.Term_Statistics) -> f64 {
			s := (^View_Scorer)(ctx)
			if term.kind == .Term {
				s.text_df = term.containing
			} else if term.kind == .Tag {
				s.tag_df = term.containing
			}
			return f64(term.containing)
		},
		term = proc(ctx: rawptr, leaf: ^retrieve.Leaf, hit: retrieve.Hit, doc: ^retrieve.Document) -> f64 {
			return leaf.prepared
		},
	}
}

View_Accept_State :: struct {
	calls: int,
	expire_after: int,
}

view_test_accept :: proc(ctx: rawptr, ix: ^Index, id: u32, key: string) -> bool {
	state := (^View_Accept_State)(ctx)
	state.calls += 1
	return !strings.has_prefix(key, "blocked")
}

view_test_timeout :: proc(ctx: rawptr) -> bool {
	state := (^View_Accept_State)(ctx)
	return state.expire_after >= 0 && state.calls >= state.expire_after
}
