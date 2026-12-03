package jsondoc

Get_Mode :: enum {
	String, Expand1, Expand,
}

prior_path :: proc(paths: []string, path: string) -> bool {
	for candidate in paths {
		if candidate == path {
			return true
		}
	}
	return false
}
