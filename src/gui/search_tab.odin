package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import win32 "core:sys/windows"
import rl "vendor:raylib"

import grades "../grades"
import mirror "../mirror"
import osuclean "../osuclean"
import osudb "../osudb"
import web "../web"

// Download beatmaps, second source: a search at the mirror. Every page is
// fetched (one at a time), the sets already in Songs are left out, and the
// download only starts after a question that names count and size.

Download_Source :: enum c.int {
	Grades,
	Search,
	Collection, // someone else's collection.db (import_tab.odin)
}

Map_Status :: enum {
	Ranked,
	Approved,
	Loved,
	Qualified,
	Pending,
	Wip,
	Graveyard,
}

// the mirror's own list of search filters
SEARCH_HELP :: "https://mirror.nekoha.moe/info"

@(private = "file")
STATUS_API := [Map_Status]string{
	.Ranked = "ranked", .Approved = "approved", .Loved = "loved", .Qualified = "qualified",
	.Pending = "pending", .Wip = "wip", .Graveyard = "graveyard",
}

@(private = "file")
MODE_API := [osuclean.Game_Mode]string{.Standard = "osu", .Taiko = "taiko", .Catch = "fruits", .Mania = "mania"}

search_defaults :: proc(app: ^App) {
	app.search_status[.Ranked] = true
	app.search_status[.Approved] = true
	app.search_status[.Loved] = true
	app.search_modes[.Standard] = true
}

draw_search_controls :: proc(app: ^App, pad, top: f32, running: bool) -> f32 {
	s := &app.shared
	y := top
	if running {
		rl.GuiDisable()
	}
	rl.GuiLabel({pad, y, 110, 32}, C(.Search_Label))
	if rl.GuiTextBox({pad + 110, y, 640, 32}, cstring(&app.search_buf[0]), c.int(len(app.search_buf)), app.search_edit) {
		app.search_edit = !app.search_edit
	}
	tip(app, {pad, y, 750, 32}, .Tip_Search_Text)
	rl.GuiEnable() // the help is always reachable
	if rl.GuiButton({pad + 760, y, 180, 32}, C(.Btn_Search_Help)) {
		rl.OpenURL(SEARCH_HELP)
	}
	tip(app, {pad + 760, y, 180, 32}, .Tip_Search_Help)
	if running {
		rl.GuiDisable()
	}
	y += 46

	rl.GuiGroupBox({pad, y, 940, 56}, C(.Group_Search_Status))
	status_names := [Map_Status]Text{
		.Ranked = .Status_Ranked, .Approved = .Status_Approved, .Loved = .Status_Loved, .Qualified = .Status_Qualified,
		.Pending = .Status_Pending, .Wip = .Status_Wip, .Graveyard = .Status_Graveyard,
	}
	for st in Map_Status {
		rl.GuiCheckBox({pad + 16 + f32(int(st)) * 132, y + 20, 22, 22}, C(status_names[st]), &app.search_status[st])
	}
	tip(app, {pad, y - 8, 940, 64}, .Tip_Search_Status)
	y += 68

	rl.GuiGroupBox({pad, y, 940, 56}, C(.Group_Search_Modes))
	rl.GuiCheckBox({pad + 16, y + 20, 22, 22}, "osu!", &app.search_modes[.Standard])
	rl.GuiCheckBox({pad + 148, y + 20, 22, 22}, "Taiko", &app.search_modes[.Taiko])
	rl.GuiCheckBox({pad + 280, y + 20, 22, 22}, "Catch", &app.search_modes[.Catch])
	rl.GuiCheckBox({pad + 412, y + 20, 22, 22}, "Mania", &app.search_modes[.Mania])
	tip(app, {pad, y - 8, 940, 64}, .Tip_Search_Modes)
	y += 68

	check(app, pad, y, C(.No_Video), &app.grade_no_video, .Tip_No_Video)
	y += 40

	if rl.GuiButton({pad, y, 200, 36}, C(.Btn_Search)) {
		start_mirror_search(app)
	}
	tip(app, {pad, y, 200, 36}, .Tip_Search)
	rl.GuiEnable()

	if !running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad + 380, y, 120, 36}, C(.Btn_Cancel)) {
		sync.atomic_store(&s.cancel, true)
	}
	rl.GuiEnable()

	sync.lock(&s.mutex)
	missing := s.missing_kind == .Mirror_Search ? len(s.missing) : 0
	sync.unlock(&s.mutex)
	if running || missing == 0 {
		rl.GuiDisable()
	}
	label := missing > 0 ? CN(.Btn_Download_N, missing, missing) : C(.Btn_Download)
	if rl.GuiButton({pad + 640, y, 300, 36}, label) {
		app.confirm_dl = true
	}
	rl.GuiEnable()
	y += 52
	return y
}

