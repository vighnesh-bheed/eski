package ship

import "core:sys/linux"
import "../../../src/changelog"

@(private)
CHAIN_EPOCH :: changelog.File(-1)

@(private)
Chain :: struct {
	target: ^changelog.Directory,
	section: ^Section,
	from: u64,
	through: u64,
	log: ^Entry,
	fd: linux.Fd,
}

@(private)
chain_close :: proc(chain: ^Chain) {
	if chain.log != nil {
		linux.close(chain.fd)
	}
	chain.log = nil
}

@(private)
chain_disk :: proc(chain: ^Chain) -> changelog.Disk {
	return {
		state = chain,
		list = chain_list,
		open = chain_open,
		close = proc(state: rawptr, file: changelog.File) {},
		size = chain_size,
		read = chain_read,
	}
}

@(private)
chain_list :: proc(state: rawptr, ids: ^[dynamic]changelog.Cursor) -> changelog.Status {
	chain := (^Chain)(state)
	for entry in chain.section.entries {
		if entry.kind == .Log && entry.last >= chain.from && entry.first <= chain.through {
			append(ids, changelog.Cursor{chain.section.info.epoch, entry.first})
		}
	}
	return .Ok
}

@(private)
chain_open :: proc(state: rawptr, name: changelog.File_Name, mode: changelog.Open_Mode) -> (file: changelog.File, status: changelog.Status) {
	chain := (^Chain)(state)
	if name.kind == .Epoch {
		return CHAIN_EPOCH, .Ok
	}
	if chain.log == nil || chain.log.first != name.segment.position {
		chain_close(chain)
		entry := entry_find(chain.section, .Log, name.segment.position)
		if entry == nil {
			return 0, .Missing
		}
		chain.fd, _ = open_file(chain.target.fd, object_name({.Log, name.segment})) or_return
		chain.log = entry
	}
	return changelog.File(chain.fd), .Ok
}

@(private)
chain_epoch :: proc(state: rawptr, out: ^[changelog.SCOPED_EPOCH_SIZE]u8) -> []u8 {
	return changelog.encode_epoch((^Chain)(state).section.info, out)
}

@(private)
chain_size :: proc(state: rawptr, file: changelog.File) -> (i64, changelog.Status) {
	if file == CHAIN_EPOCH {
		buffer: [changelog.SCOPED_EPOCH_SIZE]u8
		return i64(len(chain_epoch(state, &buffer))), .Ok
	}
	return (^Chain)(state).log.size, .Ok
}

@(private)
chain_read :: proc(state: rawptr, file: changelog.File, offset: i64, data: []u8) -> (int, changelog.Status) {
	if file == CHAIN_EPOCH {
		buffer: [changelog.SCOPED_EPOCH_SIZE]u8
		return copy(data, chain_epoch(state, &buffer)[offset:]), .Ok
	}
	return len(data), read_at(linux.Fd(file), offset, data)
}
