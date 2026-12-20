package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

import collectiondb "../collectiondb"
import config "../config"
import grades "../grades"
import mirror "../mirror"
import osuapi "../osuapi"
import osuclean "../osuclean"
import osudb "../osudb"
import web "../web"

// Scans scores and checks the profile counters (Grades_Scan, Grades tab), or
// reads the cache and lists the sets with the wanted grades that are missing
// from Songs (Grades_Select, Download tab).
run_grades :: proc(job: ^Job) {
	s := job.shared
	exe_dir := config.data_dir()
	defer delete(exe_dir)

	web.init()
	defer web.shutdown()

	client_id, secret, cred_ok := config.load_credentials()
	if !cred_ok {
		finish(s, T(.G_No_Access))
		return
	}
	defer {
		delete(client_id)
		delete(secret)
	}
	client := osuapi.Client{client_id = client_id, client_secret = secret, requests_per_minute = 60, cancel = &s.cancel}
	defer osuapi.destroy(&client)

	status(s, T(.G_Login))
	if err := osuapi.authenticate(&client); err != .None {
		finish(s, TF(.G_Login_Failed, err, client.last_status))
		return
	}
	// heap: grades.scan frees the temp allocator while it runs
	user, uerr := osuapi.get_user(&client, job.username)
	if uerr != .None {
		finish(s, TF(.G_User_Not_Found, job.username, uerr))
		return
	}
	defer delete(user.username)

	filter := job.filter
	if job.kind == .Grades_Scan {
		played, perr := grades.played_modes(&client, user.id, filter)
		if perr != .None {
			finish(s, TF(.G_Profile, perr))
			return
		}
		if skipped := filter.modes - played; skipped != {} {
			add_line(s, TF(.G_Skipped_Modes, modes_text(skipped)))
		}
		filter.modes = played
		if filter.modes == {} {
			finish(s, T(.G_No_Plays))
			return
		}
	}

	cache_file := grades.cache_path(exe_dir, user.id)
	defer delete(cache_file)
	cache, loaded := grades.load_cache(cache_file)
	if !loaded || cache.user_id != user.id {
		cache = grades.Cache{user_id = user.id, username = strings.clone(user.username)}
	}
	// the cache's strings are left to the process heap: it is small and the
	// job runs rarely, so it isn't worth a deep free

	if job.kind == .Grades_Scan {
		// maps osu! shows a grade for whose stored answer was "no score": ask again
		again: map[string]bool
		defer {
			for k in again {
				delete(k)
			}
			delete(again)
		}
		if db_path, found := osudb.find_database(job.songs, context.temp_allocator); found && !job.full_scan {
			if db, derr := osudb.load(db_path); derr == .None {
				again = grades.stale_empty(&cache, &db, filter)
				osudb.destroy(&db)
			}
			if len(again) > 0 {
				add_line(s, TF(.G_Again_Ingame, len(again)))
			}
		}
		err := grades.scan(&client, &cache, cache_file, {filter = filter, limit = job.limit, full = job.full_scan, again = again}, scan_progress, s)
		if err == .None {
			add_line(s, TF(.G_Scan_Checked, len(cache.played), sync.atomic_load(&s.total)))
			if job.limit == 0 {
				status(s, T(.G_Drift_Fetching))
				if derr := grades.measure_drift(&client, &cache, cache_file, filter.modes, filter.converts); derr == .None {
					for m in filter.modes {
						drift_lines(s, &cache, m)
					}
				} else {
					add_line(s, derr == .Cannot_Save ? TF(.Save_Failed, cache_file) : TF(.G_Drift_Failed, derr))
				}
			}
			finish(s, TF(.G_Scan_Done, user.username, len(cache.played)))
		} else if err == .Cancelled {
			finish(s, T(.G_Scan_Cancelled))
		} else if err == .Cannot_Save {
			finish(s, TF(.Save_Failed, cache_file))
		} else {
			finish(s, TF(.G_Scan_Stopped, err, client.last_status))
		}
		return
	} else if !loaded {
		finish(s, T(.G_No_Results))
		return
	}

	// compare with what's in the Songs folder
	status(s, T(.G_Comparing))
	db: osudb.Database
	if db_path, found := osudb.find_database(job.songs, context.temp_allocator); found {
		db, _ = osudb.load(db_path)
		note_osu_db(s, job.songs, db_path, &db)
	}
	local := grades.local_set_ids(job.songs, &db)
	defer delete(local)
	local_maps: map[int]bool
	defer delete(local_maps)
	if job.refill && len(db.beatmaps) > 0 {
		local_maps = grades.local_map_ids(&db)
	}
	osudb.destroy(&db)

	sel := grades.select_missing(&cache, job.wanted, filter, &local, job.refill && len(local_maps) > 0 ? &local_maps : nil, stable = job.stable)
	defer delete(sel.missing)

	sync.lock(&s.mutex)
	for m in sel.missing {
		append(&s.missing, m.set_id)
	}
	sync.unlock(&s.mutex)
	for m in sel.missing {
		line := TF(.G_Missing_Line, m.set_id, m.artist, m.title, ranks_text(m.ranks), modes_text(m.modes))
		if m.incomplete {
			line = fmt.tprintf("%s   %s", line, T(.G_Incomplete_Tag))
		}
		add_line(s, line)
	}

	if sel.stable_unknown > 0 {
		add_line(s, TF(.Split_Unknown, sel.stable_unknown))
	}
	pending := sel.unchecked > 0 ? TF(.G_Pending, sel.unchecked) : ""
	if sel.incomplete > 0 {
		pending = fmt.tprintf("%s%s", TF(.G_Incomplete_Count, sel.incomplete), pending)
	}
	finish(s, TF(.G_Result,
		user.username, sel.matching_sets, ranks_text(job.wanted), sel.already_local, len(sel.missing), pending))
}

