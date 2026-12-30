package ship

import "core:sys/linux"
import "../../../src/changelog"
import "../../../src/seal"

@(private)
CHAIN_EPOCH :: changelog.File(-1)

@(private)
Chain :: struct {
	target: ^Target,
	section: ^Section,
	from: u64,
	through: u64,
	log: ^Entry,
	fd: linux.Fd,
	opened: seal.File_Reader,
	head: [dynamic]u8,
}

@(private)
chain_detach :: proc(chain: ^Chain) {
	if chain.log != nil {
		linux.close(chain.fd)
	}
	chain.log = nil
}

@(private)
chain_close :: proc(chain: ^Chain) {
	chain_detach(chain)
	seal.reader_destroy(&chain.opened)
	delete(chain.head)
	chain.head = nil
}

@(private)
chain_attach :: proc(chain: ^Chain, fd: linux.Fd, log: ^Entry) -> (status: changelog.Status) {
	if chain.target.key != nil {
		opened := &chain.opened
		header := unseal(chain.target, fd, log.size, .Log) or_return
		if !opened.ready || opened.state != .Open || opened.header != header {
			seal.reader_destroy(opened)
			seal.reader_init(opened, fd, log.size, chain.target.key, header, .Ship_Log, .Bounded)
			first := seal.peek(opened, seal.SEGMENT_MAX)
			if first == nil {
				return unseal_status(opened)
			}
			if resize(&chain.head, len(first)) != nil {
				seal.reader_destroy(opened)
				return .IO
			}
			copy(chain.head[:], first)
		}
		opened.fd = fd
		opened.size = log.size
	}
	chain_detach(chain)
	chain.fd = fd
	chain.log = log
	return .Ok
}

@(private)
chain_seek :: proc(chain: ^Chain, offset: i64) -> changelog.Status {
	opened := &chain.opened
	if offset < seal.plain_offset(opened) {
		header := opened.header
		seal.reader_destroy(opened)
		seal.reader_init(opened, chain.fd, chain.log.size, chain.target.key, header, .Ship_Log, .Bounded)
	}
	passed: [CHUNK_BYTES]u8 = ---
	for left := offset - seal.plain_offset(opened); left > 0; {
		n := seal.read(opened, passed[:min(left, CHUNK_BYTES)])
		if n == 0 {
			return unseal_status(opened)
		}
		left -= i64(n)
	}
	return .Ok
}

@(private)
chain_ends :: proc(chain: ^Chain, size: i64) -> bool {
	if chain.target.key == nil {
		return size == chain.log.size
	}
	return chain_seek(chain, size) == .Ok && seal.finish(&chain.opened)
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
		entry := entry_find(chain.section, .Log, name.segment.position)
		if entry == nil {
			return 0, .Missing
		}
		fd, _ := open_file(chain.target.fd, object_name({.Log, name.segment})) or_return
		if status = chain_attach(chain, fd, entry); status != .Ok {
			linux.close(fd)
			return
		}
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
	chain := (^Chain)(state)
	if chain.target.key == nil {
		return len(data), read_at(chain.fd, offset, data)
	}
	if offset + i64(len(data)) <= i64(len(chain.head)) {
		return copy(data, chain.head[offset:]), .Ok
	}
	if status := chain_seek(chain, offset); status != .Ok {
		return 0, status
	}
	return len(data), .Ok if seal.read(&chain.opened, data) == len(data) else unseal_status(&chain.opened)
}
