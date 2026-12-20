// Finds the beatmaps a player holds certain grades on, through the osu! API,
// and works out which of their sets are missing locally.
//
// Without osu!supporter there is no "search by rank" filter, so this asks the
// API for every played beatmap one by one (per mode). Results are cached in a
// JSON file so a scan can be interrupted and later runs only check new ones.
package grades

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import osuapi "../osuapi"
import osuclean "../osuclean"
import osudb "../osudb"

Rank :: enum {
	XH, // silver SS
	X,  // SS
	SH, // silver S
	S,
	A,
	B,
	C,
	D,
}
Ranks :: bit_set[Rank]

Played :: struct {
	beatmap_id: int,
	set_id:     int,
	mode:       string, // the beatmap's own mode (API name)
	status:     string,
	stars:      f32,
	artist:     string,
	title:      string,
	version:    string,
	plays:      int, // the player's play count on this beatmap
}

Checked :: struct {
	beatmap_id: int,
	mode:       string, // API mode the score was looked up in
	rank:       string, // grade of the best score the website counts (highest standardised score); "" = no score in that mode
	classic_rank: string `json:"classic_rank,omitempty"`, // grade osu!stable shows (highest classic score); "-" = no classic score, "" = not looked up yet
	accuracy:   f64,
	checked_at: string,
	plays:      int, // play count when checked; a higher count later means "played again, check again" (0 = unknown)
	// every score of the player on this map in this mode; `detail` = looked up
	// since scores are kept (older entries are looked up again by the next scan)
	scores:     []Score_Info `json:"scores,omitempty"`,
	detail:     bool `json:"detail,omitempty"`,
}

// One score, as much as the lists and the score view need.
Score_Info :: struct {
	id:       i64,
	rank:     string, // XH X SH S A B C D
	accuracy: f64,
	score:    i64,    // standardised
	classic:  i64,    // classic (osu!stable) score; 0 = set in lazer
	mods:     string `json:"mods,omitempty"`, // "HD,HR"; CL (stable scores) left out
	combo:    int,
	fc:       bool `json:"fc,omitempty"`, // full combo (stable's "perfect" for stable scores)
	misses:   int `json:"misses,omitempty"`,
	pp:       f32 `json:"pp,omitempty"`,
	date:     string, // ended_at, UTC (2026-11-09T13:05:24Z)
}

score_info :: proc(sc: osuapi.Score, allocator := context.allocator) -> Score_Info {
	mods := make([dynamic]string, context.temp_allocator)
	for m in sc.mods {
		if m.acronym != "CL" {
			append(&mods, m.acronym)
		}
	}
	return Score_Info {
		id       = sc.id,
		rank     = strings.clone(sc.rank, allocator),
		accuracy = sc.accuracy,
		score    = sc.total_score,
		classic  = sc.legacy_total_score,
		mods     = strings.join(mods[:], ",", allocator),
		combo    = sc.max_combo,
		fc       = sc.legacy_total_score > 0 ? sc.legacy_perfect : sc.is_perfect_combo,
		misses   = sc.statistics.miss,
		pp       = f32(sc.pp),
		date     = strings.clone(sc.ended_at, allocator),
	}
}

Cache :: struct {
	user_id:   int,
	username:  string,
	played:    [dynamic]Played,
	checked:   [dynamic]Checked,
	drift:     [dynamic]Drift_Snapshot, // one per scanned mode and finished scan, oldest first
	rechecked: [dynamic]int `json:"-"`, // beatmaps the last scan looked up (not saved)
}

// The grade counters an osu! profile shows (the API's statistics.grade_counts).
Grade_Counts :: struct {
	ssh: int,
	ss:  int,
	sh:  int,
	s:   int,
	a:   int,
}

// Profile counters next to a count of the cached best scores, taken
// right after a finished scan. They should be equal; a difference that appears
// between two snapshots arose on one of the maps played in between.
Drift_Snapshot :: struct {
	at:        string, // UTC, "2026-12-13 00:20"
	mode:      string, // API mode
	profile:   Grade_Counts,
	recount:   Grade_Counts,
	checked:   int,          // beatmaps looked up by this scan
	rechecked: [dynamic]int, // their ids (left empty when there were more than MAX_RECHECKED)
	partial:   bool,         // converts were left out, so the recount can't match (taiko, catch, mania)
}

MAX_RECHECKED :: 500

