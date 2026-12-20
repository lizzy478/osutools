package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import rl "vendor:raylib"

import collectiondb "../collectiondb"
import grades "../grades"
import mirror "../mirror"
import osuclean "../osuclean"
import osudb "../osudb"
import web "../web"

// Download beatmaps, source "Collection": someone else's collection.db.
// Its collections name their maps by MD5 only: the check finds the MD5s that
// are not in osu!.db, asks the mirror for their sets and lists the sets to
// download. Taking a collection over writes only the maps that are there
// (in osu!.db, or downloaded and waiting in Songs as .osz).
// A map backup (map_backup.odin) loads here too: its sets are checked by id,
// and there is nothing to take over.

Import_View :: struct {
	path:    string, // the collection.db shown
	dir:     string, // where the last one came from: the file dialog opens there (ini: import_dir)
	db:      collectiondb.DB,
	loaded:  bool,
	on:      [dynamic]bool, // per collection: ticked
	scroll:  f32,          // first row shown in the list of collections
	confirm: bool,         // "overwrite collections of the same name?" is open
	clash:   string,       // their names, for the question
	is_backup: bool,       // the file is a map backup, not a collection.db
	backup:  Map_Backup,
}

@(private = "file")
IMP_ROW_H :: 26

@(private = "file")
IMP_LIST_H :: 6 * IMP_ROW_H + 8

// Reads a collection.db (from the file dialog or dropped onto the window) and
// shows the download tab's collection view.
load_import :: proc(app: ^App, path: string) {
	name := os.base(path)
	if b, ok := map_backup_load(path); ok {
		if len(b.sets) == 0 && len(b.md5s) == 0 {
			map_backup_destroy(&b)
			set_message(app, TF(.Imp_Empty_Backup, name))
			return
		}
		import_forget(app, path)
		v := &app.imp
		v.is_backup = true
		v.backup = b
		return
	}
	db: collectiondb.DB
	if collectiondb.load(path, &db) != .None || !all_md5s(&db) {
		collectiondb.destroy(&db)
		set_message(app, TF(.Imp_Not_Collection, name))
		return
	}
	if len(db.collections) == 0 {
		collectiondb.destroy(&db)
		set_message(app, TF(.Imp_Empty, name))
		return
	}
	import_forget(app, path)
	v := &app.imp
	v.db = db
	for _ in db.collections {
		append(&v.on, true)
	}
}

// Drops the file shown before and shows the download tab's collection view
// for the new one (path).
@(private = "file")
import_forget :: proc(app: ^App, path: string) {
	v := &app.imp
	if v.loaded {
		collectiondb.destroy(&v.db)
	}
	map_backup_destroy(&v.backup)
	v.is_backup = false
	delete(v.path)
	v.path = strings.clone(path)
	if !strings.equal_fold(os.dir(path), backups_dir()) {
		// a map backup opened from the backups stays out of the file dialog's memory
		delete(v.dir)
		v.dir = strings.clone(os.dir(path))
		save_settings(app)
	}
	v.loaded = true
	clear(&v.on)
	v.scroll = 0
	app.tab = c.int(Tab.Download)
	app.dl_source = c.int(Download_Source.Collection)
	set_message(app, "")
}

// every entry is an MD5 (32 hex digits): another file that happens to parse is not taken
@(private = "file")
all_md5s :: proc(db: ^collectiondb.DB) -> bool {
	for col in db.collections {
		for m in col.md5s {
			if !is_md5(m) {
				return false
			}
		}
	}
	return true
}

is_md5 :: proc(s: string) -> bool {
	if len(s) != 32 {
		return false
	}
	for ch in transmute([]u8)s {
		switch ch {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case:
			return false
		}
	}
	return true
}

