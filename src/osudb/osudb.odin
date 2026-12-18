// Reader for osu! stable's osu!.db (the beatmap database).
// Format: https://github.com/ppy/osu/wiki/Legacy-database-file-structure
package osudb

import "core:encoding/endian"
import "core:os"
import "core:strings"

import osuclean "../osuclean"

Grade :: enum u8 {
	SSH  = 0, // silver SS
	SH   = 1, // silver S
	SS   = 2,
	S    = 3,
	A    = 4,
	B    = 5,
	C    = 6,
	D    = 7,
	None = 9,
}

Ranked_Status :: enum u8 {
	Unknown     = 0,
	Unsubmitted = 1,
	Pending     = 2, // also WIP and graveyard
	Unused      = 3,
	Ranked      = 4,
	Approved    = 5,
	Qualified   = 6,
	Loved       = 7,
}

@(private)
GRADE_ORDER :: [4]osuclean.Game_Mode{.Standard, .Catch, .Taiko, .Mania}

Beatmap :: struct {
	artist:     string,
	title:      string,
	creator:    string,
	version:    string, // difficulty name
	md5:        string,
	osu_file:   string,
	folder:     string,
	status:     Ranked_Status,
	mode:       osuclean.Game_Mode,
	beatmap_id: int,
	set_id:     int,
	stars:      [osuclean.Game_Mode]f32, // nomod star rating per mode (0 = not calculated)
	grades:     [osuclean.Game_Mode]Grade, // best local grade per mode
	unplayed:   bool, // song select's "unplayed" (osu! clears it after a play of some length)
	last_played: i64, // .NET ticks, 0 = never
	drain_time:  int, // seconds (song select's length)
	total_time:  int, // milliseconds
	unplayed_at: int, // offset of the unplayed byte in Database.data (for set_unplayed)
}

Database :: struct {
	version:  int,
	beatmaps: [dynamic]Beatmap,
	data:     []byte, // the strings point into this
}

Error :: enum {
	None,
	Open_Failed,
	Truncated,     // ran past the end: unknown format
	Unknown_Format,
}

// The player name in osu!.db's header (the account osu!stable is logged in
// with), read from its first bytes only. "" if there is none.
player_name :: proc(path: string, allocator := context.allocator) -> (name: string, ok: bool) {
	f, err := os.open(path)
	if err != nil {
		return "", false
	}
	defer os.close(f)
	buf: [512]byte
	n, _ := os.read(f, buf[:])
	r := Reader{data = buf[:n]}
	_ = read_i32(&r) // version
	_ = read_i32(&r) // folder count
	_ = read_u8(&r) // account unlocked
	_ = read_i64(&r) // unlock date
	s := read_string(&r)
	if r.failed {
		return "", false
	}
	return strings.clone(s, allocator), true
}

// Loads osu!.db. All strings point into `db.data`; free with `destroy`.
load :: proc(path: string, allocator := context.allocator) -> (db: Database, err: Error) {
	context.allocator = allocator
	data, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		return {}, .Open_Failed
	}
	return parse(data, allocator)
}

// Parses osu!.db's bytes; the database takes ownership of `data`.
parse :: proc(data: []byte, allocator := context.allocator) -> (db: Database, err: Error) {
	context.allocator = allocator
	db.data = data
	r := Reader{data = data}

	db.version = int(read_i32(&r))
	_ = read_i32(&r) // folder count
	_ = read_u8(&r) // account unlocked
	_ = read_i64(&r) // unlock date
	_ = read_string(&r) // player name
	count := int(read_i32(&r))
	if r.failed || count < 0 || count > len(data) / 32 {
		destroy(&db)
		return {}, .Unknown_Format
	}

	reserve(&db.beatmaps, count)
	for _ in 0 ..< count {
		bm := read_beatmap(&r, db.version)
		if r.failed {
			destroy(&db)
			return {}, .Truncated
		}
		append(&db.beatmaps, bm)
	}
	_ = read_i32(&r) // user permissions
	if r.failed || r.pos != len(data) {
		destroy(&db)
		return {}, .Unknown_Format
	}
	return db, .None
}

destroy :: proc(db: ^Database) {
	delete(db.beatmaps)
	delete(db.data)
	db^ = {}
}