// Which scores to look at: modes, and whether converts of osu!standard maps
// count for the other modes.
Mode_Filter :: struct {
	modes:    osuclean.Game_Modes,
	converts: bool,
}

Phase :: enum {
	Played_List, // done = beatmaps fetched so far, total unknown (0)
	Scores,      // done / total lookups
}

Progress_Proc :: #type proc(user: rawptr, phase: Phase, done, total: int)

Scan_Options :: struct {
	filter:  Mode_Filter,
	full:    bool, // check every played beatmap again, not only new and replayed ones
	limit:   int,  // at most this many lookups (0 = all), for testing
	again:   map[string]bool, // lookup_key()s to ask again even without new plays (see stale_empty)
}

api_mode_name :: proc(m: osuclean.Game_Mode) -> string {
	switch m {
	case .Standard: return "osu"
	case .Taiko:    return "taiko"
	case .Catch:    return "fruits"
	case .Mania:    return "mania"
	}
	return "osu"
}

parse_rank :: proc(s: string) -> (r: Rank, ok: bool) {
	switch s {
	case "XH": return .XH, true
	case "X":  return .X, true
	case "SH": return .SH, true
	case "S":  return .S, true
	case "A":  return .A, true
	case "B":  return .B, true
	case "C":  return .C, true
	case "D":  return .D, true
	}
	return
}

cache_path :: proc(dir: string, user_id: int, allocator := context.allocator) -> string {
	return fmt.aprintf("%s\\grades_%d.json", dir, user_id, allocator = allocator)
}

load_cache :: proc(path: string, allocator := context.allocator) -> (cache: Cache, ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return
	}
	if json.unmarshal(data, &cache, allocator = allocator) != nil {
		return {}, false
	}
	return cache, true
}

// Writes to <path>.tmp and renames, so a crash never leaves a broken cache.
save_cache :: proc(path: string, cache: ^Cache) -> bool {
	data, err := json.marshal(cache^, {}, context.temp_allocator)
	if err != nil {
		return false
	}
	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, data) != nil {
		return false
	}
	_ = os.remove(path)
	return os.rename(tmp, path) == nil
}

// Modes from `filter` the user has ever played (profile play count > 0).
// Saves the score lookups for modes that can't have any.
played_modes :: proc(client: ^osuapi.Client, user_id: int, filter: Mode_Filter) -> (modes: osuclean.Game_Modes, err: osuapi.Error) {
	for m in filter.modes {
		u := osuapi.get_user(client, fmt.tprintf("%d", user_id), api_mode_name(m), context.temp_allocator) or_return
		if u.statistics.play_count > 0 {
			modes += {m}
		}
	}
	return modes, .None
}

// The API modes a played beatmap should be looked up in: maps with a
// leaderboard, in their own mode, and as converts if asked for.
lookup_modes :: proc(p: Played, filter: Mode_Filter) -> (modes: osuclean.Game_Modes) {
	switch p.status {
	case "ranked", "approved", "qualified", "loved":
	case:
		return
	}
	for m in filter.modes {
		name := api_mode_name(m)
		if p.mode == name || (filter.converts && p.mode == "osu") {
			modes += {m}
		}
	}
	return
}

@(private)
Lookup :: struct {
	beatmap_id: int,
	mode:       osuclean.Game_Mode,
	plays:      int,
}

@(private)
lookup_key :: proc(beatmap_id: int, mode: string) -> string {
	return fmt.tprintf("%d:%s", beatmap_id, mode)
}

