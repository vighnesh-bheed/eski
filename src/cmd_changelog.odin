package main

ERR_CHANGE_LOG_OFF :: "ERR CHANGELOG POSITION needs change-log-dir"

ERR_CHANGE_LOG_STOPPED :: "ERR the change log is stopped; restart the server to begin a new epoch"

@(private = "file")
changelog_help_lines := [?]string {
	"CHANGELOG <subcommand> [<arg> [value] [opt] ...]. Subcommands are:",
	"POSITION",
	"    Write pending changes to the change log and show its epoch and the position of its next record.",
	"    On a standby, show the epoch it follows and the position of the next record it expects.",
	"APPLY <epoch> <position> <db> <checksum> <payload>",
	"    Apply one change-log record to a server started with change-log-standby yes.",
	"HELP",
	"    Print this help.",
}

@(private = "file")
changelog_position :: proc(c: ^Conn) {
	next, running := standby_position()
	switch {
	case running:
	case change_log_dir == "":
		reply_error(c, ERR_CHANGE_LOG_OFF)
		return
	case:
		keyspace_fence()
		aof_flush(true)
		next, running = change_log_position()
		if !running {
			reply_error(c, ERR_CHANGE_LOG_STOPPED)
			return
		}
	}
	epoch := make([dynamic]u8, context.temp_allocator)
	label_hex_encode(&epoch, next.epoch[:])
	reply_map(c, 2)
	reply_bulk_str(c, "epoch")
	reply_bulk(c, epoch[:])
	reply_bulk_str(c, "next")
	reply_int(c, i64(next.position))
}

cmd_changelog :: proc(c: ^Conn, argv: [][]u8) {
	if container_precheck(c, argv, "changelog", "CHANGELOG") {
		return
	}
	if eq_nocase(argv[1], "help") {
		c.last_cmd = "changelog|help"
		reply_array(c, len(changelog_help_lines))
		for line in changelog_help_lines {
			reply_simple(c, line)
		}
		return
	}
	if eq_nocase(argv[1], "apply") {
		c.last_cmd = "changelog|apply"
		standby_apply(c, argv)
		return
	}
	c.last_cmd = "changelog|position"
	changelog_position(c)
}

@(private = "file")
changelog_commands := [?]Command{{"changelog", cmd_changelog, -2}}

@(init)
register_changelog_commands :: proc "contextless" () {
	register_commands(changelog_commands[:])
}
