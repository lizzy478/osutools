package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import rl "vendor:raylib"
import win "core:sys/windows"

import config "../config"
import dbcheck "../dbcheck"
import osuclean "../osuclean"
import safefile "../safefile"

// Backups in <data folder>\backups: the copies safefile makes before it
// replaces osu!.db or collection.db ("osu! 2026-12-14 16-46-21.db"), and
// full backups made here ("osu! files 2026-12-14 17-10-00\") and map
// backups ("all maps 2026-12-20 09-15-00.txt", see map_backup.odin).
// Deleting moves them to the Recycle Bin.

FULL_BACKUP :: "osu! files"
KEEP_NEWEST :: 3

Backup_Entry :: struct {
	name:   string, // file or folder name in backups
	kind:   string, // what it is a copy of: "osu!.db", "collection.db", "osu! files", "all maps.txt"
	when_:  string, // "2026-12-14 16:46"
	size:   i64,
	is_dir: bool,
}

Backups_View :: struct {
	open:    bool,
	entries: [dynamic]Backup_Entry, // newest first, heap
	labels:  [dynamic]cstring,
	scroll:  c.int,
	active:  c.int,
	focus:   c.int,
	message: string,
	restore: Restore_View, // the restore dialog on top of this one
	auto_now, auto_maps, auto_prune: bool,
	restore_test: bool, // test hook: open the restore dialog for the selected entry // test hooks: press "back up now", then "keep newest"
}

backups_dir :: proc(allocator := context.temp_allocator) -> string {
	dir := config.data_dir()
	defer delete(dir)
	return fmt.aprintf("%s\\backups", dir, allocator = allocator)
}

open_backups :: proc(app: ^App) {
	app.backups.open = true
	app.backups.active = -1
	app.backups.scroll = 0
	backups_set_message(app, "")
	reload_backups(app)
}

// Name "<stem> YYYY-MM-DD HH-MM-SS[.ext]" -> kind "<stem>[.ext]" and the time.
@(private = "file")
split_backup_name :: proc(name: string, is_dir: bool) -> (kind, when_: string, ok: bool) {
	base, ext := name, ""
	if !is_dir {
		if dot := strings.last_index_byte(name, '.'); dot > 0 {
			base, ext = name[:dot], name[dot:]
		}
	}
	if len(base) < 21 || base[len(base) - 20] != ' ' {
		return
	}
	stamp := base[len(base) - 19:] // YYYY-MM-DD HH-MM-SS
	if stamp[4] != '-' || stamp[10] != ' ' || stamp[13] != '-' {
		return
	}
	kind = strings.concatenate({base[:len(base) - 20], ext}, context.temp_allocator)
	when_ = fmt.tprintf("%s %s:%s", stamp[:10], stamp[11:13], stamp[14:16])
	return kind, when_, true
}

// Opens a folder in Explorer. (raylib's OpenURL does not open local paths.)
open_folder :: proc(dir: string) {
	win.ShellExecuteW(nil, win.L("open"), win.utf8_to_wstring(dir, context.temp_allocator), nil, nil, win.SW_SHOWNORMAL)
}

