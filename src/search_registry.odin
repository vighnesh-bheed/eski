package main

import ow "owner"

search_age: u64

search_scope :: #force_inline proc "contextless" () -> ow.Scope {
	return access_scope() if labels_on else ow.SHARED_BOTTOM
}