// Windows' own "open file" dialog. Blocks until it is closed.
@(private = "file")
choose_import_file :: proc(app: ^App) {
	buf: [1024]u16
	start := ""
	if app.install_kind == .Stable {
		start = app.install_root
	}
	if app.imp.dir != "" && os.is_directory(app.imp.dir) {
		start = app.imp.dir
	}
	ofn := win.OPENFILENAMEW {
		lStructSize     = size_of(win.OPENFILENAMEW),
		hwndOwner       = win.HWND(rl.GetWindowHandle()),
		lpstrFilter     = win.utf8_to_wstring(T(.Imp_Filter), context.temp_allocator),
		lpstrFile       = raw_data(buf[:]),
		nMaxFile        = u32(len(buf)),
		lpstrInitialDir = start != "" ? win.utf8_to_wstring(start, context.temp_allocator) : nil,
		lpstrTitle      = win.utf8_to_wstring(T(.Imp_Dialog_Title), context.temp_allocator),
		Flags           = win.OFN_FILEMUSTEXIST | win.OFN_PATHMUSTEXIST | win.OFN_NOCHANGEDIR | win.OFN_HIDEREADONLY | win.OFN_EXPLORER,
	}
	if !win.GetOpenFileNameW(&ofn) {
		return // cancelled
	}
	path, err := win.wstring_to_utf8(win.wstring(raw_data(buf[:])), -1, context.temp_allocator)
	if err == nil && path != "" {
		load_import(app, path)
	}
}

draw_import_controls :: proc(app: ^App, pad, top: f32, running: bool) -> f32 {
	s := &app.shared
	v := &app.imp
	y := top
	if running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad, y, 220, 32}, C(.Btn_Imp_Choose)) {
		choose_import_file(app)
	}
	tip(app, {pad, y, 220, 32}, .Tip_Imp_Choose)
	maps := 0
	switch {
	case v.is_backup:
		rl.GuiLabel({pad + 236, y, 704, 32}, CF(.Imp_File_Backup, os.base(v.path), len(v.backup.sets) + len(v.backup.md5s)))
	case v.loaded:
		for col in v.db.collections {
			maps += len(col.md5s)
		}
		rl.GuiLabel({pad + 236, y, 500, 32}, CF(.Imp_File, os.base(v.path), len(v.db.collections), maps))
	case:
		rl.GuiLabel({pad + 236, y, 704, 32}, C(.Imp_No_File))
	}
	if !v.loaded || v.is_backup {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad + 760, y, 86, 32}, C(.Imp_All)) {
		for &on in v.on {
			on = true
		}
	}
	if rl.GuiButton({pad + 854, y, 86, 32}, C(.Imp_None)) {
		for &on in v.on {
			on = false
		}
	}
	if !running {
		rl.GuiEnable()
	}
	y += 44

	// the collections in the file, each with a tick
	area := rl.Rectangle{pad, y, 940, IMP_LIST_H}
	rl.GuiPanel(area, nil)
	if v.is_backup {
		b := &v.backup
		rl.GuiLabel({pad + 16, y + 10, 900, 22}, CF(.Imp_Backup_Date, b.date != "" ? b.date : "?"))
		rl.GuiLabel({pad + 16, y + 10 + IMP_ROW_H, 900, 22}, CN(.Imp_Backup_Sets, len(b.sets), len(b.sets)))
		if len(b.md5s) > 0 {
			rl.GuiLabel({pad + 16, y + 10 + 2 * IMP_ROW_H, 900, 22}, CN(.Imp_Backup_Md5s, len(b.md5s), len(b.md5s)))
		}
		rl.GuiLabel({pad + 16, y + 10 + 4 * IMP_ROW_H, 900, 22}, C(.Imp_Backup_Hint))
	} else if v.loaded {
		rows := len(v.db.collections)
		visible := int(IMP_LIST_H - 8) / IMP_ROW_H
		if !rl.GuiIsLocked() && rl.CheckCollisionPointRec(rl.GetMousePosition(), area) {
			v.scroll -= rl.GetMouseWheelMove() * 2
		}
		v.scroll = clamp(v.scroll, 0, f32(max(0, rows - visible)))
		first := int(v.scroll)
		for i in first ..< min(rows, first + visible) {
			col := v.db.collections[i]
			ry := y + 4 + f32(i - first) * IMP_ROW_H
			ui_font_note(&app.font, col.name)
			rl.GuiCheckBox({pad + 12, ry + 3, 20, 20}, CN(.Imp_Row, len(col.md5s), col.name, len(col.md5s)), &v.on[i])
		}
		if rows > visible {
			rl.GuiLabel({pad + 760, y + IMP_LIST_H - 28, 170, 22}, CF(.Imp_More, first + 1, min(rows, first + visible), rows))
		}
	} else {
		rl.GuiLabel({pad + 16, y + 10, 900, 22}, C(.Imp_List_Empty))
	}
	tip(app, area, v.is_backup ? .Tip_Imp_Backup : .Tip_Imp_List)
	y += IMP_LIST_H + 12

	check(app, pad, y, C(.No_Video), &app.grade_no_video, .Tip_No_Video)
	y += 40

	chosen := v.is_backup ? 1 : 0
	for on in v.on {
		if on {chosen += 1}
	}
	if running || !v.loaded || chosen == 0 {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad, y, 180, 36}, C(.Btn_Imp_Check)) {
		start_import_check(app)
	}
	tip(app, {pad, y, 180, 36}, .Tip_Imp_Check)
	rl.GuiEnable()

	if !running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad + 196, y, 120, 36}, C(.Btn_Cancel)) {
		sync.atomic_store(&s.cancel, true)
	}
	rl.GuiEnable()

	sync.lock(&s.mutex)
	missing := s.missing_kind == .Import_Check ? len(s.missing) : 0
	sync.unlock(&s.mutex)
	if running || missing == 0 {
		rl.GuiDisable()
	}
	label := missing > 0 ? CN(.Btn_Download_N, missing, missing) : C(.Btn_Download)
	if rl.GuiButton({pad + 332, y, 290, 36}, label) {
		app.confirm_dl = true
	}
	rl.GuiEnable()

	if running || !v.loaded || chosen == 0 || v.is_backup {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad + 638, y, 302, 36}, C(.Btn_Imp_Save)) {
		start_import_save(app, false)
	}
	tip(app, {pad + 638, y, 302, 36}, .Tip_Imp_Save)
	rl.GuiEnable()
	y += 52
	return y
}