// Downloads the given sets one at a time (the mirror asks not to run
// downloads in parallel).
run_grades_download :: proc(job: ^Job) {
	s := job.shared
	web.init()
	defer web.shutdown()
	sync.atomic_store(&s.total, len(job.set_ids))

	// sets that are already there (only with the refill option) are replaced:
	// download first, then the old folder goes to the Recycle Bin
	db: osudb.Database
	defer osudb.destroy(&db)
	if db_path, found := osudb.find_database(job.songs, context.temp_allocator); found {
		db, _ = osudb.load(db_path)
	}

	ok_count, unreachable_in_row := 0, 0
	for id, i in job.set_ids {
		if sync.atomic_load(&s.cancel) {
			break
		}
		if unreachable_in_row >= mirror.OFFLINE_AFTER {
			offline := TF(.Mirror_Offline_Stop, i, len(job.set_ids))
			add_line(s, "")
			add_line(s, offline)
			finish(s, offline)
			return
		}
		defer sync.atomic_add(&s.done, 1)
		defer free_all(context.temp_allocator)

		dest := fmt.tprintf("%s\\%d.osz", job.songs, id)
		if os.exists(dest) {
			add_line(s, TF(.G_Already, id))
			continue
		}
		old := grades.set_folders(&db, job.songs, id, context.temp_allocator)
		if len(old) > 0 && !job.refill {
			add_line(s, TF(.G_Already, id))
			continue
		}
		// not named .osz until the old folder is gone, so osu! never sees both
		target := len(old) > 0 ? fmt.tprintf("%s\\%d.osz.new", job.songs, id) : dest
		status(s, TF(.G_Downloading, id))
		sync.atomic_store(&s.dl_now, 0)
		sync.atomic_store(&s.dl_total, 0)
		err, code := mirror.download_set(id, target, job.no_video, progress = grades_download_progress, user = s)
		unreachable_in_row = mirror.unreachable(err, code) ? unreachable_in_row + 1 : 0
		if err != .None {
			add_line(s, TF(.Line_Failed_Download, fmt.tprintf("%d", id), mirror_error(err, code)))
			continue
		}
		if len(old) > 0 {
			if !osuclean.recycle_paths(old[:]) {
				_ = os.remove(target)
				add_line(s, TF(.G_Replace_Failed, id))
				continue
			}
			if os.rename(target, dest) != nil {
				_ = os.remove(target)
				add_line(s, TF(.G_Replace_Failed, id))
				continue
			}
			ok_count += 1
			add_line(s, TF(job.updating ? .G_Updated : .G_Replaced, id))
			continue
		}
		ok_count += 1
		add_line(s, TF(.G_Downloaded, id))
	}
	finish(s, TF(.G_Download_Done, ok_count, len(job.set_ids)))
}

