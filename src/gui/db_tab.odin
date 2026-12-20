package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import rl "vendor:raylib"

import collectiondb "../collectiondb"
import config "../config"
import dbcheck "../dbcheck"
import grades "../grades"
import osuclean "../osuclean"
import osudb "../osudb"
import web "../web"

// Database: checks osu!.db against the Songs folder, read-only; what it
// finds is fixed by osu! itself (F5) or by the Clean tab. The one change
// osutools makes to osu!.db is the played / unplayed mark (played.odin).
draw_db_controls :: proc(app: ^App, pad, top: f32, running: bool) -> f32 {
	s := &app.shared
	y := top
	rl.GuiLabel({pad, y, 700, 22}, C(.Db_Intro))
	if running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad + 700, y - 4, 240, 30}, C(.Btn_Rebuild)) {
		app.confirm_rebuild = true
	}
	tip(app, {pad + 700, y - 4, 240, 30}, .Tip_Rebuild)
	rl.GuiEnable()
	y += 34
	if running {
		rl.GuiDisable()
	}
	check(app, pad, y, C(.Db_Contents), &app.db_contents, .Tip_Db_Contents)
	y += 40
	if rl.GuiButton({pad, y, 200, 36}, C(.Btn_Db_Check)) {
		start_db_check(app)
	}
	tip(app, {pad, y, 200, 36}, .Tip_Db_Check)

	sync.lock(&s.mutex)
	n_cands, n_old := len(s.db_cands), len(s.outdated)
	sync.unlock(&s.mutex)
	if n_cands == 0 {
		rl.GuiDisable()
	}
	label := n_cands > 0 ? CN(.Btn_Db_Online_N, n_cands, n_cands) : C(.Btn_Db_Online)
	if rl.GuiButton({pad + 210, y, 250, 36}, label) {
		start_db_online(app)
	}
	tip(app, {pad + 210, y, 250, 36}, .Tip_Db_Online)
	if !running {
		rl.GuiEnable()
	}
	if n_old == 0 {
		rl.GuiDisable()
	}
	label = n_old > 0 ? CN(.Btn_Db_Replace_N, n_old, n_old) : C(.Btn_Db_Replace)
	if rl.GuiButton({pad + 470, y, 300, 36}, label) {
		start_db_replace(app)
	}
	tip(app, {pad + 470, y, 300, 36}, .Tip_Db_Replace)
	rl.GuiEnable()
	if !running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad + 820, y, 120, 36}, C(.Btn_Cancel)) {
		sync.atomic_store(&s.cancel, true)
	}
	rl.GuiEnable()
	y += 46

	// every set at the mirror, resumable
	if running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad, y, 460, 36}, C(.Btn_Db_Online_All)) {
		start_db_online_all(app)
	}
	tip(app, {pad, y, 460, 36}, .Tip_Db_Online_All)
	check(app, pad + 480, y + 8, C(.Db_Online_Recheck), &app.online_recheck, .Tip_Db_Online_Recheck)
	rl.GuiEnable()
	y += 46

	// grades osu! shows vs the scan (name and modes from the Grades tab)
	if running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad, y, 460, 36}, C(.Btn_Db_Grades)) {
		start_grades(app, .Db_Grades)
	}
	tip(app, {pad, y, 460, 36}, .Tip_Db_Grades)
	rl.GuiEnable()
	draw_collection_button(app, {pad + 480, y, 460, 36}, .Database, running)
	y += 48
	y = draw_played_controls(app, pad, y, running)
	return y
}

start_db_check :: proc(app: ^App) {
	update_install(app)
	if !os.is_directory(songs_path(app)) {
		set_message(app, T(.Folder_Missing))
		return
	}
	if app.install_kind == .Lazer {
		app.info_box = .Lazer
		return
	}
	save_settings(app)
	app.job_kind = .Db_Check
	app.job_tab = c.int(Tab.Database)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	root := app.install_kind == .Stable ? app.install_root : ""
	start_job({kind = .Db_Check, shared = &app.shared, songs = songs_path(app), db_contents = app.db_contents, osu_running = osuclean.osu_stable_running(root)})
}

start_db_online :: proc(app: ^App) {
	app.job_kind = .Db_Online
	app.job_tab = c.int(Tab.Database)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	start_job({kind = .Db_Online, shared = &app.shared, songs = songs_path(app)})
}