// Refreshes the played list and looks up every (beatmap, mode) pair not in
// the cache yet. Saves the cache regularly; on cancel the progress so far is
// kept. `cache_file` must not live in the temp allocator.
scan :: proc(
	client: ^osuapi.Client,
	cache: ^Cache,
	cache_file: string,
	opts: Scan_Options,
	progress: Progress_Proc = nil,
	user: rawptr = nil,
) -> osuapi.Error {
	if progress != nil {
		progress(user, .Played_List, 0, 0)
	}

	// 1. every beatmap the player has played
	fresh: [dynamic]Played
	for offset := 0; ; offset += 100 {
		page, err := osuapi.most_played(client, cache.user_id, offset, 100, context.temp_allocator)
		if err != .None {
			delete_played(&fresh)
			return err
		}
		for p in page {
			append(&fresh, Played {
				beatmap_id = p.beatmap_id,
				set_id     = p.beatmap.beatmapset_id,
				mode       = strings.clone(p.beatmap.mode),
				status     = strings.clone(p.beatmap.status),
				stars      = p.beatmap.difficulty_rating,
				artist     = strings.clone(p.beatmapset.artist),
				title      = strings.clone(p.beatmapset.title),
				version    = strings.clone(p.beatmap.version),
				plays      = p.count,
			})
		}
		free_all(context.temp_allocator)
		if progress != nil {
			progress(user, .Played_List, len(fresh), 0)
		}
		if len(page) < 100 {
			break
		}
	}
	delete_played(&cache.played)
	cache.played = fresh

	// 2. lookups not done yet
	index := make(map[string]int, len(cache.checked))
	defer {
		for k in index {
			delete(k)
		}
		delete(index)
	}
	for c, i in cache.checked {
		index[strings.clone(lookup_key(c.beatmap_id, c.mode))] = i
	}
	free_all(context.temp_allocator)

	todo: [dynamic]Lookup
	defer delete(todo)
	collect: for p in cache.played {
		for m in lookup_modes(p, opts.filter) {
			if i, seen := index[lookup_key(p.beatmap_id, api_mode_name(m))]; seen && !opts.full && cache.checked[i].detail {
				c := &cache.checked[i]
				if c.plays == 0 {
					// checked before play counts were stored: take today's count as the baseline
					c.plays = p.plays
				}
				if p.plays <= c.plays && !(lookup_key(p.beatmap_id, api_mode_name(m)) in opts.again) {
					continue // not played since the last check
				}
			}
			append(&todo, Lookup{p.beatmap_id, m, p.plays})
			if opts.limit > 0 && len(todo) >= opts.limit {
				break collect
			}
		}
	}
	free_all(context.temp_allocator)
	clear(&cache.rechecked)
	for l in todo {
		append(&cache.rechecked, l.beatmap_id)
	}

	// find out now, not after hours of lookups, if the results can't be kept
	if !save_cache(cache_file, cache) {
		return .Cannot_Save
	}
	if progress != nil {
		progress(user, .Scores, 0, len(todo))
	}
	since_save := 0
	for l, n in todo {
		mode := api_mode_name(l.mode)
		scores, err := osuapi.user_beatmap_scores(client, l.beatmap_id, cache.user_id, mode, context.temp_allocator)
		if err != .None {
			if !save_cache(cache_file, cache) {
				return .Cannot_Save
			}
			return err
		}
		entry := Checked {
			beatmap_id = l.beatmap_id,
			mode       = strings.clone(mode),
			checked_at = strings.clone(time_string()),
			plays      = l.plays,
			detail     = true,
		}
		if len(scores) > 0 {
			entry.scores = make([]Score_Info, len(scores))
			for sc, k in scores {
				entry.scores[k] = score_info(sc)
			}
		}
		if web, classic, found := best_scores(scores); found {
			entry.rank = strings.clone(web.rank)
			entry.accuracy = web.accuracy
			entry.classic_rank = strings.clone(classic.legacy_total_score > 0 ? classic.rank : "-")
		}
		key := lookup_key(l.beatmap_id, mode)
		if i, seen := index[key]; seen {
			delete_checked(cache.checked[i])
			cache.checked[i] = entry
		} else {
			index[strings.clone(key)] = len(cache.checked)
			append(&cache.checked, entry)
		}
		free_all(context.temp_allocator)

		since_save += 1
		if since_save >= 25 {
			if !save_cache(cache_file, cache) {
				return .Cannot_Save // stop early: hours of lookups would be lost
			}
			since_save = 0
		}
		if progress != nil {
			progress(user, .Scores, n + 1, len(todo))
		}
	}
	if !save_cache(cache_file, cache) {
		return .Cannot_Save
	}
	return .None
}

// Lookups a scan with this filter would still have to do.
count_pending :: proc(cache: ^Cache, filter: Mode_Filter) -> int {
	plays_at_check := make(map[string]int, len(cache.checked), context.temp_allocator)
	for c in cache.checked {
		plays_at_check[lookup_key(c.beatmap_id, c.mode)] = c.detail ? c.plays : -1 // -1: scores not kept yet
	}
	n := 0
	for p in cache.played {
		for m in lookup_modes(p, filter) {
			at, done := plays_at_check[lookup_key(p.beatmap_id, api_mode_name(m))]
			if !done || at < 0 || (at > 0 && p.plays > at) {
				n += 1
			}
		}
	}
	return n
}