reload_backups :: proc(app: ^App) {
	context.allocator = runtime.heap_allocator()
	v := &app.backups
	for e in v.entries {
		delete(e.name)
		delete(e.kind)
		delete(e.when_)
	}
	clear(&v.entries)
	for l in v.labels {
		delete(l)
	}
	clear(&v.labels)

	dir := backups_dir()
	list, ok := osuclean.list_dir(dir, context.temp_allocator)
	if !ok {
		return
	}
	for e in list {
		kind, when_, named := split_backup_name(e.name, e.is_dir)
		if !named {
			continue // not ours
		}
		path := fmt.tprintf("%s\\%s", dir, e.name)
		size: i64
		if e.is_dir {
			size = tree_size(path)
		} else {
			size, _ = osuclean.file_size(path)
		}
		append(&v.entries, Backup_Entry{strings.clone(e.name), strings.clone(kind), strings.clone(when_), size, e.is_dir})
	}
	slice.sort_by(v.entries[:], proc(a, b: Backup_Entry) -> bool {
		if a.when_ != b.when_ {
			return a.when_ > b.when_
		}
		return a.name > b.name
	})
	for e in v.entries {
		kind := e.kind
		switch e.kind {
		case FULL_BACKUP:     kind = T(.Bk_Full)
		case MAP_BACKUP_KIND: kind = T(.Bk_Maps)
		}
		append(&v.labels, strings.clone_to_cstring(fmt.tprintf("%s   ·   %s   ·   %s", e.when_, kind, format_bytes(e.size))))
	}
	if v.active >= c.int(len(v.entries)) {
		v.active = -1
	}
}

@(private = "file")
tree_size :: proc(dir: string) -> (total: i64) {
	list, ok := osuclean.list_dir(dir, context.temp_allocator)
	if !ok {
		return
	}
	for e in list {
		path := fmt.tprintf("%s\\%s", dir, e.name)
		if e.is_dir {
			total += tree_size(path)
		} else {
			n, _ := osuclean.file_size(path)
			total += n
		}
	}
	return
}

backups_set_message :: proc(app: ^App, text: string) {
	delete(app.backups.message, runtime.heap_allocator())
	app.backups.message = strings.clone(text, runtime.heap_allocator())
}

// Copies osu!'s own files and osutools' settings and scan cache into a new
// dated folder. Returns the folder and how many files went in.
make_full_backup :: proc(app: ^App) -> (folder: string, files: int, ok: bool) {
	osu_dir, found := osu_folder(app)
	if !found {
		return "", 0, false
	}
	folder = fmt.tprintf("%s\\%s %s", backups_dir(), FULL_BACKUP, safefile.now_stamp())
	if os.make_directory_all(folder) != nil {
		return folder, 0, false
	}
	copy_one :: proc(from, to_dir: string) -> bool {
		if !os.is_file(from) {
			return false
		}
		to := fmt.tprintf("%s\\%s", to_dir, os.base(from))
		return bool(win.CopyFileW(win.utf8_to_wstring(from, context.temp_allocator), win.utf8_to_wstring(to, context.temp_allocator), true))
	}
	// osu!'s databases and settings (osu!.<user>.cfg too)
	if entries, lok := osuclean.list_dir(osu_dir, context.temp_allocator); lok {
		for e in entries {
			lower := strings.to_lower(e.name, context.temp_allocator)
			if e.is_dir {
				continue
			}
			if lower == "osu!.db" || lower == "collection.db" || lower == "scores.db" || (strings.has_prefix(lower, "osu!.") && strings.has_suffix(lower, ".cfg")) {
				if copy_one(fmt.tprintf("%s\\%s", osu_dir, e.name), folder) {
					files += 1
				}
			}
		}
	}
	// the replays of your local scores, and the chat logs osu! writes when
	// "Log private messages" is on (the folder appears with the first one)
	for sub in ([]string{"Data\\r", "Chat"}) {
		from := fmt.tprintf("%s\\%s", osu_dir, sub)
		if !os.is_dir(from) {
			continue
		}
		to := fmt.tprintf("%s\\%s", folder, sub) // same place as in osu!'s folder
		os.make_directory_all(to)
		if entries, lok := osuclean.list_dir(from, context.temp_allocator); lok {
			for e in entries {
				if !e.is_dir && copy_one(fmt.tprintf("%s\\%s", from, e.name), to) {
					files += 1
				}
			}
		}
	}
	// osutools' own settings and the scans that take long to redo (grades,
	// online check); score_cache.txt is left out, it is rebuilt from the
	// .osu files in about a minute
	data := config.data_dir()
	defer delete(data)
	if entries, lok := osuclean.list_dir(data, context.temp_allocator); lok {
		to := fmt.tprintf("%s\\osutools", folder)
		os.make_directory_all(to)
		for e in entries {
			lower := strings.to_lower(e.name, context.temp_allocator)
			keep := strings.has_suffix(lower, ".ini") ||
				(strings.has_prefix(lower, "grades_") && strings.has_suffix(lower, ".json")) ||
				lower == dbcheck.ONLINE_CACHE_FILE
			if !e.is_dir && keep {
				if copy_one(fmt.tprintf("%s\\%s", data, e.name), to) {
					files += 1
				}
			}
		}
	}
	return folder, files, files > 0
}