// the MD5s of the ticked collections, each once
@(private = "file")
chosen_md5s :: proc(app: ^App) -> []string {
	seen := make(map[string]bool, context.temp_allocator)
	list := make([dynamic]string)
	for col, i in app.imp.db.collections {
		if !app.imp.on[i] {
			continue
		}
		for m in col.md5s {
			low := strings.to_lower(m, context.temp_allocator)
			if !seen[low] {
				seen[low] = true
				append(&list, strings.clone(low))
			}
		}
	}
	return list[:]
}

start_import_check :: proc(app: ^App) {
	update_install(app)
	if !os.is_directory(songs_path(app)) {
		set_message(app, T(.Folder_Missing))
		return
	}
	if app.install_kind == .Lazer {
		app.info_box = .Lazer
		return
	}
	job := Job{kind = .Import_Check, shared = &app.shared}
	if app.imp.is_backup {
		b := &app.imp.backup
		job.imp_backup = true
		job.set_ids = slice.clone(b.sets[:])
		md5s := make([]string, len(b.md5s))
		for m, i in b.md5s {
			md5s[i] = strings.clone(m)
		}
		job.imp_md5s = md5s
	} else {
		job.imp_md5s = chosen_md5s(app)
		if len(job.imp_md5s) == 0 {
			delete(job.imp_md5s)
			set_message(app, T(.Imp_Nothing_Chosen))
			return
		}
	}
	save_settings(app)
	app.job_kind = .Import_Check
	app.job_tab = c.int(Tab.Download)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	job.songs = songs_path(app)
	start_job(job)
}

// lines of missing sets shown at most (all of them can still be downloaded)
@(private = "file")
IMP_MAX_LINES :: 2000