start_db_online_all :: proc(app: ^App) {
	update_install(app)
	if !os.is_directory(songs_path(app)) {
		set_message(app, T(.Folder_Missing))
		return
	}
	if app.install_kind == .Lazer {
		app.info_box = .Lazer
		return
	}
	app.job_kind = .Db_Online_All
	app.job_tab = c.int(Tab.Database)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	start_job({kind = .Db_Online_All, shared = &app.shared, songs = songs_path(app), recheck = app.online_recheck, limit = app.test_limit})
}

// Downloads the outdated sets one at a time; each old folder goes to the
// Recycle Bin once its fresh .osz is saved (the grade tab's refill path).
start_db_replace :: proc(app: ^App) {
	s := &app.shared
	sync.lock(&s.mutex)
	ids := slice.clone(s.outdated[:])
	clear(&s.outdated) // replaced once; a new online check finds what is left
	sync.unlock(&s.mutex)
	if len(ids) == 0 {
		delete(ids)
		return
	}
	app.job_kind = .Grades_Download
	app.job_tab = c.int(Tab.Database)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	start_job({kind = .Grades_Download, shared = s, songs = songs_path(app), no_video = app.grade_no_video, set_ids = ids, refill = true, updating = true})
}

// Frees the stored candidate sets (caller holds the mutex).
clear_cands :: proc(s: ^Shared) {
	for c in s.db_cands {
		for f in c.folders {
			delete(f)
		}
		delete(c.folders)
	}
	clear(&s.db_cands)
}

// How many lines of one kind are listed; the rest is only counted.
@(private = "file")
MAX_LINES :: 400

run_db_check :: proc(job: ^Job) {
	s := job.shared
	// heap: the check frees the temp allocator while it runs
	db_path, found := osudb.find_database(job.songs)
	defer delete(db_path)
	if !found {
		db_finish(s, T(.Db_Missing))
		return
	}
	db_status(s, T(.Db_Loading))
	r := dbcheck.check(job.songs, db_path, {contents = job.db_contents}, &s.cancel, db_progress, s)
	defer dbcheck.destroy(&r)
	if r.cancelled {
		db_finish(s, T(.Summary_Cancelled))
		return
	}
	#partial switch r.db_error {
	case .None:
	case .Truncated:
		add_line(s, TF(.Db_Truncated, db_path))
		db_finish(s, TF(.Db_Truncated, db_path))
		return
	case .Unknown_Format:
		add_line(s, TF(.Db_Unknown_Format, db_path))
		db_finish(s, TF(.Db_Unknown_Format, db_path))
		return
	case:
		db_finish(s, TF(.Db_Error, db_path, r.db_error))
		return
	}

	add_line(s, TF(.Db_File_Info, db_path, r.db_version, r.db_maps, filetime_text(r.db_time)))
	add_line(s, TF(.Db_Disk_Info, r.disk_folders, r.disk_files, job.db_contents ? TF(.Db_Read_Info, r.files_read) : T(.Db_Not_Read)))
	if job.osu_running {
		add_line(s, T(.Db_Osu_Running))
	}

	headers := [dbcheck.Kind]Text{
		.Missing_Folder = .Db_H_Missing_Folder,
		.Missing_File   = .Db_H_Missing_File,
		.Unknown_Folder = .Db_H_Unknown_Folder,
		.Unknown_File   = .Db_H_Unknown_File,
		.Md5_Changed    = .Db_H_Md5_Changed,
		.Set_Folders    = .Db_H_Set_Folders,
		.Same_File      = .Db_H_Same_File,
		.Versions       = .Db_H_Versions,
		.No_Id          = .Db_H_No_Id,
	}
	total := 0
	for kind in dbcheck.Kind {
		n := r.counts[kind]
		if n == 0 {
			continue
		}
		total += n
		add_line(s, "")
		add_line(s, TF(headers[kind], n))
		shown := 0
		for f in r.findings {
			if f.kind != kind {
				continue
			}
			if shown == MAX_LINES {
				add_line(s, TF(.Db_More, n - MAX_LINES))
				break
			}
			shown += 1
			add_line(s, finding_text(f))
		}
	}
	// keep the sets worth asking the mirror about (heap: they outlive the report)
	if len(r.candidates) > 0 {
		context.allocator = runtime.heap_allocator()
		sync.lock(&s.mutex)
		for cand in r.candidates {
			c := dbcheck.Candidate{set_id = cand.set_id, folders = make([]string, len(cand.folders))}
			for f, i in cand.folders {
				c.folders[i] = strings.clone(f)
			}
			append(&s.db_cands, c)
		}
		sync.unlock(&s.mutex)
		add_line(s, "")
		add_line(s, TN(.Db_Cands_Hint, len(r.candidates), len(r.candidates)))
	}

	add_line(s, "")
	summary := total == 0 ? T(.Db_All_Good) : TN(.Db_Found, total, total)
	if !job.db_contents {
		summary = fmt.tprintf("%s %s", summary, T(.Db_Quick_Note))
	}
	add_line(s, summary)
	db_finish(s, summary)
}