Missing_Set :: struct {
	set_id: int,
	artist: string,
	title:  string,
	ranks:  Ranks,              // matching ranks on its difficulties
	modes:  osuclean.Game_Modes, // modes those scores were set in
	incomplete: bool,            // the set is in Songs, but difficulties with these grades are not
}

Selection :: struct {
	missing:       [dynamic]Missing_Set, // matching sets not in the Songs folder
	matching_maps: int,                  // (beatmap, mode) scores with a selected rank
	matching_sets: int,
	already_local: int,                  // matching sets that are already there (complete)
	incomplete:    int,                  // matching sets that are there, but lack graded difficulties
	unchecked:     int,                  // lookups the scan hasn't done yet
	stable_unknown: int,                 // with `stable`: scores whose osu!stable grade isn't stored yet
}

// Ranks of a lookup that count for `wanted`: the grade the website counts and,
// with `stable`, also the grade osu!stable shows (they differ on split maps).
matched_ranks :: proc(c: Checked, wanted: Ranks, stable: bool) -> (r: Ranks) {
	if web, ok := parse_rank(c.rank); ok && web in wanted {
		r += {web}
	}
	if stable {
		if classic, ok := parse_rank(c.classic_rank); ok && classic in wanted {
			r += {classic}
		}
	}
	return
}

// Sets with at least one score whose rank is in `wanted`, in a mode of
// `filter`, that aren't present locally. Strings point into the cache.
// With local_maps (beatmap ids osu!.db knows), a set that is there but lacks a
// difficulty with a wanted grade (deleted by a clean, say) counts as missing
// too, marked incomplete. With `stable`, the grade osu!stable shows counts too.
select_missing :: proc(
	cache: ^Cache,
	wanted: Ranks,
	filter: Mode_Filter,
	local_sets: ^map[int]bool,
	local_maps: ^map[int]bool = nil,
	stable := false,
	allocator := context.allocator,
) -> (sel: Selection) {
	sel.missing.allocator = allocator
	by_id := make(map[int]^Played, len(cache.played), context.temp_allocator)
	for &p in cache.played {
		by_id[p.beatmap_id] = &p
	}
	sets := make(map[int]int, 256, context.temp_allocator) // set id -> index in missing, -1 = local

	for c in cache.checked {
		if c.rank == "" {
			continue // no score in this mode
		}
		p := by_id[c.beatmap_id]
		if p == nil || p.set_id == 0 {
			continue
		}
		mode, mode_ok := mode_from_api(c.mode)
		if !mode_ok || !(mode in lookup_modes(p^, filter)) {
			continue
		}
		if stable && c.classic_rank == "" {
			sel.stable_unknown += 1
		}
		r := matched_ranks(c, wanted, stable)
		if r == {} {
			continue
		}
		sel.matching_maps += 1
		local := p.set_id in local_sets
		lacking := local && local_maps != nil && !(c.beatmap_id in local_maps)
		if i, seen := sets[p.set_id]; seen {
			switch {
			case i < 0 && lacking:
				// seen as complete so far, but this difficulty is gone
				sel.already_local -= 1
				sel.incomplete += 1
				sets[p.set_id] = len(sel.missing)
				append(&sel.missing, Missing_Set{set_id = p.set_id, artist = p.artist, title = p.title, ranks = r, modes = {mode}, incomplete = true})
			case i >= 0 && (!sel.missing[i].incomplete || lacking):
				sel.missing[i].ranks += r
				sel.missing[i].modes += {mode}
			}
			continue
		}
		sel.matching_sets += 1
		if local && !lacking {
			sets[p.set_id] = -1
			sel.already_local += 1
			continue
		}
		if lacking {
			sel.incomplete += 1
		}
		sets[p.set_id] = len(sel.missing)
		append(&sel.missing, Missing_Set{set_id = p.set_id, artist = p.artist, title = p.title, ranks = r, modes = {mode}, incomplete = lacking})
	}
	sel.unchecked = count_pending(cache, filter)
	slice.sort_by(sel.missing[:], proc(a, b: Missing_Set) -> bool {return a.set_id < b.set_id})
	return
}

mode_from_api :: proc(name: string) -> (m: osuclean.Game_Mode, ok: bool) {
	switch name {
	case "osu":    return .Standard, true
	case "taiko":  return .Taiko, true
	case "fruits": return .Catch, true
	case "mania":  return .Mania, true
	}
	return
}