run_import_check :: proc(job: ^Job) {
	if job.imp_backup {
		run_backup_check(job)
		return
	}
	s := job.shared
	imp_status(s, T(.Db_Loading))
	db: osudb.Database
	defer osudb.destroy(&db)
	if db_path, found := osudb.find_database(job.songs, context.temp_allocator); found {
		db, _ = osudb.load(db_path)
		note_osu_db(s, job.songs, db_path, &db)
	}
	have := make(map[string]bool, len(db.beatmaps))
	defer delete(have)
	defer for k in have {
		delete(k)
	}
	for bm in db.beatmaps {
		if bm.md5 != "" {
			have[strings.to_lower(bm.md5)] = true
		}
	}
	local := grades.local_set_ids(job.songs, &db)
	defer delete(local)
	waiting := waiting_sets(job.songs)
	defer delete(waiting)
	free_all(context.temp_allocator)

	need := make([dynamic]string)
	defer delete(need)
	for m in job.imp_md5s {
		if !have[m] {
			append(&need, m)
		}
	}
	sync.atomic_store(&s.total, len(need))

	set_of := make(map[string]int) // MD5 -> set, keys borrowed from job.imp_md5s or `names`
	defer delete(set_of)
	names := make([dynamic]string) // MD5s of sibling difficulties, owned
	defer {
		for n in names {
			delete(n)
		}
		delete(names)
	}
	asked := make(map[int]bool)
	defer delete(asked)
	missing := make([dynamic]int)
	defer delete(missing)
	size: i64
	video, shown := 0, 0
	failed := ""
	defer delete(failed)

	web.init()
	defer web.shutdown()
	checked := 0
	for m, i in need {
		if sync.atomic_load(&s.cancel) {
			break
		}
		sync.atomic_store(&s.done, i)
		defer free_all(context.temp_allocator)
		checked = i + 1
		if m in set_of {
			continue // a difficulty of a set asked about before
		}
		imp_status(s, TF(.Imp_Checking, i + 1, len(need)))
		id, err, code := mirror.lookup_md5(m)
		if err == .Not_Found {
			continue
		}
		if err != .None {
			failed = strings.clone(lookup_error(err, code))
			checked = i
			break
		}
		set_of[m] = id
		if asked[id] {
			continue
		}
		asked[id] = true
		info, serr, scode := mirror.get_set(id, allocator = context.temp_allocator)
		if serr != .None && serr != .Not_Found {
			failed = strings.clone(lookup_error(serr, scode))
			checked = i
			break
		}
		for sib in info.md5s {
			if sib not_in set_of {
				n := strings.clone(sib)
				append(&names, n)
				set_of[n] = id
			}
		}
		if local[id] {
			continue // in Songs, only not in this version
		}
		append(&missing, id)
		size += info.size
		if info.video {
			video += 1
		}
		if shown < IMP_MAX_LINES {
			shown += 1
			add_line(s, TF(.Imp_Line_Set, id, info.artist, info.title, info.creator, format_bytes(info.size)))
		}
	}
	sync.atomic_store(&s.done, checked)

	// what became of each MD5
	other, unknown, loaded := 0, 0, 0
	for m, i in need {
		if i >= checked {
			break
		}
		id, ok := set_of[m]
		switch {
		case !ok:         unknown += 1
		case waiting[id]: loaded += 1
		case local[id]:   other += 1
		}
	}

	{
		context.allocator = runtime.heap_allocator()
		sync.guard(&s.mutex)
		clear(&s.missing)
		append(&s.missing, ..missing[:])
		for m, id in set_of {
			if m not_in s.imp_set_of {
				s.imp_set_of[strings.clone(m)] = id
			}
		}
	}
	sync.atomic_store(&s.missing_bytes, size)
	sync.atomic_store(&s.missing_video, video)

	if shown < len(missing) {
		add_line(s, TN(.Imp_Lines_Cut, len(missing) - shown, len(missing) - shown))
	}
	add_line(s, "")
	add_line(s, TF(.Imp_Sum_Chosen, len(job.imp_md5s)))
	add_line(s, TF(.Imp_Sum_Local, len(job.imp_md5s) - len(need)))
	add_line(s, TF(.Imp_Sum_Missing, len(missing), format_bytes(size)))
	if loaded > 0 {
		add_line(s, TF(.Imp_Sum_Waiting, loaded))
	}
	if other > 0 {
		add_line(s, TF(.Imp_Sum_Other, other))
	}
	if unknown > 0 {
		add_line(s, TF(.Imp_Sum_Unknown, unknown))
	}
	if checked < len(need) {
		add_line(s, TF(.Imp_Sum_Unchecked, len(need) - checked))
	}

	summary: string
	switch {
	case failed != "":
		summary = TF(.Imp_Failed, failed)
	case sync.atomic_load(&s.cancel):
		summary = T(.Summary_Cancelled)
	case len(missing) == 0:
		summary = T(.Imp_Done_None)
	case:
		summary = TN(.Imp_Done, len(missing), len(missing), format_bytes(size))
	}
	if failed != "" {
		add_line(s, summary)
	}
	sync.guard(&s.mutex)
	set_text(&s.summary, summary)
	set_text(&s.current, "")
}