start_mirror_search :: proc(app: ^App) {
	app.search_edit = false
	update_install(app)
	if !os.is_directory(songs_path(app)) {
		set_message(app, T(.Folder_Missing))
		return
	}
	if app.install_kind == .Lazer {
		app.info_box = .Lazer
		return
	}
	statuses := make([dynamic]string)
	for on, st in app.search_status {
		if on {
			append(&statuses, STATUS_API[st])
		}
	}
	modes := make([dynamic]string)
	for on, m in app.search_modes {
		if on {
			append(&modes, MODE_API[m])
		}
	}
	if len(statuses) == 0 || len(modes) == 0 {
		set_message(app, T(len(statuses) == 0 ? .Search_No_Status : .Search_No_Mode))
		delete(statuses)
		delete(modes)
		return
	}
	if len(modes) == len(osuclean.Game_Mode) {
		clear(&modes) // every mode: no filter
	}
	save_settings(app)
	app.job_kind = .Mirror_Search
	app.job_tab = c.int(Tab.Download)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	start_job({
		kind = .Mirror_Search, shared = &app.shared, songs = songs_path(app),
		query = strings.clone(string(cstring(&app.search_buf[0]))), statuses = statuses[:], modes = modes[:],
	})
}

run_mirror_search :: proc(job: ^Job) {
	s := job.shared
	q := mirror.Search_Query{text = job.query, statuses = job.statuses, modes = job.modes}

	status(s, T(.Db_Loading))
	db: osudb.Database
	defer osudb.destroy(&db)
	if db_path, found := osudb.find_database(job.songs, context.temp_allocator); found {
		db, _ = osudb.load(db_path)
	}
	local := grades.local_set_ids(job.songs, &db)
	defer delete(local)

	web.init()
	defer web.shutdown()
	found, already, video := 0, 0, 0
	size: i64
	loaded := 0
	shown := 0
	stopped := ""
	for page := 1; ; page += 1 {
		if sync.atomic_load(&s.cancel) {
			stopped = T(.Summary_Cancelled)
			break
		}
		status(s, TF(.Search_Page, page, found, format_bytes(i64(loaded))))
		sets, err, code, bytes := mirror.search_page(q, page, allocator = context.temp_allocator)
		loaded += bytes
		if err != .None {
			stopped = err == .Http ? TF(.Search_Failed_Http, page, code) : TF(.Search_Failed, page)
			break
		}
		for f in sets {
			found += 1
			if f.id in local {
				already += 1
				continue
			}
			append_missing(s, f.id)
			size += f.size
			if f.video {
				video += 1
			}
			if shown < SEARCH_MAX_LINES {
				shown += 1
				add_line(s, TF(.Search_Line, f.id, f.artist, f.title, f.creator, f.status, format_bytes(f.size)))
			}
		}
		n_missing := found - already
		sync.atomic_store(&s.done, n_missing)
		sync.atomic_store(&s.missing_bytes, size)
		free_all(context.temp_allocator)
		if len(sets) < mirror.SEARCH_PAGE_SIZE {
			break
		}
	}
	n_missing := found - already
	if n_missing > SEARCH_MAX_LINES {
		add_line(s, TF(.Db_More, n_missing - SEARCH_MAX_LINES))
	}
	sync.atomic_store(&s.missing_video, video)
	add_line(s, "")
	summary := TN(.Search_Summary, n_missing, found, already, n_missing, format_bytes(size))
	if stopped != "" {
		add_line(s, stopped)
		summary = fmt.tprintf("%s %s", stopped, summary)
	}
	add_line(s, summary)
	sync.guard(&s.mutex)
	set_text(&s.summary, summary)
	set_text(&s.current, "")

	append_missing :: proc(s: ^Shared, id: int) {
		sync.guard(&s.mutex)
		append(&s.missing, id)
	}
}

@(private = "file")
SEARCH_MAX_LINES :: 2000

@(private = "file")
status :: proc(s: ^Shared, text: string) {
	sync.guard(&s.mutex)
	set_text(&s.current, text)
}

// Asks before the search's sets are downloaded: how many, how big, and how
// much room the Songs drive has.
draw_dl_confirm :: proc(app: ^App) {
	s := &app.shared
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.4))
	sync.lock(&s.mutex)
	n := len(s.missing)
	sync.unlock(&s.mutex)
	size := sync.atomic_load(&s.missing_bytes)
	video := sync.atomic_load(&s.missing_video)
	free, free_ok := free_bytes(songs_path(app))
	note := ""
	if video > 0 {
		note = TF(app.grade_no_video ? .Dl_Confirm_No_Video : .Dl_Confirm_Video, video)
	}
	room := free_ok ? format_bytes(free) : "?"
	if free_ok && free < size + size / 10 {
		note = fmt.tprintf("%s%s", note, T(.Dl_Confirm_Low_Space))
	}
	msg := CN(.Dl_Confirm_Text, n, n, format_bytes(size), note, room)
	active: c.int
	res := rl.GuiMessageBox({WINDOW_W / 2 - 340, WINDOW_H / 2 - 150, 680, 300}, C(.Dl_Confirm_Title), msg, C(.Dl_Confirm_Buttons), &active)
	// raygui 5: the result is 1 for every button, the window's X included;
	// which one was pressed is in `active` (1 = download, 2 = cancel, 0 = X).
	// Only button 1 acts: cancel, X and Escape just close.
	switch {
	case res != 0 && active == 1:
		app.confirm_dl = false
		start_grades_download(app)
	case res != 0, rl.IsKeyPressed(.ESCAPE):
		app.confirm_dl = false
	}
}

@(private = "file")
free_bytes :: proc(path: string) -> (free: i64, ok: bool) {
	avail: win32.ULARGE_INTEGER
	w := win32.utf8_to_wstring(path, context.temp_allocator)
	if !win32.GetDiskFreeSpaceExW(w, &avail, nil, nil) {
		return
	}
	return i64(avail), true
}
