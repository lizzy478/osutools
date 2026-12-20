package dbcheck

import "base:runtime"
import "core:crypto/legacy/md5"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import osudb "../osudb"
import web "../web"

// The full online check asks the mirror about every set osu!.db knows, which
// takes about an hour for 35k sets. What it learns is kept in a cache in the
// data folder, so a cancelled or crashed check goes on where it stopped and a
// later run only asks about sets that are new or changed here, and those
// whose answer may have changed out there: sets the mirror's copy was too
// old for, sets updated online since they were asked (a search by update
// date), and unranked sets whose answer is older than a week.

ONLINE_CACHE_FILE :: "online_check.json"
@(private = "file")
ONLINE_CACHE_VERSION :: 2
// mirror requests between two saves of the cache
@(private = "file")
SAVE_EVERY :: 200
// unranked sets may change any day: their answers are asked again after this
@(private = "file")
UNRANKED_DAYS :: 7
// pages of the search for sets updated online, at most (100 sets each)
@(private = "file")
CHANGED_PAGES :: 50

@(private = "file")
Cached_Set :: struct {
	id:       int,
	sig:      string, // the set's folders and checksums in osu!.db when it was asked
	state:    string, // Online_State by name
	files:    int,
	current:  int,
	ids_only: int,
	checked:  i64, // unix seconds
	outdated: []Online_File,
	unknown:  []Online_File,
}

@(private = "file")
Online_Cache :: struct {
	version: int,
	sets:    []Cached_Set,
}

Full_Info :: struct {
	db_error:    osudb.Error,
	sets:        int, // submitted sets in osu!.db
	from_cache:  int, // answered from the cache, not asked again
	asked:       int, // mirror requests made this time
	offline:     bool, // stopped: no connection
	limited:     bool, // stopped after `limit` requests (testing)
	save_failed: bool, // the cache could not be written
	oldest:      i64,  // unix seconds of the oldest answer from the cache (0 = none)
	again_mirror_old: int, // asked again: the mirror's copy was too old last time
	again_updated:    int, // asked again: updated online since the last answer
	again_unranked:   int, // asked again: unranked, answer older than UNRANKED_DAYS
	search_failed:    bool, // the search for sets updated online got no answer
}

