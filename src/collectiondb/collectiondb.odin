// Reads and writes osu!stable's collection.db: a version, then per collection
// a name and the MD5 hashes of its difficulties. osu! rewrites the file on
// exit, so it may only be replaced while osu! is closed (see safefile).
package collectiondb

import "core:encoding/endian"
import vmem "core:mem/virtual"
import "core:os"
import "core:strings"

Collection :: struct {
	name: string,
	md5s: [dynamic]string,
}

DB :: struct {
	arena:       vmem.Arena, // every string
	version:     int,
	collections: [dynamic]Collection,
}

Error :: enum {
	None,
	Open_Failed,
	Truncated,     // the file ends early or has trailing bytes: unknown format, leave it alone
	Out_Of_Memory,
}

// Prefix of every collection osutools writes, kept short: osu! allows 25 characters.
PREFIX :: "OT: "

init :: proc(db: ^DB, version: int) -> Error {
	if vmem.arena_init_growing(&db.arena) != nil {
		return .Out_Of_Memory
	}
	a := vmem.arena_allocator(&db.arena)
	db.version = version
	db.collections = make([dynamic]Collection, a)
	return .None
}

destroy :: proc(db: ^DB) {
	vmem.arena_destroy(&db.arena)
	db^ = {}
}

load :: proc(path: string, db: ^DB) -> Error {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return .Open_Failed
	}
	return parse(data, db)
}

parse :: proc(data: []byte, db: ^DB) -> Error {
	if e := init(db, 0); e != .None {
		return e
	}
	a := vmem.arena_allocator(&db.arena)
	r := Reader{data = data}
	db.version = int(read_i32(&r))
	n := int(read_i32(&r))
	if r.failed || n < 0 || n > len(data) {
		return .Truncated
	}
	for _ in 0 ..< n {
		c := Collection{name = strings.clone(read_string(&r), a)}
		k := int(read_i32(&r))
		if r.failed || k < 0 || k > len(data) {
			return .Truncated
		}
		c.md5s = make([dynamic]string, 0, k, a)
		for _ in 0 ..< k {
			append(&c.md5s, strings.clone(read_string(&r), a))
		}
		if r.failed {
			return .Truncated
		}
		append(&db.collections, c)
	}
	if r.pos != len(data) {
		return .Truncated
	}
	return .None
}

encode :: proc(db: ^DB, allocator := context.allocator) -> []byte {
	b := make([dynamic]byte, allocator)
	write_i32(&b, i32(db.version))
	write_i32(&b, i32(len(db.collections)))
	for c in db.collections {
		write_string(&b, c.name)
		write_i32(&b, i32(len(c.md5s)))
		for m in c.md5s {
			write_string(&b, m)
		}
	}
	return b[:]
}

find :: proc(db: ^DB, name: string) -> int {
	for c, i in db.collections {
		if c.name == name {
			return i
		}
	}
	return -1
}

// Sets a collection's maps: replaces the one with this name in place, or
// adds it at the end.
put :: proc(db: ^DB, name: string, md5s: []string) {
	a := vmem.arena_allocator(&db.arena)
	list := make([dynamic]string, 0, len(md5s), a)
	for m in md5s {
		append(&list, strings.clone(m, a))
	}
	if i := find(db, name); i >= 0 {
		db.collections[i].md5s = list
		return
	}
	append(&db.collections, Collection{name = strings.clone(name, a), md5s = list})
}

// Removes the collection of that name, if there is one.
remove :: proc(db: ^DB, name: string) -> bool {
	if i := find(db, name); i >= 0 {
		ordered_remove(&db.collections, i)
		return true
	}
	return false
}

// Removes the collections whose name starts with `prefix` (osutools' own,
// before a fresh export of the same kind).
remove_prefixed :: proc(db: ^DB, prefix: string) -> (removed: int) {
	for i := len(db.collections) - 1; i >= 0; i -= 1 {
		if strings.has_prefix(db.collections[i].name, prefix) {
			ordered_remove(&db.collections, i)
			removed += 1
		}
	}
	return
}

equal :: proc(a, b: ^DB) -> bool {
	if a.version != b.version || len(a.collections) != len(b.collections) {
		return false
	}
	for c, i in a.collections {
		d := b.collections[i]
		if c.name != d.name || len(c.md5s) != len(d.md5s) {
			return false
		}
		for m, j in c.md5s {
			if m != d.md5s[j] {
				return false
			}
		}
	}
	return true
}

@(private)
Reader :: struct {
	data:   []byte,
	pos:    int,
	failed: bool,
}

@(private)
take :: proc(r: ^Reader, n: int) -> []byte {
	if r.failed || n < 0 || r.pos + n > len(r.data) {
		r.failed = true
		return nil
	}
	b := r.data[r.pos:][:n]
	r.pos += n
	return b
}

@(private)
read_i32 :: proc(r: ^Reader) -> i32 {
	b := take(r, 4)
	if b == nil {
		return 0
	}
	v, _ := endian.get_i32(b, .Little)
	return v
}

// 0x00 = empty, 0x0b + ULEB128 length + UTF-8 bytes
@(private)
read_string :: proc(r: ^Reader) -> string {
	head := take(r, 1)
	if head == nil {
		return ""
	}
	switch head[0] {
	case 0x00:
		return ""
	case 0x0b:
		n, shift: int
		for {
			b := take(r, 1)
			if b == nil {
				return ""
			}
			n |= int(b[0] & 0x7f) << uint(shift)
			if b[0] & 0x80 == 0 {
				break
			}
			shift += 7
			if shift > 28 {
				r.failed = true
				return ""
			}
		}
		return string(take(r, n))
	}
	r.failed = true
	return ""
}

@(private)
write_i32 :: proc(b: ^[dynamic]byte, v: i32) {
	buf: [4]byte
	endian.put_i32(buf[:], .Little, v)
	append(b, ..buf[:])
}

@(private)
write_string :: proc(b: ^[dynamic]byte, s: string) {
	if s == "" {
		append(b, 0x00)
		return
	}
	append(b, 0x0b)
	n := uint(len(s))
	for {
		c := byte(n & 0x7f)
		n >>= 7
		if n != 0 {
			append(b, c | 0x80)
		} else {
			append(b, c)
			break
		}
	}
	append(b, ..transmute([]byte)s)
}