// The mode osu! has computed star ratings for (stable only does it for the
// mode you play, including converts). Standard if there are none at all.
rated_mode :: proc(db: ^Database) -> osuclean.Game_Mode {
	counts: [osuclean.Game_Mode]int
	for &bm in db.beatmaps {
		for m in osuclean.Game_Mode {
			if bm.stars[m] > 0 {
				counts[m] += 1
			}
		}
	}
	best := osuclean.Game_Mode.Standard
	for n, m in counts {
		if n > counts[best] {
			best = m
		}
	}
	return best
}

// Star ratings of every difficulty in all modes, keyed by
// location_key(folder, osu_file). Unrated difficulties are left out.
star_table :: proc(db: ^Database, allocator := context.allocator) -> map[string]osuclean.Star_Ratings {
	m := make(map[string]osuclean.Star_Ratings, len(db.beatmaps), allocator)
	for &bm in db.beatmaps {
		if bm.stars != {} {
			m[location_key(bm.folder, bm.osu_file, allocator)] = bm.stars
		}
	}
	return m
}

// Beatmap ids by location ("<folder>\\<file.osu>", lowercase). Old .osu files
// carry no BeatmapID line, but osu! knows the id and keeps it in osu!.db.
id_table :: proc(db: ^Database, allocator := context.allocator) -> map[string]int {
	m := make(map[string]int, len(db.beatmaps), allocator)
	for &bm in db.beatmaps {
		if bm.beatmap_id > 0 {
			m[location_key(bm.folder, bm.osu_file, allocator)] = bm.beatmap_id
		}
	}
	return m
}

// Key for looking a difficulty up by its location: "<folder>\<file.osu>", lowercase.
location_key :: proc(folder, osu_file: string, allocator := context.allocator) -> string {
	return strings.to_lower(strings.concatenate({folder, "\\", osu_file}, context.temp_allocator), allocator)
}

@(private)
read_beatmap :: proc(r: ^Reader, version: int) -> (bm: Beatmap) {
	if version < 20191106 {
		_ = read_i32(r) // entry size
	}
	bm.artist = read_string(r)
	_ = read_string(r) // artist unicode
	bm.title = read_string(r)
	_ = read_string(r) // title unicode
	bm.creator = read_string(r)
	bm.version = read_string(r)
	_ = read_string(r) // audio file
	bm.md5 = read_string(r)
	bm.osu_file = read_string(r)
	bm.status = Ranked_Status(read_u8(r))
	skip(r, 2 + 2 + 2) // circles, sliders, spinners
	skip(r, 8) // last modification
	if version < 20140609 {
		skip(r, 4) // AR CS HP OD as bytes
	} else {
		skip(r, 16) // as floats
	}
	skip(r, 8) // slider velocity

	if version >= 20140609 {
		for mode in osuclean.Game_Mode {
			n := int(read_i32(r))
			for _ in 0 ..< n {
				// 0x08 <int mods> 0x0d <double> (0x0c <float> since 20250107)
				_ = read_u8(r)
				mods := read_i32(r)
				kind := read_u8(r)
				stars: f64
				switch kind {
				case 0x0c: stars = f64(read_f32(r))
				case 0x0d: stars = read_f64(r)
				case:
					r.failed = true
					return
				}
				if mods == 0 {
					bm.stars[mode] = f32(stars)
				}
				if r.failed {
					return
				}
			}
		}
	}

	bm.drain_time = int(read_i32(r))
	bm.total_time = int(read_i32(r))
	skip(r, 4) // preview time
	timing_points := int(read_i32(r))
	if timing_points < 0 {
		r.failed = true
		return
	}
	skip(r, timing_points * 17)
	bm.beatmap_id = int(read_i32(r))
	bm.set_id = int(read_i32(r))
	_ = read_i32(r) // thread id
	// The format docs say standard, taiko, catch, mania, but in version
	// 20261118 the catch grades are in the second byte (checked against
	// scores.db: 482 catch scores, 260 maps graded in byte 2, none elsewhere).
	for mode in GRADE_ORDER {
		g := read_u8(r)
		bm.grades[mode] = g <= 9 ? Grade(g) : .None
	}
	skip(r, 2) // local offset
	skip(r, 4) // stack leniency
	bm.mode = osuclean.Game_Mode(read_u8(r) & 3)
	_ = read_string(r) // source
	_ = read_string(r) // tags
	skip(r, 2) // online offset
	_ = read_string(r) // title font
	bm.unplayed_at = r.pos
	bm.unplayed = read_u8(r) != 0
	bm.last_played = read_i64(r)
	skip(r, 1) // osz2
	bm.folder = read_string(r)
	skip(r, 8) // last checked online
	skip(r, 5) // ignore sound/skin, disable storyboard/video, visual override
	if version < 20140609 {
		skip(r, 2)
	}
	skip(r, 4) // last modification (?)
	skip(r, 1) // mania scroll speed
	return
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
	b := r.data[r.pos:r.pos + n]
	r.pos += n
	return b
}

