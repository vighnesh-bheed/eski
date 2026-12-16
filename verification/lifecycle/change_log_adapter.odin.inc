
lifecycle_change_log_held :: proc() -> bool {
	return change_log_active && change_log_directory.fd >= 0 && change_log_directory.writer >= 0
}

lifecycle_change_log_reset :: proc() -> bool {
	return !change_log_active && change_log_directory.fd == -1 && change_log_directory.writer == -1
}
