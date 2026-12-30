package ship

import "core:crypto/sha2"
import "core:sys/linux"
import "../../../src/changelog"

Feed :: struct {
	target: ^changelog.Directory,
	cursor: changelog.Cursor,
	last: u64,
	fault: Object,
	manifest: Manifest,
	chain: Chain,
	reader: changelog.Reader,
	buffer: [dynamic]u8,
	hashed: Object,
	size: i64,
	hash: sha2.Context_256,
}

feed_seek :: proc(f: ^Feed, cursor: changelog.Cursor) {
	chain_close(&f.chain)
	changelog.reader_close(&f.reader)
	f.chain = {target = f.target}
	f.cursor = cursor
	f.last = 0
}

feed_close :: proc(f: ^Feed) {
	feed_seek(f, {})
	manifest_destroy(&f.manifest)
	delete(f.buffer)
	f^ = {}
}

@(private)
feed_load :: proc(f: ^Feed) -> (status: changelog.Status) {
	chain_close(&f.chain)
	f.chain.section = nil
	manifest_destroy(&f.manifest)
	manifest_load(f.target, &f.manifest) or_return
	f.chain.section = manifest_section(&f.manifest, f.cursor.epoch)
	return .Ok if f.chain.section != nil else .Wrong_Epoch
}

@(private)
feed_find :: proc(f: ^Feed) -> (entry: ^Entry, status: changelog.Status) {
	section := f.chain.section
	for &one in section.entries {
		if one.kind == .Log && one.first <= f.cursor.position && f.cursor.position <= one.last {
			return &one, .Ok
		}
	}
	if f.cursor.position < section_end(section^) {
		return nil, .Stale
	}
	return nil, .End if section.state == .Open else .Ended
}

@(private)
feed_check :: proc(f: ^Feed, entry: ^Entry) -> (status: changelog.Status) {
	object := Object{.Log, {f.cursor.epoch, entry.first}}
	fd, size := open_file(f.target.fd, object_name(object)) or_return
	defer if status != .Ok {
		linux.close(fd)
		f.hashed = {}
	}
	if size < entry.size {
		return .Corrupt
	}
	if f.hashed != object || f.size > entry.size {
		f.hashed = object
		f.size = 0
		sha2.init_256(&f.hash)
	}
	hash_range(fd, &f.hash, f.size, entry.size) or_return
	digest: Digest
	sha2.final(&f.hash, digest[:], true)
	if digest != entry.sha256 {
		return .Corrupt
	}
	f.size = entry.size
	chain_close(&f.chain)
	f.chain.fd = fd
	f.chain.log = entry
	return .Ok
}

@(private)
feed_advance :: proc(f: ^Feed) -> (status: changelog.Status) {
	entry: ^Entry
	for round in 0 ..< 3 {
		f.fault = {}
		if round > 0 || f.chain.section == nil {
			feed_load(f) or_return
		}
		entry, status = feed_find(f)
		if status == .Ok {
			f.fault = {.Log, {f.cursor.epoch, entry.first}}
			status = feed_check(f, entry)
		}
		if status == .Ok || round > 0 && f.fault == {} {
			break
		}
	}
	if status != .Ok {
		return
	}
	f.chain.from = f.cursor.position
	f.chain.through = entry.last
	read := f.reader.segment.position
	if read == 0 || read != entry.first && f.cursor.position != entry.first {
		changelog.reader_close(&f.reader)
		if status = changelog.reader_open(&f.reader, chain_disk(&f.chain), f.cursor); status != .Ok {
			changelog.reader_close(&f.reader)
			return
		}
	}
	f.last = entry.last
	return .Ok
}

feed_next :: proc(f: ^Feed) -> (record: changelog.Record, status: changelog.Status) {
	if f.cursor.position > f.last {
		feed_advance(f) or_return
	}
	record, status = changelog.reader_next(&f.reader, &f.buffer)
	if status != .Ok {
		return {}, .Corrupt if status == .End || status == .Incomplete else status
	}
	f.cursor.position += 1
	return
}