// Asks the mirror about every submitted set in osu!.db, one at a time, and
// skips the sets the cache already has an answer for (same folders and
// checksums), unless `recheck`. Answers that may change on a second try
// (no connection, HTTP errors) are never kept. Read-only like check_online.
check_all_online :: proc(songs, db_path, cache_path: string, recheck: bool, limit := 0, cancel: ^bool = nil, progress: Online_Progress = nil, user: rawptr = nil) -> (r: Online_Report, info: Full_Info) {
	if vmem.arena_init_growing(&r.arena) != nil {
		info.db_error = .Open_Failed
		return
	}
	a := vmem.arena_allocator(&r.arena)
	r.sets.allocator = runtime.heap_allocator()

	scratch: vmem.Arena
	if vmem.arena_init_growing(&scratch) != nil {
		info.db_error = .Open_Failed
		return
	}
	defer vmem.arena_destroy(&scratch)
	context.allocator = vmem.arena_allocator(&scratch)

	db, err := osudb.load(db_path)
	if err != .None {
		info.db_error = err
		return
	}
	songs_dir, _ := strings.replace_all(songs, "/", "\\", a)

	// --- the sets, with their folders and checksums ---
	Group :: struct {
		folders:  [dynamic]string,
		md5s:     [dynamic]string,
		unranked: bool, // pending, WIP or graveyard in osu!.db
	}
	groups := make(map[int]^Group, 1 << 15)
	for bm in db.beatmaps {
		if bm.set_id <= 0 {
			continue // not submitted: nothing to ask
		}
		g := groups[bm.set_id]
		if g == nil {
			g = new(Group)
			groups[bm.set_id] = g
		}
		if !slice.contains(g.folders[:], bm.folder) {
			append(&g.folders, bm.folder)
		}
		append(&g.md5s, strings.to_lower(bm.md5))
		if bm.status == .Pending {
			g.unranked = true
		}
	}
	ids := make([dynamic]int, 0, len(groups))
	for id in groups {
		append(&ids, id)
	}
	slice.sort(ids[:])
	info.sets = len(ids)

	// --- what earlier runs found ---
	cached := make(map[int]Cached_Set, len(ids))
	if data, rerr := os.read_entire_file(cache_path, context.allocator); rerr == nil {
		c: Online_Cache
		if json.unmarshal(data, &c) == nil && c.version == ONLINE_CACHE_VERSION {
			for e in c.sets {
				cached[e.id] = e
			}
		}
	}

	// sets updated online since the oldest answer the cache would give
	updated: map[int]i64
	if !recheck {
		since: i64
		for id in ids {
			if e, ok := cached[id]; ok && (since == 0 || e.checked < since) {
				since = e.checked
			}
		}
		if since > 0 {
			if progress != nil {
				progress(user, 0, len(ids), -1)
			}
			found: bool
			updated, found = updated_since(since, cancel)
			info.search_failed = !found && !(cancel != nil && sync.atomic_load(cancel))
		}
	}
	now := time.to_unix_seconds(time.now())

	last_save := time.now()
	unsaved := 0
	failed_in_row := 0
	for id, i in ids {
		if cancel != nil && sync.atomic_load(cancel) {
			r.cancelled = true
			break
		}
		if limit > 0 && info.asked >= limit {
			info.limited = true
			break
		}
		g := groups[id]
		slice.sort(g.folders[:])
		slice.sort(g.md5s[:])
		sig := signature(g.folders[:], g.md5s[:])

		set := Online_Set{set_id = id, folders = make([]string, len(g.folders), a)}
		for f, j in g.folders {
			set.folders[j] = strings.clone(f, a)
		}
		set.outdated.allocator = runtime.heap_allocator()
		set.unknown.allocator = runtime.heap_allocator()

		if e, ok := cached[id]; ok && !recheck && e.sig == sig {
			state, sok := reflect.enum_from_name(Online_State, e.state)
			again := false
			switch {
			case !sok:
			case state == .Mirror_Old:
				// the mirror may have fetched the new version meanwhile
				info.again_mirror_old += 1
				again = true
			case updated[id] > e.checked:
				info.again_updated += 1
				again = true
			case g.unranked && now - e.checked > UNRANKED_DAYS * 24 * 3600:
				info.again_unranked += 1
				again = true
			}
			if sok && !again && keep(state) {
				if progress != nil && i % 100 == 0 {
					progress(user, i, len(ids), 0)
				}
				set.state, set.files, set.current, set.ids_only = state, e.files, e.current, e.ids_only
				for f in e.outdated {
					append(&set.outdated, Online_File{strings.clone(f.folder, a), strings.clone(f.file, a), f.id})
				}
				for f in e.unknown {
					append(&set.unknown, Online_File{strings.clone(f.folder, a), strings.clone(f.file, a), f.id})
				}
				if info.oldest == 0 || e.checked < info.oldest {
					info.oldest = e.checked
				}
				info.from_cache += 1
				r.counts[set.state] += 1
				append(&r.sets, set)
				continue
			}
		}

		if progress != nil {
			progress(user, i, len(ids), id)
		}
		check_set(&set, songs_dir, a)
		info.asked += 1
		r.counts[set.state] += 1
		append(&r.sets, set)
		free_all(context.temp_allocator)

		if unreachable(&set) {
			failed_in_row += 1
			if failed_in_row >= OFFLINE_AFTER {
				info.offline = true
				break
			}
		} else {
			failed_in_row = 0
		}
		if keep(set.state) {
			cached[id] = Cached_Set {
				id       = id,
				sig      = sig,
				state    = reflect.enum_string(set.state),
				files    = set.files,
				current  = set.current,
				ids_only = set.ids_only,
				checked  = time.to_unix_seconds(time.now()),
				outdated = set.outdated[:], // live until the report is destroyed
				unknown  = set.unknown[:],
			}
			unsaved += 1
		}
		if unsaved >= SAVE_EVERY || (unsaved > 0 && time.since(last_save) > 30 * time.Second) {
			if !save(cache_path, ids[:], cached) {
				info.save_failed = true
			}
			unsaved, last_save = 0, time.now()
		}
	}
	if unsaved > 0 && !save(cache_path, ids[:], cached) {
		info.save_failed = true
	}
	if progress != nil && !r.cancelled && !info.offline && !info.limited {
		progress(user, len(ids), len(ids), 0)
	}
	return

	// answers worth keeping: a failed request may work next time
	keep :: proc(s: Online_State) -> bool {
		#partial switch s {
		case .No_Connection, .Http_Error, .Unreadable:
			return false
		}
		return true
	}
}