// Set ids present locally: from osu!.db, folder names and .osz files waiting
// to be imported in the Songs folder.
// Beatmap ids of the difficulties osu!.db knows.
local_map_ids :: proc(db: ^osudb.Database, allocator := context.allocator) -> map[int]bool {
	m := make(map[int]bool, len(db.beatmaps), allocator)
	for bm in db.beatmaps {
		if bm.beatmap_id > 0 {
			m[bm.beatmap_id] = true
		}
	}
	return m
}

// Folders (full paths) in the Songs folder that hold the given set, from osu!.db.
set_folders :: proc(db: ^osudb.Database, songs_dir: string, set_id: int, allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, allocator)
	dir, _ := strings.replace_all(songs_dir, "/", "\\", context.temp_allocator) // the Recycle Bin wants backslashes
	for bm in db.beatmaps {
		if bm.set_id != set_id || bm.folder == "" {
			continue
		}
		path := strings.concatenate({dir, "\\", bm.folder}, allocator)
		dup := false
		for o in out {
			if strings.equal_fold(o, path) {
				dup = true
			}
		}
		if dup || !os.is_dir(path) {
			delete(path, allocator)
			continue
		}
		append(&out, path)
	}
	return out
}

local_set_ids :: proc(songs_dir: string, db: ^osudb.Database, allocator := context.allocator) -> map[int]bool {
	m := make(map[int]bool, 1 << 16, allocator)
	if db != nil {
		for bm in db.beatmaps {
			if bm.set_id > 0 {
				m[bm.set_id] = true
			}
		}
	}
	if entries, list_ok := osuclean.list_dir(songs_dir); list_ok {
		for e in entries {
			name := e.name
			if !e.is_dir {
				if !strings.has_suffix(strings.to_lower(name, context.temp_allocator), ".osz") {
					continue
				}
				name = name[:len(name) - 4]
			}
			if id, ok := osuclean.set_id_from_folder(name); ok {
				m[id] = true
			}
		}
	}
	return m
}

delete_played :: proc(list: ^[dynamic]Played) {
	for p in list {
		delete(p.mode)
		delete(p.status)
		delete(p.artist)
		delete(p.title)
		delete(p.version)
	}
	delete(list^)
	list^ = nil
}

// The score the website counts (highest standardised score) and the one
// osu!stable shows as personal best (highest classic score). Ties go to the
// older score. found is false for an empty list.
best_scores :: proc(scores: []osuapi.Score) -> (web, classic: osuapi.Score, found: bool) {
	if len(scores) == 0 {
		return
	}
	web, classic = scores[0], scores[0]
	for sc in scores[1:] {
		if sc.total_score > web.total_score || (sc.total_score == web.total_score && sc.id < web.id) {
			web = sc
		}
		if sc.legacy_total_score > classic.legacy_total_score || (sc.legacy_total_score == classic.legacy_total_score && sc.id < classic.id) {
			classic = sc
		}
	}
	return web, classic, true
}

@(private)
delete_checked :: proc(c: Checked) {
	delete(c.mode)
	delete(c.rank)
	delete(c.classic_rank)
	delete(c.checked_at)
	for sc in c.scores {
		delete(sc.rank)
		delete(sc.mods)
		delete(sc.date)
	}
	delete(c.scores)
}

@(private)
time_string :: proc() -> string {
	buf: [time.MIN_YYYY_DATE_LEN]u8
	return strings.clone(time.to_string_yyyy_mm_dd(time.now(), buf[:]), context.temp_allocator)
}

// Grade group of an API rank ("XH", "X", "SH", "S", "A", ...).
rank_group :: proc(rank: string) -> (g: osuclean.Grade_Group, ok: bool) {
	switch rank {
	case "XH", "X": return .SS, true
	case "SH", "S": return .S, true
	case "A":       return .A, true
	case "B":       return .B, true
	case "C":       return .C, true
	case "D":       return .D, true
	}
	return
}

// Beatmap id -> grades of the player's best scores, over all scanned modes.
held_grades :: proc(cache: ^Cache, allocator := context.allocator) -> map[int]osuclean.Grade_Groups {
	held := make(map[int]osuclean.Grade_Groups, allocator)
	for c in cache.checked {
		if g, ok := rank_group(c.rank); ok {
			held[c.beatmap_id] += {g}
		}
	}
	return held
}