@(private = "file")
grades_download_progress :: proc(user: rawptr, done, total: i64) -> bool {
	s := (^Shared)(user)
	sync.atomic_store(&s.dl_now, done)
	sync.atomic_store(&s.dl_total, total)
	return !sync.atomic_load(&s.cancel)
}

@(private = "file")
scan_progress :: proc(user: rawptr, phase: grades.Phase, done, total: int) {
	s := (^Shared)(user)
	switch phase {
	case .Played_List:
		status(s, TF(.G_Fetching, done))
	case .Scores:
		sync.atomic_store(&s.total, total)
		sync.atomic_store(&s.done, done)
		left := total - done
		status(s, TF(.G_Checking, done, total, left / 3600, left / 60 % 60))
	}
}

@(private = "file")
status :: proc(s: ^Shared, text: string) {
	sync.lock(&s.mutex)
	set_text(&s.current, text)
	sync.unlock(&s.mutex)
}

@(private = "file")
finish :: proc(s: ^Shared, summary: string) {
	sync.lock(&s.mutex)
	set_text(&s.summary, summary)
	set_text(&s.current, "")
	sync.unlock(&s.mutex)
}

ranks_text :: proc(r: grades.Ranks) -> string {
	silver := T(.Silver)
	names := [grades.Rank]string{.XH = fmt.tprintf("SS (%s)", silver), .X = "SS", .SH = fmt.tprintf("S (%s)", silver), .S = "S", .A = "A", .B = "B", .C = "C", .D = "D"}
	b := strings.builder_make(context.temp_allocator)
	for rank in grades.Rank {
		if rank in r {
			if strings.builder_len(b) > 0 {
				strings.write_string(&b, ", ")
			}
			strings.write_string(&b, names[rank])
		}
	}
	return strings.to_string(b)
}

modes_text :: proc(m: osuclean.Game_Modes) -> string {
	names := [osuclean.Game_Mode]string{.Standard = "osu!", .Taiko = "taiko", .Catch = "catch", .Mania = "mania"}
	b := strings.builder_make(context.temp_allocator)
	for mode in osuclean.Game_Mode {
		if mode in m {
			if strings.builder_len(b) > 0 {
				strings.write_string(&b, ", ")
			}
			strings.write_string(&b, names[mode])
		}
	}
	return strings.to_string(b)
}

// Result of the counter check after a scan: match, difference, and when the
// difference changed since the last scan, the beatmaps played in between.
@(private = "file")
drift_lines :: proc(s: ^Shared, cache: ^grades.Cache, m: osuclean.Game_Mode) {
	last, prev := grades.last_snapshots(cache, m)
	if last == nil {
		return
	}
	mode := modes_text({m})
	if last.partial {
		add_line(s, TF(.G_Drift_Partial, mode))
		return
	}
	d := grades.drift_of(last^)
	if d == {} {
		p := last.profile
		add_line(s, TF(.G_Drift_Match, mode, TF(.G_Drift_Counts, p.ssh, p.ss, p.sh, p.s, p.a)))
	} else {
		add_line(s, TF(.G_Drift_Diff, mode, drift_text(d)))
	}
	if prev == nil || prev.partial || grades.drift_of(prev^) == d {
		return
	}
	add_line(s, TF(.G_Drift_Changed, prev.at))
	if last.checked == 0 {
		add_line(s, T(.G_Drift_None))
		return
	}
	if len(last.rechecked) == 0 {
		add_line(s, TF(.G_Drift_Too_Many, last.checked))
		return
	}
	between := grades.played_between(cache, last, context.temp_allocator)
	for p in between {
		add_line(s, TF(.G_Drift_Map, p.beatmap_id, p.artist, p.title, p.version))
	}
}

// "S +1, A -1": only the counters that differ.
@(private = "file")
drift_text :: proc(d: grades.Grade_Counts) -> string {
	b := strings.builder_make(context.temp_allocator)
	part :: proc(b: ^strings.Builder, name: string, n: int) {
		if n == 0 {
			return
		}
		if strings.builder_len(b^) > 0 {
			strings.write_string(b, ", ")
		}
		fmt.sbprintf(b, "%s %+d", name, n)
	}
	part(&b, "SSH", d.ssh)
	part(&b, "SS", d.ss)
	part(&b, "SH", d.sh)
	part(&b, "S", d.s)
	part(&b, "A", d.a)
	return strings.to_string(b)
}