@(private = "file")
lookup_error :: proc(err: mirror.Lookup_Error, code: int) -> string {
	#partial switch err {
	case .Network: return T(.Imp_E_Network)
	case .Http:    return fmt.tprintf("HTTP %d", code)
	}
	return T(.Imp_E_Unreadable)
}

@(private = "file")
imp_status :: proc(s: ^Shared, text: string) {
	sync.guard(&s.mutex)
	set_text(&s.current, text)
}

// Takes the ticked collections over into osu!'s collection.db. Collections
// of the same name are only replaced after a question (overwrite = answered).
start_import_save :: proc(app: ^App, overwrite: bool) {
	v := &app.imp
	if app.install_kind != .Stable {
		set_message(app, T(.Col_No_Install))
		return
	}
	root := app.install_root
	if osuclean.osu_stable_running(root) {
		app.info_box = .Osu_Running_Collection
		return
	}
	db_path, found := osudb.find_database(songs_path(app), context.temp_allocator)
	if !found {
		set_message(app, T(.Col_No_Db))
		return
	}
	own := fmt.tprintf("%s\\collection.db", os.dir(db_path))
	if strings.equal_fold(own, v.path) {
		set_message(app, T(.Imp_Own_File))
		return
	}
	if !overwrite {
		// names that are there already: ask first
		mine: collectiondb.DB
		defer collectiondb.destroy(&mine)
		if os.exists(own) && collectiondb.load(own, &mine) == .None {
			b := strings.builder_make(context.temp_allocator)
			n := 0
			for col, i in v.db.collections {
				if v.on[i] && collectiondb.find(&mine, col.name) >= 0 {
					if n < 8 {
						fmt.sbprintf(&b, "%s\"%s\"", n > 0 ? ", " : "", col.name)
					}
					n += 1
				}
			}
			if n > 8 {
				fmt.sbprintf(&b, " (+%d)", n - 8)
			}
			if n > 0 {
				delete(v.clash)
				v.clash = strings.clone(strings.to_string(b))
				v.confirm = true
				return
			}
		}
	}

	names := make([dynamic]string)
	lists := make([dynamic][]string)
	for col, i in v.db.collections {
		if !v.on[i] {
			continue
		}
		append(&names, strings.clone(col.name))
		l := make([]string, len(col.md5s))
		for m, j in col.md5s {
			l[j] = strings.to_lower(m)
		}
		append(&lists, l)
	}
	app.job_kind = .Import_Save
	app.job_tab = c.int(Tab.Download)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	start_job({kind = .Import_Save, shared = &app.shared, songs = songs_path(app), root = strings.clone(root), imp_names = names[:], imp_lists = lists[:]})
}

draw_import_confirm :: proc(app: ^App) {
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.4))
	ui_font_note(&app.font, app.imp.clash)
	active: c.int
	res := rl.GuiMessageBox({WINDOW_W / 2 - 360, WINDOW_H / 2 - 120, 720, 240}, C(.Imp_Confirm_Title), CF(.Imp_Confirm_Text, app.imp.clash), C(.Imp_Confirm_Buttons), &active)
	// raygui 5: the result is 1 for every button, the window's X included;
	// which one was pressed is in `active` (1 = overwrite, 2 = cancel, 0 = X).
	// Only button 1 acts: cancel, X and Escape just close.
	switch {
	case res != 0 && active == 1:
		app.imp.confirm = false
		start_import_save(app, true)
	case res != 0, rl.IsKeyPressed(.ESCAPE):
		app.imp.confirm = false
	}
}