@(private)
skip :: proc(r: ^Reader, n: int) {
	_ = take(r, n)
}

@(private)
read_u8 :: proc(r: ^Reader) -> u8 {
	b := take(r, 1)
	return b == nil ? 0 : b[0]
}

@(private)
read_i32 :: proc(r: ^Reader) -> i32 {
	v, _ := endian.get_i32(take(r, 4), .Little)
	return v
}

@(private)
read_i64 :: proc(r: ^Reader) -> i64 {
	v, _ := endian.get_i64(take(r, 8), .Little)
	return v
}

@(private)
read_f32 :: proc(r: ^Reader) -> f32 {
	v, _ := endian.get_f32(take(r, 4), .Little)
	return v
}

@(private)
read_f64 :: proc(r: ^Reader) -> f64 {
	v, _ := endian.get_f64(take(r, 8), .Little)
	return v
}

// 0x00 = empty, 0x0b + ULEB128 length + UTF-8 bytes
@(private)
read_string :: proc(r: ^Reader) -> string {
	switch read_u8(r) {
	case 0x00:
		return ""
	case 0x0b:
		n, shift: int
		for {
			b := read_u8(r)
			n |= int(b & 0x7f) << uint(shift)
			if b & 0x80 == 0 || r.failed {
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

// osu!.db lives in the osu! folder, which is normally the parent of Songs.
// Only when nothing marks the folder as part of an osu!stable install is the
// default place (%LOCALAPPDATA%\osu!) tried.
find_database :: proc(songs_dir: string, allocator := context.allocator) -> (path: string, ok: bool) {
	parent := os.dir(songs_dir)
	candidate := strings.concatenate({parent, "\\osu!.db"}, allocator)
	if os.is_file(candidate) {
		return candidate, true
	}
	delete(candidate, allocator)
	// a known osu!stable install (also with the Songs folder moved elsewhere):
	// its osu!.db or none. Never another install's: after "let osu! rebuild"
	// this one has no osu!.db for a while, and a write must not go elsewhere.
	kind, install := osuclean.check_install(songs_dir, context.temp_allocator)
	#partial switch kind {
	case .Stable:
		if install == "" {
			return "", false
		}
		candidate = strings.concatenate({install, "\\osu!.db"}, allocator)
		if os.is_file(candidate) {
			return candidate, true
		}
		delete(candidate, allocator)
		return "", false
	case .Stable_Root: // the osu! folder itself was given
		candidate = strings.concatenate({songs_dir, "\\osu!.db"}, allocator)
		if os.is_file(candidate) {
			return candidate, true
		}
		delete(candidate, allocator)
		return "", false
	case .Lazer, .Missing:
		return "", false
	}
	// osu!'s other files next to Songs: this is the osu! folder, without osu!.db
	for name in ([]string{"scores.db", "collection.db"}) {
		if os.is_file(strings.concatenate({parent, "\\", name}, context.temp_allocator)) {
			return "", false
		}
	}
	// no sign of an install around the folder: the default place
	if local := os.get_env("LOCALAPPDATA", context.temp_allocator); local != "" {
		candidate = strings.concatenate({local, "\\osu!\\osu!.db"}, allocator)
		if os.is_file(candidate) {
			return candidate, true
		}
		delete(candidate, allocator)
	}
	return "", false
}
