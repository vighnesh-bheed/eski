package hashtype

import "base:intrinsics"

prefetch_fields :: #force_inline proc "contextless" (h: Hash) {
	if h == nil || h.lp == nil {
		return
	}
	intrinsics.prefetch_read_data(h.lp, 3)
	intrinsics.prefetch_read_data(&h.lp[64], 3)
	intrinsics.prefetch_read_data(&h.lp[128], 3)
}
