package dbcheck

import "base:runtime"
import "core:crypto/legacy/md5"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:time"

import osuclean "../osuclean"
import web "../web"

MIRROR :: "https://mirror.nekoha.moe"

Online_State :: enum {
	Current,       // every local file is a version the mirror has
	Outdated,      // at least one file is an older version of an online difficulty
	Mirror_Old,    // outdated, but the mirror's own .osz is older than the last update
	Ids_Only,      // nothing else outdated, but files that differ only by the BeatmapID / BeatmapSetID lines osu! added to old maps online (same gameplay)
	Unknown_Files, // nothing outdated, but files the online set does not have (removed or renamed difficulties, own edits)
	Not_On_Mirror,
	No_Files,      // its folders are gone or hold no .osu files: nothing to compare
	No_Connection,
	Http_Error,
	Unreadable,
}

Online_File :: struct {
	folder: string,
	file:   string,
	id:     int, // the online difficulty it is an old version of (Outdated only)
}

Online_Set :: struct {
	set_id:   int,
	state:    Online_State,
	http:     int,      // status code for Http_Error
	files:    int,      // local .osu files checked
	current:  int,
	ids_only: int,      // files that are old only by the id lines added online
	outdated: [dynamic]Online_File, // old versions of an online difficulty
	unknown:  [dynamic]Online_File, // not in the online set at all
	folders:  []string,
}

Online_Report :: struct {
	arena:     vmem.Arena, // strings and folder lists
	sets:      [dynamic]Online_Set,
	counts:    [Online_State]int,
	cancelled: bool,
	offline:   bool, // stopped: the mirror was unreachable OFFLINE_AFTER times in a row
}

// this many unreachable answers in a row: the mirror (or the network) is
// gone, stop instead of asking for every remaining set
OFFLINE_AFTER :: 5

// No connection, or a server error of the mirror or the proxy in front of it.
unreachable :: proc(set: ^Online_Set) -> bool {
	return set.state == .No_Connection || (set.state == .Http_Error && set.http >= 500)
}

// Called before each mirror request.
Online_Progress :: #type proc(user: rawptr, done, total, set_id: int)

online_destroy :: proc(r: ^Online_Report) {
	for set in r.sets {
		delete(set.outdated)
		delete(set.unknown)
	}
	delete(r.sets)
	vmem.arena_destroy(&r.arena)
	r^ = {}
}

// Asks the mirror for each candidate set, one request at a time (the mirror
// asks not to be hammered), and compares the local .osu files with the
// difficulties it lists: a file whose checksum the set does not have, but
// whose beatmap id or difficulty name it does, is an old version.
// Read-only: nothing is downloaded or changed here.
check_online :: proc(songs: string, candidates: []Candidate, cancel: ^bool = nil, progress: Online_Progress = nil, user: rawptr = nil) -> (r: Online_Report) {
	if vmem.arena_init_growing(&r.arena) != nil {
		return
	}
	a := vmem.arena_allocator(&r.arena)
	// the lists on the heap: the arena's allocator would point at this frame's copy of r
	r.sets.allocator = runtime.heap_allocator()
	songs_dir, _ := strings.replace_all(songs, "/", "\\", a) // not temp: freed after every set

	failed_in_row := 0
	for c, i in candidates {
		if cancel != nil && sync.atomic_load(cancel) {
			r.cancelled = true
			return
		}
		if progress != nil {
			progress(user, i, len(candidates), c.set_id)
		}
		set := Online_Set{set_id = c.set_id, folders = make([]string, len(c.folders), a)}
		for f, j in c.folders {
			set.folders[j] = strings.clone(f, a)
		}
		set.outdated.allocator = runtime.heap_allocator()
		set.unknown.allocator = runtime.heap_allocator()
		check_set(&set, songs_dir, a)
		r.counts[set.state] += 1
		append(&r.sets, set)
		free_all(context.temp_allocator)
		failed_in_row = unreachable(&r.sets[len(r.sets) - 1]) ? failed_in_row + 1 : 0
		if failed_in_row >= OFFLINE_AFTER {
			r.offline = true
			return
		}
	}
	if progress != nil {
		progress(user, len(candidates), len(candidates), 0)
	}
	return
}

@(private)
Mirror_Set :: struct {
	last_updated: string,
	beatmaps:     []struct {
		id:           int,
		checksum:     string,
		version:      string,
		last_updated: string,
	},
	mirror:       struct {
		downloaded:              bool,
		downloaded_last_updated: string,
	},
}