run_import_save :: proc(job: ^Job) {
	s := job.shared
	imp_status(s, T(.Db_Loading))
	have := make(map[string]bool)
	defer delete(have)
	{
		db: osudb.Database
		defer osudb.destroy(&db)
		if db_path, found := osudb.find_database(job.songs, context.temp_allocator); found {
			db, _ = osudb.load(db_path)
		}
		for bm in db.beatmaps {
			if bm.md5 != "" {
				have[strings.to_lower(bm.md5)] = true
			}
		}
	}
	defer for k in have {
		delete(k)
	}
	waiting := waiting_sets(job.songs)
	defer delete(waiting)

	any := false
	{
		context.allocator = runtime.heap_allocator()
		sync.guard(&s.mutex)
		clear_exports(s)
		for name, i in job.imp_names {
			list := job.imp_lists[i]
			e := Export{name = strings.clone(name)}
			for m in list {
				id, known := s.imp_set_of[m]
				if have[m] || (known && waiting[id]) {
					append(&e.md5s, strings.clone(m))
				}
			}
			kept := len(e.md5s)
			switch {
			case kept == 0:
				s_add_line(s, TF(.Imp_Line_None, name, len(list)))
				delete(e.name)
				delete(e.md5s)
				continue
			case kept < len(list):
				s_add_line(s, TF(.Imp_Line_Skipped, name, len(list) - kept, len(list)))
			}
			append(&s.exports, e)
			any = true
		}
	}
	if !any {
		sync.guard(&s.mutex)
		set_text(&s.summary, T(.Imp_Nothing_Saved))
		set_text(&s.current, "")
		return
	}
	run_collection_export(job)
	sync.guard(&s.mutex)
	clear_exports(s) // not a list of the Grades tab: its save button must not offer it
}

// Downloaded sets osu! has not imported yet: "<id>.osz" in Songs.
@(private = "file")
waiting_sets :: proc(songs: string) -> map[int]bool {
	waiting := make(map[int]bool)
	for name in waiting_osz(songs) {
		if id, ok := osuclean.set_id_from_folder(name[:len(name) - 4]); ok {
			waiting[id] = true
		}
	}
	return waiting
}

// The .osz files in Songs (temp allocated): osu! imports them on its next
// start (or F5 in song select) and deletes them then.
waiting_osz :: proc(songs: string) -> []string {
	list := make([dynamic]string, context.temp_allocator)
	if entries, ok := osuclean.list_dir(songs, context.temp_allocator); ok {
		for e in entries {
			if !e.is_dir && strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".osz") {
				append(&list, e.name)
			}
		}
	}
	return list[:]
}

// add_line for a caller that holds the mutex
@(private = "file")
s_add_line :: proc(s: ^Shared, text: string) {
	log_line(text)
	append(&s.lines, strings.clone_to_cstring(text, runtime.heap_allocator()))
}