run_db_online :: proc(job: ^Job) {
	s := job.shared
	// a copy: the list in Shared may be cleared by the next check
	sync.lock(&s.mutex)
	cands := make([]dbcheck.Candidate, len(s.db_cands))
	for c, i in s.db_cands {
		cands[i] = {set_id = c.set_id, folders = slice.clone(c.folders)}
		for &f in cands[i].folders {
			f = strings.clone(f)
		}
	}
	sync.unlock(&s.mutex)
	defer {
		for c in cands {
			for f in c.folders {
				delete(f)
			}
			delete(c.folders)
		}
		delete(cands)
	}

	web.init()
	defer web.shutdown()
	r := dbcheck.check_online(job.songs, cands, &s.cancel, online_progress, s)
	defer dbcheck.online_destroy(&r)
	if r.cancelled {
		db_finish(s, T(.Summary_Cancelled))
		return
	}
	stopped := ""
	if r.offline {
		stopped = TF(.Mirror_Offline_Stop, len(r.sets), len(cands))
		add_line(s, stopped)
		add_line(s, "")
	}
	summary := list_online(s, &r, false)
	if stopped != "" {
		summary = fmt.tprintf("%s %s", stopped, summary)
	}
	add_line(s, summary)
	db_finish(s, summary)
}

// Every submitted set in osu!.db, resumable: sets the cache in the data
// folder has an answer for are not asked again (unless recheck).
run_db_online_all :: proc(job: ^Job) {
	s := job.shared
	db_path, found := osudb.find_database(job.songs)
	defer delete(db_path)
	if !found {
		db_finish(s, T(.Db_Missing))
		return
	}
	data_dir := config.data_dir()
	defer delete(data_dir)
	cache_path := strings.concatenate({data_dir, "\\", dbcheck.ONLINE_CACHE_FILE})
	defer delete(cache_path)

	db_status(s, T(.Db_Loading))
	web.init()
	defer web.shutdown()
	r, info := dbcheck.check_all_online(job.songs, db_path, cache_path, job.recheck, job.limit, &s.cancel, online_progress, s)
	defer dbcheck.online_destroy(&r)
	if info.db_error != .None {
		db_finish(s, TF(.Db_Error, db_path, info.db_error))
		return
	}

	checked := len(r.sets)
	add_line(s, TF(.Db_A_Info, info.sets, info.asked, info.from_cache, info.oldest > 0 ? unix_date(info.oldest) : "-"))
	if again := info.again_mirror_old + info.again_updated + info.again_unranked; again > 0 {
		add_line(s, TF(.Db_A_Again, again, info.again_updated, info.again_mirror_old, info.again_unranked))
	}
	if info.search_failed {
		add_line(s, T(.Db_A_Search_Failed))
	}
	stopped: string
	switch {
	case r.cancelled:
		stopped = TF(.Db_A_Cancelled, checked, info.sets)
	case info.offline:
		stopped = TF(.Db_A_Offline, checked, info.sets)
	case info.limited:
		stopped = TF(.Db_A_Cancelled, checked, info.sets)
	}
	if stopped != "" {
		add_line(s, stopped)
	}
	if info.save_failed {
		add_line(s, TF(.Db_A_Save_Failed, cache_path))
	}
	add_line(s, "")
	summary := list_online(s, &r, true)
	if stopped != "" {
		summary = fmt.tprintf("%s %s", stopped, summary)
	}
	add_line(s, summary)
	db_finish(s, summary)
}