@(private)
check_set :: proc(set: ^Online_Set, songs_dir: string, a: runtime.Allocator) {
	resp, ok := web.request(.Get, fmt.tprintf("%s/api/beatmapsets/%d", MIRROR, set.set_id), allocator = context.temp_allocator)
	switch {
	case !ok:
		set.state = .No_Connection
		return
	case resp.status == 404:
		set.state = .Not_On_Mirror
		return
	case resp.status != 200:
		set.state = .Http_Error
		set.http = resp.status
		return
	}
	m: Mirror_Set
	if json.unmarshal(resp.body, &m, allocator = context.temp_allocator) != nil || len(m.beatmaps) == 0 {
		set.state = .Unreadable
		return
	}

	for folder in set.folders {
		entries, list_ok := osuclean.list_dir(strings.concatenate({songs_dir, "\\", folder}, context.temp_allocator), context.temp_allocator)
		if !list_ok {
			continue
		}
		for e in entries {
			if e.is_dir || !strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".osu") {
				continue
			}
			info, read_ok := read_osu(strings.concatenate({songs_dir, "\\", folder, "\\", e.name}, context.temp_allocator))
			if !read_ok {
				continue
			}
			set.files += 1
			match := -1 // the online difficulty this file is a version of
			current := false
			for b, j in m.beatmaps {
				if strings.equal_fold(b.checksum, info.md5) {
					current = true
					break
				}
				if info.has_id && info.id > 0 {
					if b.id == info.id {
						match = j
					}
				} else if match < 0 && info.version != "" && b.version == info.version {
					match = j
				}
			}
			switch {
			case current:
				set.current += 1
			case match >= 0 && !info.has_id && strings.equal_fold(ids_added_md5(info.data, m.beatmaps[match].id, set.set_id), m.beatmaps[match].checksum):
				set.ids_only += 1
			case match >= 0:
				append(&set.outdated, Online_File{strings.clone(folder, a), strings.clone(e.name, a), m.beatmaps[match].id})
			case:
				append(&set.unknown, Online_File{strings.clone(folder, a), strings.clone(e.name, a), 0})
			}
		}
	}

	switch {
	case set.files == 0:
		set.state = .No_Files
	case len(set.outdated) > 0:
		// a fresh download only helps if the mirror's copy has the update.
		// A difficulty can be updated long after its set says (seen on
		// 1684158 and 744883: the mirror's .osz still had the old files).
		// Difficulty dates are a few seconds later than the set's on every
		// upload, so only a day or more counts.
		stale := false
		if m.mirror.downloaded {
			stored, n := time.rfc3339_to_time_utc(m.mirror.downloaded_last_updated)
			for b in m.beatmaps {
				d, dn := time.rfc3339_to_time_utc(b.last_updated)
				if n > 0 && dn > 0 && time.diff(stored, d) > 24 * time.Hour {
					stale = true
				}
			}
		}
		set.state = stale ? .Mirror_Old : .Outdated
	case len(set.unknown) > 0:
		set.state = .Unknown_Files
	case set.ids_only > 0:
		set.state = .Ids_Only
	case:
		set.state = .Current
	}
}

// osu! added BeatmapID and BeatmapSetID lines to old ranked maps that lacked
// them (difficulties updated 2024, e.g. set 30), saving the file again
// without a byte order mark and with LF line ends. The mirror's .osz still
// has the old files. This is the checksum the local file would have after
// that change: when it matches the online one, nothing else changed.
@(private)
ids_added_md5 :: proc(data: []u8, beatmap_id, set_id: int) -> string {
	text := string(data)
	text = strings.trim_prefix(text, "\uFEFF")
	text, _ = strings.replace_all(text, "\r\n", "\n", context.temp_allocator)
	lines := strings.split(text, "\n", context.temp_allocator)
	at := -1
	for l, i in lines {
		if strings.trim_space(l) == "[Metadata]" {
			at = i + 1
			break
		}
	}
	if at < 0 {
		return ""
	}
	for at < len(lines) && strings.trim_space(lines[at]) != "" && !strings.has_prefix(lines[at], "[") {
		at += 1
	}
	ids := [2]string{fmt.tprintf("BeatmapID:%d", beatmap_id), fmt.tprintf("BeatmapSetID:%d", set_id)}
	out := make([dynamic]string, 0, len(lines) + 2, context.temp_allocator)
	append(&out, ..lines[:at])
	append(&out, ..ids[:])
	append(&out, ..lines[at:])
	joined := strings.join(out[:], "\n", context.temp_allocator)

	digest: [16]u8
	ctx: md5.Context
	md5.init(&ctx)
	md5.update(&ctx, transmute([]u8)joined)
	md5.final(&ctx, digest[:])
	return string(hex.encode(digest[:], context.temp_allocator))
}