// Moves the given backups to the Recycle Bin.
@(private = "file")
recycle_backups :: proc(app: ^App, names: []string) -> bool {
	dir := backups_dir()
	paths := make([dynamic]string, context.temp_allocator)
	for n in names {
		append(&paths, fmt.tprintf("%s\\%s", dir, n))
	}
	return len(paths) == 0 || osuclean.recycle_paths(paths[:])
}

// The backups past the newest KEEP_NEWEST of each kind. Map backups are
// left out: an older one may hold sets the newer ones lack.
@(private = "file")
old_backups :: proc(app: ^App) -> (names: [dynamic]string, size: i64) {
	names = make([dynamic]string, context.temp_allocator)
	seen := make(map[string]int, context.temp_allocator)
	for e in app.backups.entries { // newest first
		if e.kind == MAP_BACKUP_KIND {
			continue
		}
		seen[e.kind] += 1
		if seen[e.kind] > KEEP_NEWEST {
			append(&names, e.name)
			size += e.size
		}
	}
	return
}

draw_backups :: proc(app: ^App) {
	v := &app.backups
	restore_before := v.restore.open
	if restore_before {
		rl.GuiLock() // the restore dialog on top takes the input
	}
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.45))
	w, h: f32 = 940, 600
	x, y := (f32(WINDOW_W) - w) / 2, (f32(WINDOW_H) - h) / 2
	rl.GuiPanel({x, y, w, h}, C(.Bk_Title))
	dir := backups_dir()
	rl.GuiLabel({x + 24, y + 40, w - 48, 20}, CF(.Bk_Folder, dir))
	rl.GuiLabel({x + 24, y + 62, w - 48, 20}, C(.Bk_Intro))

	by := y + 92
	now := rl.GuiButton({x + 24, by, 250, 34}, C(.Bk_Now))
	prune_test := false
	if v.auto_now {
		v.auto_now = false
		now = true
	} else if v.auto_prune {
		v.auto_prune = false
		prune_test = true
	}
	if now {
		folder, n, ok := make_full_backup(app)
		running := osuclean.osu_stable_running(app.install_kind == .Stable ? app.install_root : "")
		switch {
		case !ok:
			backups_set_message(app, T(.Bk_Failed))
		case running:
			backups_set_message(app, TN(.Bk_Done_Running, n, n, os.base(folder)))
		case:
			backups_set_message(app, TN(.Bk_Done, n, n, os.base(folder)))
		}
		reload_backups(app)
	}
	tip(app, {x + 24, by, 250, 34}, .Tip_Bk_Now)
	maps := rl.GuiButton({x + 290, by, 200, 34}, C(.Bk_Maps_Now))
	if v.auto_maps {
		v.auto_maps = false
		maps = true
	}
	if maps {
		path, sets, md5s, ok := make_map_backup(app)
		switch {
		case !ok:
			backups_set_message(app, T(.Bk_Maps_Failed))
		case md5s > 0:
			backups_set_message(app, fmt.tprintf("%s\n%s", TN(.Bk_Maps_Done, sets, sets, os.base(path)), TN(.Bk_Maps_No_Id, md5s, md5s)))
		case:
			backups_set_message(app, TN(.Bk_Maps_Done, sets, sets, os.base(path)))
		}
		reload_backups(app)
	}
	tip(app, {x + 290, by, 200, 34}, .Tip_Bk_Maps_Now)
	has_sel := v.active >= 0 && v.active < c.int(len(v.entries))
	if !has_sel {
		rl.GuiDisable()
	}
	if rl.GuiButton({x + 506, by, 250, 34}, C(.Bk_Restore)) || (v.restore_test && has_sel) {
		v.restore_test = false
		e := v.entries[v.active]
		if e.kind == MAP_BACKUP_KIND {
			// sets are downloaded, not files copied back: the collection import does that
			path := fmt.tprintf("%s\\%s", dir, e.name)
			v.open = false
			app.back_to_settings = false // to the download tab, not back to the settings
			load_import(app, path)
		} else {
			open_restore(app, e)
		}
	}
	tip(app, {x + 506, by, 250, 34}, .Tip_Bk_Restore)
	rl.GuiEnable()
	if rl.GuiButton({x + w - 168, by, 144, 34}, C(.Data_Open)) {
		os.make_directory_all(dir)
		open_folder(dir)
	}

	ly := by + 46
	list_h := h - (ly - y) - 210 // room for a message of up to three lines
	if len(v.labels) == 0 {
		rl.GuiPanel({x + 24, ly, w - 48, list_h}, nil)
		rl.GuiLabel({x + 40, ly + 10, w - 80, 22}, C(.Bk_None))
	} else {
		rl.GuiListViewEx({x + 24, ly, w - 48, list_h}, raw_data(v.labels), c.int(len(v.labels)), &v.scroll, &v.active, &v.focus)
	}

	total: i64
	for e in v.entries {
		total += e.size
	}
	ry := ly + list_h + 8
	rl.GuiLabel({x + 24, ry, w - 48, 20}, CN(.Bk_Total, len(v.entries), len(v.entries), format_bytes(total)))

	ry += 30
	if !has_sel {
		rl.GuiDisable()
	}
	if rl.GuiButton({x + 24, ry, 300, 34}, C(.Bk_Delete)) {
		name := v.entries[v.active].name
		if recycle_backups(app, {name}) {
			backups_set_message(app, TN(.Bk_Deleted, 1, 1))
		} else {
			backups_set_message(app, T(.Bk_Delete_Failed))
		}
		v.active = -1
		reload_backups(app)
	}
	rl.GuiEnable()
	old, old_size := old_backups(app)
	if len(old) == 0 {
		rl.GuiDisable()
	}
	label := len(old) > 0 ? CF(.Bk_Prune_N, KEEP_NEWEST, len(old), format_bytes(old_size)) : CF(.Bk_Prune, KEEP_NEWEST)
	if rl.GuiButton({x + 340, ry, w - 364, 34}, label) || (prune_test && len(old) > 0) {
		if recycle_backups(app, old[:]) {
			backups_set_message(app, TN(.Bk_Deleted, len(old), len(old)))
		} else {
			backups_set_message(app, T(.Bk_Delete_Failed))
		}
		v.active = -1
		reload_backups(app)
	}
	tip(app, {x + 340, ry, w - 364, 34}, .Tip_Bk_Prune)
	rl.GuiEnable()

	// a restore's message may take a few lines
	lines := strings.split_lines(v.message, context.temp_allocator)
	for line, i in lines {
		rl.GuiLabel({x + 24, y + h - 128 + f32(i) * 20, w - 48, 20}, fmt.ctprintf("%s", line))
	}
	if rl.GuiButton({x + w - 144, y + h - 50, 120, 34}, C(.Btn_Ok)) || (!v.restore.open && rl.IsKeyPressed(.ESCAPE)) {
		v.open = false
	}
	if v.restore.open {
		// opened by this frame's click: no input for it until the next frame
		if restore_before {
			rl.GuiUnlock()
		} else {
			rl.GuiLock()
		}
		draw_restore(app)
		rl.GuiUnlock()
	}
}
