package ftindex

import "base:intrinsics"
import "base:runtime"

ID_MAP_MIN :: 16

Id_Entry :: struct($V: typeid) {
	key:   u32,
	value: V,
}

Id_Map :: struct($V: typeid) {
	entries:   []Id_Entry(V),
	count:     int,
	shift:     u32,
	allocator: runtime.Allocator,
}

#assert(size_of(Id_Entry(u32)) == 8)
#assert(ID_MAP_MIN & (ID_MAP_MIN - 1) == 0)

@(private = "file")
id_home :: #force_inline proc "contextless" (key: u32, shift: u32) -> int {
	return int((u64(key) * 0x9E37_79B9_7F4A_7C15) >> shift)
}

id_map_init :: proc(m: ^Id_Map($V), allocator: runtime.Allocator) {
	m^ = {allocator = allocator}
}

id_map_destroy :: proc(m: ^Id_Map($V)) {
	delete(m.entries, m.allocator)
	m.entries = nil
	m.count = 0
}

id_map_get :: proc "contextless" (m: ^Id_Map($V), key: u32) -> (value: V, found: bool) {
	mask := len(m.entries) - 1
	if mask < 0 || key == 0 {
		return
	}
	for i := id_home(key, m.shift); ; i = (i + 1) & mask {
		if m.entries[i].key == key {
			return m.entries[i].value, true
		}
		if m.entries[i].key == 0 {
			return
		}
	}
}

@(private = "file")
id_map_rehash :: proc(m: ^Id_Map($V), size: int) -> bool {
	entries, err := make([]Id_Entry(V), size, m.allocator)
	if err != nil {
		return false
	}
	shift := u32(64 - intrinsics.count_trailing_zeros(size))
	for e in m.entries {
		if e.key != 0 {
			i := id_home(e.key, shift)
			for entries[i].key != 0 {
				i = (i + 1) & (size - 1)
			}
			entries[i] = e
		}
	}
	delete(m.entries, m.allocator)
	m.entries, m.shift = entries, shift
	return true
}

id_map_reserve :: proc(m: ^Id_Map($V)) -> bool {
	if (m.count + 1) * 4 <= len(m.entries) * 3 {
		return true
	}
	return id_map_rehash(m, max(ID_MAP_MIN, 2 * len(m.entries)))
}

id_map_set :: proc "contextless" (m: ^Id_Map($V), key: u32, value: V) -> bool {
	mask := len(m.entries) - 1
	if mask < 0 || key == 0 {
		return false
	}
	for i := id_home(key, m.shift); ; i = (i + 1) & mask {
		e := &m.entries[i]
		if e.key == key {
			e.value = value
			return true
		}
		if e.key == 0 {
			if (m.count + 1) * 4 > len(m.entries) * 3 {
				return false
			}
			e^ = {key, value}
			m.count += 1
			return true
		}
	}
}

id_map_remove :: proc(m: ^Id_Map($V), key: u32) {
	mask := len(m.entries) - 1
	if mask < 0 || key == 0 {
		return
	}
	i := id_home(key, m.shift)
	for m.entries[i].key != key {
		if m.entries[i].key == 0 {
			return
		}
		i = (i + 1) & mask
	}
	for j := (i + 1) & mask; m.entries[j].key != 0; j = (j + 1) & mask {
		if (j - id_home(m.entries[j].key, m.shift)) & mask >= (j - i) & mask {
			m.entries[i] = m.entries[j]
			i = j
		}
	}
	m.entries[i] = {}
	m.count -= 1
	if m.count == 0 {
		id_map_destroy(m)
	} else if len(m.entries) > ID_MAP_MIN && m.count * 4 < len(m.entries) {
		size := ID_MAP_MIN
		for m.count * 4 > size * 3 {
			size *= 2
		}
		id_map_rehash(m, size)
	}
}