// Finds the scan cache in dir for an osu! name or user id. With no name,
// the only cache in dir is used.
find_cache :: proc(dir, user: string, allocator := context.allocator) -> (cache: Cache, ok: bool) {
	matches := 0
	found: string
	pattern := fmt.tprintf("%s\\grades_*.json", dir)
	files, _ := os.glob(pattern, context.temp_allocator)
	want := strings.trim_space(user)
	for f in files {
		if want == "" {
			matches += 1
			found = f
			continue
		}
		c, c_ok := load_cache(f, context.temp_allocator)
		if !c_ok {
			continue
		}
		if strings.equal_fold(c.username, want) || fmt.tprintf("%d", c.user_id) == want {
			return load_cache(f, allocator)
		}
	}
	if want == "" && matches == 1 {
		return load_cache(found, allocator)
	}
	return
}

// The profile counters counted from the cached best scores in one mode.
// Like the profile, it counts ranked, approved and loved beatmaps.
recount :: proc(cache: ^Cache, mode: osuclean.Game_Mode) -> (c: Grade_Counts) {
	status := make(map[int]string, len(cache.played), context.temp_allocator)
	for p in cache.played {
		status[p.beatmap_id] = p.status
	}
	name := api_mode_name(mode)
	for ch in cache.checked {
		if ch.mode != name {
			continue
		}
		switch status[ch.beatmap_id] {
		case "ranked", "approved", "loved":
		case:
			continue
		}
		switch ch.rank {
		case "XH": c.ssh += 1
		case "X":  c.ss += 1
		case "SH": c.sh += 1
		case "S":  c.s += 1
		case "A":  c.a += 1
		}
	}
	return
}

// After a finished scan: fetches the profile counters of every scanned mode,
// stores them with the recount and saves the cache. `converts` is the scan's
// filter setting. `cache_file` must not live in the temp allocator.
measure_drift :: proc(client: ^osuapi.Client, cache: ^Cache, cache_file: string, modes: osuclean.Game_Modes, converts: bool) -> osuapi.Error {
	at := timestamp()
	for m in modes {
		u := osuapi.get_user(client, fmt.tprintf("%d", cache.user_id), api_mode_name(m), context.temp_allocator) or_return
		g := u.statistics.grade_counts
		snap := Drift_Snapshot {
			at      = strings.clone(at),
			mode    = strings.clone(api_mode_name(m)),
			profile = {ssh = g.ssh, ss = g.ss, sh = g.sh, s = g.s, a = g.a},
			recount = recount(cache, m),
			partial = m != .Standard && !converts,
			checked = len(cache.rechecked),
		}
		if len(cache.rechecked) <= MAX_RECHECKED {
			append(&snap.rechecked, ..cache.rechecked[:])
		}
		append(&cache.drift, snap)
	}
	if !save_cache(cache_file, cache) {
		return .Cannot_Save
	}
	return .None
}

// profile − recount, per counter.
drift_of :: proc(s: Drift_Snapshot) -> Grade_Counts {
	return {
		ssh = s.profile.ssh - s.recount.ssh,
		ss  = s.profile.ss - s.recount.ss,
		sh  = s.profile.sh - s.recount.sh,
		s   = s.profile.s - s.recount.s,
		a   = s.profile.a - s.recount.a,
	}
}

// The newest snapshot of a mode and the one before it (nil if there is none).
last_snapshots :: proc(cache: ^Cache, mode: osuclean.Game_Mode) -> (last, prev: ^Drift_Snapshot) {
	name := api_mode_name(mode)
	#reverse for &s in cache.drift {
		if s.mode != name {
			continue
		}
		if last == nil {
			last = &s
		} else {
			prev = &s
			return
		}
	}
	return
}

// Beatmaps played between two snapshots, as far as the newer one recorded them.
played_between :: proc(cache: ^Cache, last: ^Drift_Snapshot, allocator := context.allocator) -> [dynamic]Played {
	want := make(map[int]bool, len(last.rechecked), context.temp_allocator)
	for id in last.rechecked {
		want[id] = true
	}
	out := make([dynamic]Played, allocator)
	for p in cache.played {
		if want[p.beatmap_id] {
			append(&out, p)
		}
	}
	return out
}

@(private)
timestamp :: proc() -> string {
	now := time.now()
	y, mon, d := time.date(now)
	h, mi, _ := time.clock(now)
	return fmt.tprintf("%04d-%02d-%02d %02d:%02d", y, int(mon), d, h, mi)
}