// Lists the answers by state, what needs doing first; keeps the outdated
// sets for "Replace outdated sets". Returns the summary. `full`: the check
// of every set, where the current ones are only counted.
@(private = "file")
list_online :: proc(s: ^Shared, r: ^dbcheck.Online_Report, full: bool) -> string {
	headers := [dbcheck.Online_State]Text{
		.Outdated      = .Db_O_Outdated,
		.Mirror_Old    = .Db_O_Mirror_Old,
		.Unknown_Files = .Db_O_Unknown,
		.Current       = .Db_O_Current,
		.Ids_Only      = .Db_O_Ids_Only,
		.Not_On_Mirror = .Db_O_Not_On_Mirror,
		.No_Files      = .Db_O_No_Files,
		.No_Connection = .Db_O_Failed,
		.Http_Error    = .Db_O_Failed,
		.Unreadable    = .Db_O_Failed,
	}
	failed := r.counts[.No_Connection] + r.counts[.Http_Error] + r.counts[.Unreadable]
	order := [?]dbcheck.Online_State{.Outdated, .Mirror_Old, .Unknown_Files, .Not_On_Mirror, .No_Files, .No_Connection, .Ids_Only, .Current}
	for state in order {
		n := state == .No_Connection ? failed : r.counts[state]
		if n == 0 {
			continue
		}
		add_line(s, TF(headers[state], n))
		if full && (state == .Current || state == .Ids_Only) {
			add_line(s, "")
			continue // thousands of lines that say nothing
		}
		shown := 0
		for set in r.sets {
			same := set.state == state || (state == .No_Connection && (set.state == .Http_Error || set.state == .Unreadable))
			if !same {
				continue
			}
			if shown == MAX_LINES {
				add_line(s, TF(.Db_More, n - MAX_LINES))
				break
			}
			shown += 1
			folder := len(set.folders) > 0 ? set.folders[0] : "?"
			if len(set.folders) > 1 {
				folder = TF(.Db_O_More_Folders, folder, len(set.folders) - 1)
			}
			#partial switch set.state {
			case .Http_Error:
				add_line(s, TF(.Db_O_Set_Http, set.set_id, folder, set.http))
			case .No_Connection, .Unreadable, .Not_On_Mirror, .No_Files:
				add_line(s, TF(.Db_O_Set, set.set_id, folder))
			case .Ids_Only:
				add_line(s, TF(.Db_O_Set_Ids, set.set_id, folder, set.ids_only, set.files))
			case:
				add_line(s, TF(.Db_O_Set_Files, set.set_id, folder, set.current, set.files))
			}
			for f in set.outdated {
				add_line(s, TF(.Db_O_Old_File, f.file, f.id))
			}
			for f in set.unknown {
				add_line(s, TF(.Db_O_Unknown_File, f.file))
			}
		}
		add_line(s, "")
	}

	n_old := r.counts[.Outdated]
	if n_old > 0 {
		sync.lock(&s.mutex)
		for set in r.sets {
			if set.state == .Outdated {
				append(&s.outdated, set.set_id)
			}
		}
		sync.unlock(&s.mutex)
		add_line(s, T(.Db_O_Replace_Note))
	}
	stale := r.counts[.Mirror_Old]
	summary := TF(.Db_O_Summary, len(r.sets), n_old + stale, stale > 0 ? TF(.Db_O_Mirror_Note, stale) : "", r.counts[.Current])
	if r.counts[.Ids_Only] > 0 {
		summary = fmt.tprintf("%s %s", summary, TF(.Db_O_Ids_Note, r.counts[.Ids_Only]))
	}
	if failed > 0 {
		summary = fmt.tprintf("%s %s", summary, TF(.Db_O_Failed_Note, failed))
	}
	return summary
}

// "2026-12-15" from unix seconds (local date is not worth the trouble here).
@(private = "file")
unix_date :: proc(secs: i64) -> string {
	y, m, d := time.date(time.unix(secs, 0))
	return fmt.tprintf("%d-%02d-%02d", y, int(m), d)
}

@(private = "file")
online_progress :: proc(user: rawptr, done, total, set_id: int) {
	s := (^Shared)(user)
	sync.atomic_store(&s.total, total)
	sync.atomic_store(&s.done, done)
	switch {
	case set_id > 0:
		db_status(s, TF(.Db_O_Asking, set_id, done + 1, total))
	case set_id < 0:
		db_status(s, T(.Db_A_Searching))
	}
}

