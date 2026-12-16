package osudb

import "core:encoding/endian"

// Walks osu!stable's scores.db (format: the osu! wiki's "Legacy database
// file structure") without keeping anything: true when the whole file reads
// as beatmaps and scores and ends exactly where the last score does. Used to
// check a copy before it replaces the real file.
check_scores :: proc(data: []byte) -> (maps, scores: int, ok: bool) {
	r := Walker{data = data}
	_ = read_u32(&r) // version
	n_maps := read_u32(&r)
	for _ in 0 ..< n_maps {
		if r.bad {
			return
		}
		skip_string(&r) // beatmap md5
		n_scores := read_u32(&r)
		for _ in 0 ..< n_scores {
			if r.bad {
				return
			}
			skip(&r, 1 + 4)  // mode, version
			skip_string(&r)  // beatmap md5
			skip_string(&r)  // player
			skip_string(&r)  // replay md5
			skip(&r, 6 * 2 + 4 + 2 + 1) // hit counts, score, max combo, perfect
			mods := read_u32(&r)
			skip_string(&r)  // always empty
			skip(&r, 8 + 4 + 8) // timestamp, -1, online score id
			TARGET_PRACTICE :: 1 << 23
			if mods & TARGET_PRACTICE != 0 {
				skip(&r, 8)
			}
			scores += 1
		}
		maps += 1
	}
	ok = !r.bad && r.pos == len(data)
	return
}

@(private = "file")
Walker :: struct {
	data: []byte,
	pos:  int,
	bad:  bool, // ran past the end or met something that is no string
}

@(private = "file")
skip :: proc(r: ^Walker, n: int) {
	if r.bad || r.pos + n > len(r.data) {
		r.bad = true
		return
	}
	r.pos += n
}

@(private = "file")
read_u32 :: proc(r: ^Walker) -> u32 {
	if r.bad || r.pos + 4 > len(r.data) {
		r.bad = true
		return 0
	}
	v, _ := endian.get_u32(r.data[r.pos:], .Little)
	r.pos += 4
	return v
}

// 0x00 = no string, 0x0b + ULEB128 length + UTF-8 bytes.
@(private = "file")
skip_string :: proc(r: ^Walker) {
	if r.bad || r.pos >= len(r.data) {
		r.bad = true
		return
	}
	tag := r.data[r.pos]
	r.pos += 1
	switch tag {
	case 0x00:
		return
	case 0x0b:
	case:
		r.bad = true
		return
	}
	n, shift := 0, uint(0)
	for {
		if r.pos >= len(r.data) || shift > 28 {
			r.bad = true
			return
		}
		b := r.data[r.pos]
		r.pos += 1
		n |= int(b & 0x7f) << shift
		if b & 0x80 == 0 {
			break
		}
		shift += 7
	}
	skip(r, n)
}

// One score from scores.db (osu!stable's local scores).
Local_Score :: struct {
	mode:    u8,
	md5:     string, // beatmap MD5
	player:  string,
	n300, n100, n50, geki, katu, miss: int,
	score:   i64,
	combo:   int,
	perfect: bool,
	mods:    u32,
}

// Reads every score of scores.db; the strings point into `data`.
read_scores :: proc(data: []byte, allocator := context.allocator) -> (list: [dynamic]Local_Score, ok: bool) {
	list = make([dynamic]Local_Score, allocator)
	r := Walker{data = data}
	_ = read_u32(&r) // version
	n_maps := read_u32(&r)
	for _ in 0 ..< n_maps {
		if r.bad {
			return
		}
		skip_string(&r)
		n_scores := read_u32(&r)
		for _ in 0 ..< n_scores {
			if r.bad {
				return
			}
			sc: Local_Score
			sc.mode = read_u8(&r)
			_ = read_u32(&r) // version
			sc.md5 = read_string(&r)
			sc.player = read_string(&r)
			skip_string(&r) // replay md5
			counts := [6]^int{&sc.n300, &sc.n100, &sc.n50, &sc.geki, &sc.katu, &sc.miss}
			for c in counts {
				c^ = int(read_u16(&r))
			}
			sc.score = i64(i32(read_u32(&r)))
			sc.combo = int(read_u16(&r))
			sc.perfect = read_u8(&r) != 0
			sc.mods = read_u32(&r)
			skip_string(&r)
			skip(&r, 8 + 4 + 8)
			TARGET_PRACTICE :: 1 << 23
			if sc.mods & TARGET_PRACTICE != 0 {
				skip(&r, 8)
			}
			append(&list, sc)
		}
	}
	ok = !r.bad && r.pos == len(data)
	return
}

@(private = "file")
read_u8 :: proc(r: ^Walker) -> u8 {
	if r.bad || r.pos + 1 > len(r.data) {
		r.bad = true
		return 0
	}
	v := r.data[r.pos]
	r.pos += 1
	return v
}

@(private = "file")
read_u16 :: proc(r: ^Walker) -> u16 {
	if r.bad || r.pos + 2 > len(r.data) {
		r.bad = true
		return 0
	}
	v, _ := endian.get_u16(r.data[r.pos:], .Little)
	r.pos += 2
	return v
}

@(private = "file")
read_string :: proc(r: ^Walker) -> string {
	start := r.pos
	skip_string(r)
	if r.bad {
		return ""
	}
	s := string(r.data[start:r.pos])
	if len(s) <= 1 {
		return ""
	}
	// tag byte and ULEB128 length in front of the text
	i := 1
	for i < len(s) && s[i] & 0x80 != 0 {
		i += 1
	}
	return s[i + 1:]
}
