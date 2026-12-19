// Finds pending / WIP / graveyard difficulties that may be deleted.
// osu!.db only suggests candidates: its status can be outdated (a map ranked
// since then still says "pending" until osu! refreshes it). Every candidate
// is confirmed at the mirror first, one difficulty at a time: its beatmap id
// must be in the set the mirror knows, the file's checksum must match the
// mirror's, and that difficulty's own status there must be graveyard, wip or
// pending (a loved or ranked set can hold graveyard difficulties added later).
// Anything the mirror does not confirm is kept. Unsubmitted maps (often the
// player's own editor work) and maps with an unknown status are never
// candidates.
package unranked

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import osudb "../osudb"
import web "../web"

MIRROR :: "https://mirror.nekoha.moe"

Why_Kept :: enum {
	Other_Status,     // the mirror says something else, e.g. "ranked": osu!.db is outdated
	Changed,          // the local file is not the version the mirror has
	Not_In_Set,       // the mirror's set has no difficulty with this id
	No_Connection,
	Not_On_Mirror,
	Http_Error,
	Unreadable,
}

Kept :: struct {
	set_id:     int,
	beatmap_id: int,    // 0 when the whole set could not be checked
	why:        Why_Kept,
	status:     string, // mirror status for Other_Status, HTTP code for Http_Error
}

Result :: struct {
	doomed:     map[string]bool, // location keys ("<folder>\<file.osu>", lowercase) to delete
	confirmed:  int,             // difficulties the mirror confirmed as pending / WIP / graveyard
	kept:       [dynamic]Kept,   // candidates the mirror did not confirm
	candidates: int,             // pending difficulties in osu!.db
	sets:       int,             // sets they belong to (one mirror request each)
	asked:      int,             // sets asked before stopping (all of them unless cancelled / offline)
	cancelled:  bool,
	offline:    bool,            // stopped: the mirror was unreachable OFFLINE_AFTER times in a row
}

// this many unreachable answers in a row: stop instead of asking for every
// remaining set (their difficulties all stay)
OFFLINE_AFTER :: 5

// Called before each mirror request.
Progress_Proc :: #type proc(user: rawptr, done, total, set_id: int)

destroy :: proc(r: ^Result) {
	for k in r.doomed {
		delete(k)
	}
	delete(r.doomed)
	for k in r.kept {
		delete(k.status)
	}
	delete(r.kept)
}

@(private)
Candidate :: struct {
	beatmap_id: int,
	md5:        string,
	key:        string,
}

@(private)
Mirror_Map :: struct {
	id:       int,
	status:   string,
	checksum: string,
}

find :: proc(db: ^osudb.Database, cancel: ^bool = nil, progress: Progress_Proc = nil, user: rawptr = nil) -> (r: Result) {
	// candidates: difficulties osu!.db marks as pending (also WIP and graveyard)
	by_set := make(map[int][dynamic]Candidate, context.temp_allocator)
	for &bm in db.beatmaps {
		if bm.status != .Pending || bm.set_id <= 0 {
			continue
		}
		list, found := &by_set[bm.set_id]
		if !found {
			by_set[bm.set_id] = make([dynamic]Candidate, context.temp_allocator)
			list = &by_set[bm.set_id]
		}
		append(list, Candidate{bm.beatmap_id, bm.md5, osudb.location_key(bm.folder, bm.osu_file, context.temp_allocator)})
		r.candidates += 1
	}
	ids, _ := slice.map_keys(by_set, context.temp_allocator)
	slice.sort(ids)
	r.sets = len(ids)

	// one request per set, one at a time, as the mirror asks
	failed_in_row := 0
	for id, i in ids {
		if cancel != nil && sync.atomic_load(cancel) {
			r.cancelled = true
			return
		}
		if progress != nil {
			progress(user, i, len(ids), id)
		}
		maps, why, status, ok := set_maps(id)
		r.asked += 1
		failed_in_row = !ok && why == .No_Connection ? failed_in_row + 1 : 0
		if failed_in_row >= OFFLINE_AFTER {
			r.offline = true
			return
		}
		if !ok {
			append(&r.kept, Kept{set_id = id, why = why, status = fmt.aprint(status)})
			continue
		}
		check: for c in by_set[id] {
			for m in maps {
				if m.id != c.beatmap_id || c.beatmap_id <= 0 {
					continue
				}
				switch {
				case !strings.equal_fold(m.checksum, c.md5):
					append(&r.kept, Kept{set_id = id, beatmap_id = c.beatmap_id, why = .Changed})
				case m.status == "graveyard" || m.status == "wip" || m.status == "pending":
					r.confirmed += 1
					r.doomed[strings.clone(c.key)] = true
				case:
					append(&r.kept, Kept{set_id = id, beatmap_id = c.beatmap_id, why = .Other_Status, status = strings.clone(m.status)})
				}
				continue check
			}
			append(&r.kept, Kept{set_id = id, beatmap_id = c.beatmap_id, why = .Not_In_Set})
		}
	}
	return
}

// The difficulties of a set at the mirror; ok = false with the reason they are unknown.
@(private)
set_maps :: proc(set_id: int) -> (maps: []Mirror_Map, why: Why_Kept, status: string, ok: bool) {
	resp, req_ok := web.request(.Get, fmt.tprintf("%s/api/beatmapsets/%d", MIRROR, set_id), allocator = context.temp_allocator)
	if !req_ok || resp.status >= 500 { // no connection, or the mirror itself failing
		return nil, .No_Connection, "", false
	}
	if resp.status == 404 {
		return nil, .Not_On_Mirror, "", false
	}
	if resp.status != 200 {
		return nil, .Http_Error, fmt.tprintf("%d", resp.status), false
	}
	Set :: struct {
		beatmaps: []Mirror_Map,
	}
	set: Set
	if json.unmarshal(resp.body, &set, allocator = context.temp_allocator) != nil || len(set.beatmaps) == 0 {
		return nil, .Unreadable, "", false
	}
	return set.beatmaps, .Other_Status, "", true
}