// A beatmap where osu!stable shows another grade than the website counts:
// the best classic score and the best standardised score differ in grade.
Split :: struct {
	beatmap_id: int,
	mode:       string,
	web:        string, // rank the website counts
	stable:     string, // rank osu!stable shows
	artist:     string,
	title:      string,
	version:    string,
}

// Splits among the ranked, approved and loved beatmaps of the filter's modes.
// `unknown` counts scores looked up before classic grades were stored: a full
// rescan fills them in. The strings point into the cache.
find_splits :: proc(cache: ^Cache, filter: Mode_Filter, allocator := context.allocator) -> (splits: [dynamic]Split, unknown: int) {
	played := make(map[int]^Played, len(cache.played), context.temp_allocator)
	for &p in cache.played {
		played[p.beatmap_id] = &p
	}
	splits = make([dynamic]Split, allocator)
	for ch in cache.checked {
		if ch.rank == "" {
			continue
		}
		m, ok := mode_from_api(ch.mode)
		if !ok || m not_in filter.modes {
			continue
		}
		p := played[ch.beatmap_id]
		if p == nil {
			continue
		}
		switch p.status {
		case "ranked", "approved", "loved":
		case:
			continue
		}
		if p.mode != ch.mode && !filter.converts {
			continue
		}
		switch ch.classic_rank {
		case "":
			unknown += 1
		case "-", ch.rank:
		case:
			append(&splits, Split{ch.beatmap_id, ch.mode, ch.rank, ch.classic_rank, p.artist, p.title, p.version})
		}
	}
	return
}

// A played beatmap with a wanted grade, for the list in the Grades tab.
Graded_Map :: struct {
	beatmap_id: int,
	set_id:     int,
	mode:       osuclean.Game_Mode, // mode the score was set in
	convert:    bool,               // an osu!standard map played in another mode
	web:        string,             // grade the website counts
	stable:     string,             // grade osu!stable shows ("" = not stored yet, "-" = none)
	best:       Rank,               // best of the matching grades, for sorting
	stars:      f32,
	artist:     string,
	title:      string,
	version:    string,
}

// Every looked-up beatmap of the filter's modes whose grade is in `wanted`
// (with `stable`, also when only the grade osu!stable shows is), best grade
// first, then by artist and title. `unknown` counts, with `stable`, scores
// whose stable grade isn't stored yet. Strings point into the cache.
find_graded :: proc(cache: ^Cache, wanted: Ranks, filter: Mode_Filter, stable: bool, allocator := context.allocator) -> (maps: [dynamic]Graded_Map, unknown: int) {
	played := make(map[int]^Played, len(cache.played), context.temp_allocator)
	for &p in cache.played {
		played[p.beatmap_id] = &p
	}
	maps = make([dynamic]Graded_Map, allocator)
	for c in cache.checked {
		if c.rank == "" {
			continue
		}
		p := played[c.beatmap_id]
		if p == nil {
			continue
		}
		m, ok := mode_from_api(c.mode)
		if !ok || !(m in lookup_modes(p^, filter)) {
			continue
		}
		if stable && c.classic_rank == "" {
			unknown += 1
		}
		r := matched_ranks(c, wanted, stable)
		if r == {} {
			continue
		}
		best: Rank
		for x in Rank {
			if x in r {
				best = x
				break
			}
		}
		append(&maps, Graded_Map{
			beatmap_id = c.beatmap_id,
			set_id     = p.set_id,
			mode       = m,
			convert    = p.mode != c.mode,
			web        = c.rank,
			stable     = c.classic_rank,
			best       = best,
			stars      = p.stars,
			artist     = p.artist,
			title      = p.title,
			version    = p.version,
		})
	}
	slice.sort_by(maps[:], proc(a, b: Graded_Map) -> bool {
		if a.best != b.best {
			return a.best < b.best
		}
		if x := strings.compare(strings.to_lower(a.artist, context.temp_allocator), strings.to_lower(b.artist, context.temp_allocator)); x != 0 {
			return x < 0
		}
		if a.title != b.title {
			return a.title < b.title
		}
		return a.version < b.version
	})
	return
}

Score_Filter :: enum {
	Only_Mods, // every score of the map uses one of the given mods
	All_Mods,  // every score of the map uses all of the given mods
	No_FC,     // no score of the map is a full combo
	FC_No_SS,  // a score of the map is a full combo, none is an SS
}