// Lists the beatmaps where osu!stable shows another grade than the website
// counts. Reads only the cache: the scan stores both grades.
run_splits :: proc(job: ^Job) {
	s := job.shared
	exe_dir := config.data_dir()
	defer delete(exe_dir)
	cache, ok := grades.find_cache(exe_dir, job.username)
	if !ok {
		finish(s, T(.G_No_Results))
		return
	}
	splits, unknown := grades.find_splits(&cache, job.filter)
	defer delete(splits)
	for sp in splits {
		web, _ := grades.parse_rank(sp.web)
		stable, _ := grades.parse_rank(sp.stable)
		add_map_line(s, TF(.Split_Line, ranks_text({stable}), ranks_text({web}), sp.artist, sp.title, sp.version, sp.beatmap_id), sp.beatmap_id)
		export_add(s, split_name(stable, web), sp.beatmap_id)
	}
	sync.lock(&s.mutex)
	set_text(&s.export_prefix, SPLIT_PREFIX)
	sync.unlock(&s.mutex)
	if len(splits) > 0 {
		add_line(s, T(.Split_Hint))
		add_line(s, T(.Split_Hint2))
	}
	if unknown > 0 {
		add_line(s, TF(.Split_Unknown, unknown))
	}
	click_hint(s)
	finish(s, TF(.Split_Summary, len(splits)))
}

// Lists the maps with the chosen grades from the cache, best grade first,
// and marks those that are not in the Songs folder.
run_graded :: proc(job: ^Job) {
	s := job.shared
	exe_dir := config.data_dir()
	defer delete(exe_dir)
	cache, ok := grades.find_cache(exe_dir, job.username)
	if !ok {
		finish(s, T(.G_No_Results))
		return
	}
	status(s, T(.G_Comparing))
	db: osudb.Database
	if db_path, found := osudb.find_database(job.songs, context.temp_allocator); found {
		db, _ = osudb.load(db_path)
		note_osu_db(s, job.songs, db_path, &db)
	}
	local := grades.local_map_ids(&db)
	defer delete(local)
	have_db := len(db.beatmaps) > 0
	osudb.destroy(&db)

	maps, unknown := grades.find_graded(&cache, job.wanted, job.filter, job.stable)
	defer delete(maps)
	export_name(s, graded_name(job.wanted))
	not_local := 0
	for m in maps {
		info := modes_text({m.mode})
		if m.convert {
			info = fmt.tprintf("%s, %s", info, T(.Graded_Convert))
		} else if m.stars > 0 {
			info = fmt.tprintf("%s, %s", info, stars_text(f32(m.stars), 2))
		}
		extra := ""
		if m.stable != "" && m.stable != "-" && m.stable != m.web {
			stable, _ := grades.parse_rank(m.stable)
			extra = TF(.Graded_Stable, ranks_text({stable}))
		}
		if have_db && !(m.beatmap_id in local) {
			not_local += 1
			extra = fmt.tprintf("%s%s", extra, T(.Graded_Not_Local))
		}
		web, _ := grades.parse_rank(m.web)
		add_map_line(s, TF(.Graded_Line, ranks_text({web}), m.artist, m.title, m.version, info, m.beatmap_id, extra), m.beatmap_id)
		export_add(s, graded_name(job.wanted), m.beatmap_id)
		free_all(context.temp_allocator)
	}
	if unknown > 0 {
		add_line(s, TF(.Split_Unknown, unknown))
	}
	click_hint(s)
	finish(s, TF(.Graded_Summary, len(maps), ranks_text(job.wanted), not_local))
}

// Lists the stored profile counter checks, the latest first.
run_history :: proc(job: ^Job) {
	s := job.shared
	exe_dir := config.data_dir()
	defer delete(exe_dir)
	cache, ok := grades.find_cache(exe_dir, job.username)
	if !ok {
		finish(s, T(.G_No_Results))
		return
	}
	if len(cache.drift) == 0 {
		finish(s, T(.Hist_None))
		return
	}
	#reverse for snap in cache.drift {
		p := snap.profile
		state: string
		d := grades.drift_of(snap)
		switch {
		case snap.partial: state = T(.Hist_Partial)
		case d == {}:      state = T(.Hist_Match)
		case:              state = TF(.Hist_Diff, drift_text(d))
		}
		mode := snap.mode
		if m, mok := grades.mode_from_api(snap.mode); mok {
			mode = modes_text({m})
		}
		add_line(s, TF(.Hist_Line, snap.at, mode, TF(.G_Drift_Counts, p.ssh, p.ss, p.sh, p.s, p.a), state, snap.checked))
	}
	finish(s, TF(.Hist_Summary, len(cache.drift), cache.username))
}

