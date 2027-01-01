package main

import "vmath"

VECTOR_KERNELS_SETTING :: "ESKI_AVX512"

vector_kernels_startup :: proc() -> bool {
	setting := runtime_getenv(VECTOR_KERNELS_SETTING)
	if setting == nil {
		return true
	}
	switch string(setting) {
	case "on":
		return true
	case "off":
		return vmath.select_kernels(vmath.kernels.level, {})
	}
	return false
}

vector_kernels_log :: proc() {
	k := &vmath.kernels
	l: Log_Line
	ll_begin(&l, LOG_NOTICE)
	ll_str(&l, "eski vector kernels:")
	names := [vmath.Kernel_Group]string{.Float = " f32,f64=", .Narrow = " f16,bf16,byte-l2=", .Dot = " byte-dot=", .Hamming = " binary="}
	for group in vmath.Kernel_Group {
		ll_str(&l, names[group])
		ll_str(&l, vmath.group_path(group, k.level, k.extensions))
	}
	when vmath.WIDE_SUMS {
		ll_str(&l, " comparison-sums")
	}
	ll_end(&l)
}