// Import_Check of a map backup: the sets are known by id, so only the ones
// not in Songs are asked about (size, video, still there). Maps without a
// set id are looked up by MD5 first.
@(private = "file")
run_backup_check :: proc(job: ^Job) {
	s := job.shared
	imp_status(s, T(.Db_Loading))
	db: osudb.Database
	defer osudb.destroy(&db)
	if db_path, found := osudb.find_database(job.songs, context.temp_allocator); found {
		db, _ = osudb.load(db_path)
		note_osu_db(s, job.songs, db_path, &db)
	}
	have := make(map[string]bool, len(db.beatmaps))
	defer delete(have)
	defer for k in have {
		delete(k)
	}
	for bm in db.beatmaps {
		if bm.md5 != "" {
			have[strings.to_lower(bm.md5)] = true
		}
	}
	local := grades.local_set_ids(job.songs, &db) // osu!.db, folders and waiting .osz
	defer delete(local)
	free_all(context.temp_allocator)

	need_md5 := make([dynamic]string) // borrowed from job.imp_md5s
	defer delete(need_md5)
	for m in job.imp_md5s {
		if !have[m] {
			append(&need_md5, m)
		}
	}
	ask := make([dynamic]int) // sets not in Songs
	defer delete(ask)
	queued := make(map[int]bool)
	defer delete(queued)
	for id in job.set_ids {
		if !local[id] && !queued[id] {
			queued[id] = true
			append(&ask, id)
		}
	}
	sync.atomic_store(&s.total, len(need_md5) + len(ask))

	missing := make([dynamic]int)
	defer delete(missing)
	size: i64
	video, shown, gone, unknown := 0, 0, 0, 0
	failed := ""
	defer delete(failed)
	step := 0

	web.init()
	defer web.shutdown()
	// maps without a set id: which set are they in?
	md5_done := 0
	for m in need_md5 {
		if failed != "" || sync.atomic_load(&s.cancel) {
			break
		}
		defer free_all(context.temp_allocator)
		sync.atomic_store(&s.done, step)
		imp_status(s, TF(.Imp_Checking, md5_done + 1, len(need_md5)))
		id, err, code := mirror.lookup_md5(m)
		switch {
		case err == .Not_Found:
			unknown += 1
		case err != .None:
			failed = strings.clone(lookup_error(err, code)) // stops the loop
		case !local[id] && !queued[id]:
			queued[id] = true
			append(&ask, id)
			sync.atomic_add(&s.total, 1)
		}
		if failed == "" {
			md5_done += 1
			step += 1
		}
	}
	// the sets not in Songs
	asked := 0
	for id in ask {
		if failed != "" || sync.atomic_load(&s.cancel) {
			break
		}
		defer free_all(context.temp_allocator)
		sync.atomic_store(&s.done, step)
		imp_status(s, TF(.Imp_Checking_Set, asked + 1, len(ask)))
		info, err, code := mirror.get_set(id, allocator = context.temp_allocator)
		if err == .Not_Found {
			gone += 1
			asked += 1
			step += 1
			continue
		}
		if err != .None {
			failed = strings.clone(lookup_error(err, code))
			break
		}
		asked += 1
		step += 1
		append(&missing, id)
		size += info.size
		if info.video {
			video += 1
		}
		if shown < IMP_MAX_LINES {
			shown += 1
			add_line(s, TF(.Imp_Line_Set, id, info.artist, info.title, info.creator, format_bytes(info.size)))
		}
	}
	sync.atomic_store(&s.done, step)

	{
		sync.guard(&s.mutex)
		clear(&s.missing)
		append(&s.missing, ..missing[:])
	}
	sync.atomic_store(&s.missing_bytes, size)
	sync.atomic_store(&s.missing_video, video)

	if shown < len(missing) {
		add_line(s, TN(.Imp_Lines_Cut, len(missing) - shown, len(missing) - shown))
	}
	add_line(s, "")
	add_line(s, TF(.Imp_Sum_Backup, len(job.set_ids) + len(job.imp_md5s)))
	there := len(job.imp_md5s) - len(need_md5)
	for id in job.set_ids {
		if local[id] {
			there += 1
		}
	}
	add_line(s, TF(.Imp_Sum_Local, there))
	add_line(s, TF(.Imp_Sum_Missing, len(missing), format_bytes(size)))
	if gone > 0 {
		add_line(s, TF(.Imp_Sum_Gone, gone))
	}
	if unknown > 0 {
		add_line(s, TF(.Imp_Sum_Unknown, unknown))
	}
	if left := len(need_md5) - md5_done + len(ask) - asked; left > 0 {
		add_line(s, TF(.Imp_Sum_Unchecked, left))
	}

	summary: string
	switch {
	case failed != "":
		summary = TF(.Imp_Failed, failed)
	case sync.atomic_load(&s.cancel):
		summary = T(.Summary_Cancelled)
	case len(missing) == 0:
		summary = T(.Imp_Done_None_Backup)
	case:
		summary = TN(.Imp_Done_Backup, len(missing), len(missing), format_bytes(size))
	}
	if failed != "" {
		add_line(s, summary)
	}
	sync.guard(&s.mutex)
	set_text(&s.summary, summary)
	set_text(&s.current, "")
}
