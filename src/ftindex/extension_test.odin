package ftindex

import "core:strings"
import "../termdict"

suffix_scan :: proc(ctx: rawptr, d: ^termdict.Dictionary, pattern: string, limit: int, out: ^[dynamic]termdict.Id) -> (truncated: bool, err: termdict.Error) {
	it: termdict.Iterator
	termdict.iterator_seek(&it, d, "")
	defer termdict.iterator_close(&it)
	for {
		term, id, ok := termdict.iterator_next(&it)
		if !ok {
			return false, .None
		}
		if strings.has_suffix(term, pattern) {
			if limit >= 0 && len(out) >= limit {
				return true, .None
			}
			append(out, id)
		}
	}
}