Score_Map :: struct {
	beatmap_id: int,
	set_id:     int,
	mode:       osuclean.Game_Mode,
	convert:    bool,
	stars:      f32,
	artist:     string,
	title:      string,
	version:    string,
	best:       Score_Info, // the score osu!stable shows (highest classic score)
	max_combo:  int,        // best combo over all scores
	min_misses: int,        // fewest misses over all scores
	best_fc:    Score_Info, // full combo with the highest accuracy (FC_No_SS)
}

// Maps of the filter's modes whose scores all match `kind`: all set with one
// of `mods` (EZ, HT, NF ...) or with all of them, or none a full combo; or with
// a full combo but no SS (sorted by accuracy, nearest to an SS first). `unknown` counts looked-up
// maps whose scores are not stored yet (scanned before 0.19).
find_by_scores :: proc(cache: ^Cache, kind: Score_Filter, mods: []string, filter: Mode_Filter, allocator := context.allocator) -> (maps: [dynamic]Score_Map, unknown: int) {
	played := make(map[int]^Played, len(cache.played), context.temp_allocator)
	for &p in cache.played {
		played[p.beatmap_id] = &p
	}
	has_mod :: proc(sc: Score_Info, mods: []string) -> bool {
		for m in strings.split(sc.mods, ",", context.temp_allocator) {
			for want in mods {
				if m == want {
					return true
				}
			}
		}
		return false
	}
	has_all :: proc(sc: Score_Info, mods: []string) -> bool {
		have := strings.split(sc.mods, ",", context.temp_allocator)
		for want in mods {
			found := false
			for m in have {
				if m == want {
					found = true
					break
				}
			}
			if !found {
				return false
			}
		}
		return true
	}
	maps = make([dynamic]Score_Map, allocator)
	for c in cache.checked {
		p := played[c.beatmap_id]
		if p == nil {
			continue
		}
		m, ok := mode_from_api(c.mode)
		if !ok || !(m in lookup_modes(p^, filter)) {
			continue
		}
		if !c.detail {
			if c.rank != "" {
				unknown += 1
			}
			continue
		}
		if len(c.scores) == 0 {
			continue
		}
		match := true
		best := c.scores[0]
		best_fc: Score_Info
		has_fc, has_ss := false, false
		max_combo, min_misses := 0, max(int)
		for sc in c.scores {
			switch kind {
			case .Only_Mods: match &&= has_mod(sc, mods)
			case .All_Mods:  match &&= has_all(sc, mods)
			case .No_FC:     match &&= !sc.fc
			case .FC_No_SS:
				if rank, _ := parse_rank(sc.rank); rank == .X || rank == .XH {
					has_ss = true
				}
				if sc.fc && (!has_fc || sc.accuracy > best_fc.accuracy) {
					best_fc = sc
					has_fc = true
				}
			}
			if sc.classic > best.classic || (sc.classic == best.classic && sc.score > best.score) {
				best = sc
			}
			max_combo = max(max_combo, sc.combo)
			min_misses = min(min_misses, sc.misses)
		}
		if kind == .FC_No_SS {
			match = has_fc && !has_ss
		}
		if !match {
			continue
		}
		append(&maps, Score_Map{
			beatmap_id = c.beatmap_id,
			set_id     = p.set_id,
			mode       = m,
			convert    = p.mode != c.mode,
			stars      = p.stars,
			artist     = p.artist,
			title      = p.title,
			version    = p.version,
			best       = best,
			max_combo  = max_combo,
			min_misses = min_misses,
			best_fc    = best_fc,
		})
	}
	if kind == .FC_No_SS {
		slice.sort_by(maps[:], proc(a, b: Score_Map) -> bool {
			if a.best_fc.accuracy != b.best_fc.accuracy {
				return a.best_fc.accuracy > b.best_fc.accuracy
			}
			return a.beatmap_id < b.beatmap_id
		})
		return
	}
	slice.sort_by(maps[:], proc(a, b: Score_Map) -> bool {
		if x := strings.compare(strings.to_lower(a.artist, context.temp_allocator), strings.to_lower(b.artist, context.temp_allocator)); x != 0 {
			return x < 0
		}
		if a.title != b.title {
			return a.title < b.title
		}
		return a.version < b.version
	})
	return
}