run_db_grades :: proc(job: ^Job) {
	s := job.shared
	data_dir := config.data_dir()
	defer delete(data_dir)
	cache, ok := grades.find_cache(data_dir, job.username)
	if !ok {
		db_finish(s, T(.G_No_Results))
		return
	}
	db_status(s, T(.Db_Loading))
	db_path, found := osudb.find_database(job.songs)
	defer delete(db_path)
	if !found {
		db_finish(s, T(.Db_Missing))
		return
	}
	db, err := osudb.load(db_path)
	defer osudb.destroy(&db)
	if err != .None {
		db_finish(s, TF(.Db_Error, db_path, err))
		return
	}
	r := grades.compare_ingame(&cache, &db, job.filter)
	defer delete(r.diffs)

	headers := [grades.Ingame_Kind]Text{.Differs = .Db_G_Differs, .Not_Shown = .Db_G_Not_Shown, .Only_Local = .Db_G_Only_Local}
	for kind in grades.Ingame_Kind {
		n := r.counts[kind]
		if n == 0 {
			continue
		}
		add_line(s, TF(headers[kind], n))
		shown := 0
		for d in r.diffs {
			if d.kind != kind {
				continue
			}
			// every map goes into the collection, the list stops at MAX_LINES
			name: string
			switch kind {
			case .Differs:    name = fmt.tprintf("%sgame %s / stable %s", collectiondb.PREFIX, rank_short(d.ingame), rank_short(d.stable))
			case .Not_Shown:  name = collectiondb.PREFIX + "game - / stable"
			case .Only_Local: name = collectiondb.PREFIX + "game, not online"
			}
			export_add(s, name, d.beatmap_id)
			if shown == MAX_LINES {
				continue
			}
			shown += 1
			mode := modes_text({d.mode})
			switch kind {
			case .Differs:
				add_map_line(s, TF(.Db_G_L_Differs, ranks_text({d.ingame}), ranks_text({d.stable}), ranks_text({d.web}), d.artist, d.title, d.version, mode, d.beatmap_id), d.beatmap_id)
			case .Not_Shown:
				add_map_line(s, TF(.Db_G_L_Not_Shown, ranks_text({d.stable}), ranks_text({d.web}), d.artist, d.title, d.version, mode, d.beatmap_id), d.beatmap_id)
			case .Only_Local:
				add_map_line(s, TF(.Db_G_L_Only_Local, ranks_text({d.ingame}), d.artist, d.title, d.version, mode, d.beatmap_id), d.beatmap_id)
			}
		}
		if n > MAX_LINES {
			add_line(s, TF(.Db_More, n - MAX_LINES))
		}
		add_line(s, "")
	}
	sync.lock(&s.mutex)
	set_text(&s.export_prefix, collectiondb.PREFIX + "game")
	sync.unlock(&s.mutex)
	if r.unknown > 0 {
		add_line(s, TF(.Split_Unknown, r.unknown))
	}
	summary := TF(.Db_G_Summary, r.same, r.counts[.Differs], r.counts[.Not_Shown], r.counts[.Only_Local])
	add_line(s, summary)
	click_hint(s)
	db_finish(s, summary)
}

@(private = "file")
finding_text :: proc(f: dbcheck.Finding) -> string {
	switch f.kind {
	case .Missing_Folder, .Unknown_Folder:
		return TF(.Db_L_Folder, f.folder, f.id)
	case .Missing_File, .Unknown_File, .Md5_Changed:
		return TF(.Db_L_File, f.folder, f.file)
	case .Set_Folders:
		return TF(.Db_L_Set, f.id, f.folder, f.other)
	case .Same_File:
		return TF(.Db_L_Same, f.folder, f.file, f.other)
	case .Versions:
		return TF(.Db_L_Versions, f.id, f.folder, f.file, f.other)
	case .No_Id:
		if f.id2 > 0 {
			return TF(.Db_L_Other_Id, f.folder, f.file, f.id2, f.id)
		}
		return TF(.Db_L_No_Id, f.folder, f.file, f.id)
	}
	return ""
}

// "2026-12-14 13:05 UTC" from FILETIME ticks (100 ns since 1601).
@(private = "file")
filetime_text :: proc(ticks: i64) -> string {
	if ticks <= 0 {
		return "?"
	}
	t := time.unix((ticks - 116444736000000000) / 10_000_000, 0)
	y, mon, d := time.date(t)
	h, m, _ := time.clock(t)
	return fmt.tprintf("%d-%02d-%02d %02d:%02d UTC", y, int(mon), d, h, m)
}

@(private = "file")
db_progress :: proc(user: rawptr, done, total: int) {
	s := (^Shared)(user)
	sync.atomic_store(&s.total, total)
	sync.atomic_store(&s.done, done)
	db_status(s, T(.Db_Checking))
}

@(private = "file")
db_status :: proc(s: ^Shared, text: string) {
	sync.guard(&s.mutex)
	set_text(&s.current, text)
}

@(private = "file")
db_finish :: proc(s: ^Shared, summary: string) {
	sync.guard(&s.mutex)
	set_text(&s.summary, summary)
	set_text(&s.current, "")
}