// Maps passed only with easier mods, or without a full combo (stored scores).
run_score_list :: proc(job: ^Job) {
	s := job.shared
	exe_dir := config.data_dir()
	defer delete(exe_dir)
	cache, ok := grades.find_cache(exe_dir, job.username)
	if !ok {
		finish(s, T(.G_No_Results))
		return
	}
	status(s, T(.G_Comparing))
	db: osudb.Database
	if db_path, found := osudb.find_database(job.songs, context.temp_allocator); found {
		db, _ = osudb.load(db_path)
		note_osu_db(s, job.songs, db_path, &db)
	}
	local := grades.local_map_ids(&db)
	defer delete(local)
	have_db := len(db.beatmaps) > 0
	osudb.destroy(&db)

	kind := grades.Score_Filter.No_FC
	if job.kind == .Grades_Only_Mods {
		kind = job.less_mods_all ? .All_Mods : .Only_Mods
	} else if job.kind == .Grades_FC_No_SS {
		kind = .FC_No_SS
	}
	by_mods := kind == .Only_Mods || kind == .All_Mods
	mods := make([dynamic]string, context.temp_allocator)
	for m in Less_Mod {
		if m in job.less_mods {
			append(&mods, fmt.aprintf("%v", m, allocator = context.temp_allocator))
		}
	}
	mods_text := strings.clone(less_mods_text(job.less_mods, kind == .All_Mods ? '+' : ' '))
	defer delete(mods_text)
	maps, unknown := grades.find_by_scores(&cache, kind, mods[:], job.filter)
	defer delete(maps)

	name: string
	switch kind {
	case .Only_Mods, .All_Mods: name = fmt.aprintf("%swith %s", collectiondb.PREFIX, mods_text)
	case .No_FC:                name = strings.clone(collectiondb.PREFIX + "no FC")
	case .FC_No_SS:             name = strings.clone(collectiondb.PREFIX + "FC no SS")
	}
	defer delete(name)
	export_name(s, name)
	not_local := 0
	for m in maps {
		info := modes_text({m.mode})
		if m.convert {
			info = fmt.tprintf("%s, %s", info, T(.Graded_Convert))
		} else if m.stars > 0 {
			info = fmt.tprintf("%s, %s", info, stars_text(f32(m.stars), 2))
		}
		extra: string
		rank, _ := grades.parse_rank(m.best.rank)
		switch kind {
		case .Only_Mods, .All_Mods:
			extra = TF(.Score_Mods_Extra, m.best.mods, decimal(fmt.tprintf("%.2f", m.best.accuracy * 100)))
		case .No_FC:
			extra = TF(.Score_Combo_Extra, m.max_combo, m.min_misses)
		case .FC_No_SS:
			// the full combo nearest to an SS, with its own grade
			rank, _ = grades.parse_rank(m.best_fc.rank)
			fc_mods := m.best_fc.mods != "" ? m.best_fc.mods : "NM"
			extra = TF(.Score_FC_Extra, decimal(fmt.tprintf("%.2f", m.best_fc.accuracy * 100)), fc_mods)
		}
		if have_db && !(m.beatmap_id in local) {
			not_local += 1
			extra = fmt.tprintf("%s%s", extra, T(.Graded_Not_Local))
		}
		add_map_line(s, TF(.Graded_Line, ranks_text({rank}), m.artist, m.title, m.version, info, m.beatmap_id, extra), m.beatmap_id)
		export_add(s, name, m.beatmap_id)
		free_all(context.temp_allocator)
	}
	if unknown > 0 {
		add_line(s, TF(.Scores_Unknown, unknown))
	}
	click_hint(s)
	if kind == .FC_No_SS {
		finish(s, TF(.FC_No_SS_Summary, len(maps), not_local))
	} else if by_mods {
		// the status line spells out the choice: "EZ/NF" for any, "EZ+NF" for all
		said := less_mods_text(job.less_mods, kind == .All_Mods ? '+' : '/')
		finish(s, TF(.Only_Mods_Summary, len(maps), said, not_local))
	} else {
		finish(s, TF(.No_FC_Summary, len(maps), not_local))
	}
}