// The ranked, approved, loved and qualified sets the mirror has seen updated
// online since `since` (unix seconds): set id -> last update. Pending, WIP
// and graveyard sets are left out: hundreds of them change every day, a
// local one is asked again after UNRANKED_DAYS instead. The mirror filters
// by day only, so the search starts a day early and the exact times are
// compared by the caller.
@(private = "file")
updated_since :: proc(since: i64, cancel: ^bool) -> (updated: map[int]i64, ok: bool) {
	updated = make(map[int]i64)
	y, m, d := time.date(time.unix(since - 24 * 3600, 0))
	Page :: struct {
		beatmapsets: []struct {
			id:           int,
			last_updated: string,
		},
	}
	for page in 1 ..= CHANGED_PAGES {
		if cancel != nil && sync.atomic_load(cancel) {
			return
		}
		url := fmt.tprintf("%s/api/beatmapsets/search?q=updated%%3E%%3D%04d-%02d-%02d&sort=updated&order=asc&status=ranked%%2Capproved%%2Cloved%%2Cqualified&page=%d", MIRROR, y, int(m), d, page)
		resp, rok := web.request(.Get, url, allocator = context.temp_allocator)
		if !rok || resp.status != 200 {
			return
		}
		p: Page
		if json.unmarshal(resp.body, &p, allocator = context.temp_allocator) != nil {
			return
		}
		for s in p.beatmapsets {
			if t, n := time.iso8601_to_time_utc(s.last_updated); n > 0 {
				updated[s.id] = time.to_unix_seconds(t)
			}
		}
		short := len(p.beatmapsets) < 100
		free_all(context.temp_allocator)
		if short {
			break
		}
	}
	return updated, true
}

// MD5 over the set's folders and checksums (both sorted): changes when a
// difficulty is added, removed or changed, or the set moves.
@(private = "file")
signature :: proc(folders, md5s: []string) -> string {
	ctx: md5.Context
	md5.init(&ctx)
	for f in folders {
		md5.update(&ctx, transmute([]u8)strings.to_lower(f, context.temp_allocator))
		md5.update(&ctx, {0})
	}
	for m in md5s {
		md5.update(&ctx, transmute([]u8)m)
		md5.update(&ctx, {1})
	}
	digest: [16]u8
	md5.final(&ctx, digest[:])
	return string(hex.encode(digest[:]))
}

// Keeps only the sets that are still in osu!.db. Written to <path>.tmp and
// renamed, so a crash never leaves a broken cache.
@(private = "file")
save :: proc(path: string, ids: []int, cached: map[int]Cached_Set) -> bool {
	list := make([dynamic]Cached_Set, 0, len(cached), context.temp_allocator)
	for id in ids {
		if e, ok := cached[id]; ok {
			append(&list, e)
		}
	}
	data, err := json.marshal(Online_Cache{ONLINE_CACHE_VERSION, list[:]}, {}, context.temp_allocator)
	if err != nil {
		return false
	}
	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, data) != nil {
		return false
	}
	_ = os.remove(path)
	ok := os.rename(tmp, path) == nil
	free_all(context.temp_allocator)
	return ok
}
