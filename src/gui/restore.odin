package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import rl "vendor:raylib"
import win "core:sys/windows"

import collectiondb "../collectiondb"
import config "../config"
import osuclean "../osuclean"
import osudb "../osudb"
import safefile "../safefile"

// Restoring a backup: one file (a copy safefile made) or chosen parts of a
// full backup. Every file that is replaced goes through safefile.replace, so
// it is checked first and the current file becomes a backup itself; replays
// are only added, never overwritten. osu! must be closed. osutools' own
// settings and scan cache are left out on purpose (user decision).

Part_Kind :: enum {
	Osu_Db,
	Collection_Db,
	Scores_Db,
	Settings, // osu!.cfg, osu!.<user>.cfg
	Replays,  // Data\r: only the missing ones are copied back
	Chat,     // Chat: osu!'s chat logs, likewise only the missing ones
}

Restore_Part :: struct {
	kind:    Part_Kind,
	sources: [dynamic]string, // files in the backup
	targets: [dynamic]string, // where they go in the osu! folder
	label:   string,
	on:      bool,
	usable:  bool, // replays: false when none is missing
}

Restore_View :: struct {
	open:     bool,
	name:     string, // the backup's name in the list
	parts:    [dynamic]Restore_Part,
	auto_yes: bool, // test hook: press "Restore" at once
}

@(private = "file")
restore_clear :: proc(v: ^Restore_View) {
	context.allocator = runtime.heap_allocator()
	for p in v.parts {
		for s in p.sources {
			delete(s)
		}
		for t in p.targets {
			delete(t)
		}
		delete(p.sources)
		delete(p.targets)
		delete(p.label)
	}
	clear(&v.parts)
	delete(v.name)
	v.name = ""
}

// Opens the restore dialog for one entry of the backups list.
open_restore :: proc(app: ^App, e: Backup_Entry) {
	context.allocator = runtime.heap_allocator()
	v := &app.backups.restore
	restore_clear(v)
	osu_dir, found := osu_folder(app)
	if !found {
		backups_set_message(app, T(.Bk_Restore_No_Osu))
		return
	}
	src := fmt.tprintf("%s\\%s", backups_dir(), e.name)
	v.name = strings.clone(e.name)

	add_file :: proc(v: ^Restore_View, kind: Part_Kind, from, to: string) {
		for &p in v.parts {
			if p.kind == kind {
				append(&p.sources, strings.clone(from))
				append(&p.targets, strings.clone(to))
				return
			}
		}
		p := Restore_Part{kind = kind, on = true, usable = true}
		append(&p.sources, strings.clone(from))
		append(&p.targets, strings.clone(to))
		append(&v.parts, p)
	}
	if !e.is_dir {
		kind, ok := part_of(e.kind)
		if !ok {
			backups_set_message(app, T(.Bk_Restore_Unknown))
			restore_clear(v)
			return
		}
		add_file(v, kind, src, fmt.tprintf("%s\\%s", osu_dir, e.kind))
	} else {
		if list, ok := osuclean.list_dir(src, context.temp_allocator); ok {
			for f in list {
				if f.is_dir {
					continue
				}
				if kind, known := part_of(strings.to_lower(f.name, context.temp_allocator)); known {
					add_file(v, kind, fmt.tprintf("%s\\%s", src, f.name), fmt.tprintf("%s\\%s", osu_dir, f.name))
				}
			}
		}
		add_missing_part(v, .Replays, src, osu_dir, "Data\\r")
		add_missing_part(v, .Chat, src, osu_dir, "Chat")
	}
	if len(v.parts) == 0 {
		backups_set_message(app, T(.Bk_Restore_Empty))
		restore_clear(v)
		return
	}
	// file parts: what the backup holds against what osu! has now
	for &p in v.parts {
		if p.kind == .Replays || p.kind == .Chat {
			continue
		}
		names := make([dynamic]string, context.temp_allocator)
		for t in p.targets {
			append(&names, os.base(t))
		}
		size: i64
		for s in p.sources {
			n, _ := osuclean.file_size(s)
			size += n
		}
		now := T(.Bk_Part_Missing)
		if len(p.targets) == 1 && os.is_file(p.targets[0]) {
			n, _ := osuclean.file_size(p.targets[0])
			now = TF(.Bk_Part_Now, format_bytes(n), local_time_text(osuclean.last_write(p.targets[0])))
		} else if len(p.targets) > 1 {
			now = ""
		}
		label := TF(.Bk_Part_File, format_bytes(size), now)
		if p.kind == .Settings { // several files may hide behind one box
			label = fmt.tprintf("%s   ·   %s", strings.join(names[:], ", ", context.temp_allocator), label)
		}
		p.label = strings.clone(label)
	}
	v.open = true
}

@(private = "file")
part_of :: proc(kind: string) -> (Part_Kind, bool) {
	switch {
	case kind == "osu!.db":
		return .Osu_Db, true
	case kind == "collection.db":
		return .Collection_Db, true
	case kind == "scores.db":
		return .Scores_Db, true
	case strings.has_prefix(kind, "osu!.") && strings.has_suffix(kind, ".cfg"):
		return .Settings, true
	}
	return .Osu_Db, false
}

// "2026-12-15 10:12" on the user's clock, from FILETIME ticks.
@(private = "file")
local_time_text :: proc(ticks: i64) -> string {
	if ticks <= 0 {
		return "?"
	}
	ft := win.FILETIME{dwLowDateTime = u32(ticks), dwHighDateTime = u32(ticks >> 32)}
	utc, local: win.SYSTEMTIME
	if !win.FileTimeToSystemTime(&ft, &utc) || !win.SystemTimeToTzSpecificLocalTime(nil, &utc, &local) {
		return "?"
	}
	return fmt.tprintf("%d-%02d-%02d %02d:%02d", local.year, local.month, local.day, local.hour, local.minute)
}

draw_restore :: proc(app: ^App) {
	v := &app.backups.restore
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.35))
	w := f32(760)
	h := f32(230 + 40 * len(v.parts))
	x, y := (f32(WINDOW_W) - w) / 2, (f32(WINDOW_H) - h) / 2
	rl.GuiPanel({x, y, w, h}, C(.Bk_Restore_Title))
	rl.GuiLabel({x + 24, y + 40, w - 48, 20}, CF(.Bk_Restore_From, v.name))
	rl.GuiLabel({x + 24, y + 64, w - 48, 20}, C(.Bk_Restore_Intro))
	rl.GuiLabel({x + 24, y + 86, w - 48, 20}, C(.Bk_Restore_Intro2))

	py := y + 122
	names := [Part_Kind]Text{.Osu_Db = .Bk_Part_Osu_Db, .Collection_Db = .Bk_Part_Collection, .Scores_Db = .Bk_Part_Scores, .Settings = .Bk_Part_Settings, .Replays = .Bk_Part_Replays_Name, .Chat = .Bk_Part_Chat_Name}
	any_on := false
	for &p in v.parts {
		if !p.usable {
			rl.GuiDisable()
			p.on = false
		}
		rl.GuiCheckBox({x + 24, py, 22, 22}, C(names[p.kind]), &p.on)
		rl.GuiLabel({x + 220, py, w - 244, 22}, fmt.ctprintf("%s", p.label))
		rl.GuiEnable()
		any_on ||= p.on
		py += 40
	}

	by := y + h - 54
	if !any_on {
		rl.GuiDisable()
	}
	go := rl.GuiButton({x + 24, by, 260, 34}, C(.Bk_Restore_Go))
	rl.GuiEnable()
	if v.auto_yes && any_on {
		v.auto_yes = false
		go = true
	}
	if go {
		perform_restore(app)
		return
	}
	if rl.GuiButton({x + w - 144, by, 120, 34}, C(.Btn_Cancel)) || rl.IsKeyPressed(.ESCAPE) {
		v.open = false
		restore_clear(v)
	}
}

@(private = "file")
perform_restore :: proc(app: ^App) {
	v := &app.backups.restore
	if !osu_closed_for_db(app) {
		return // the info box says why; the dialog stays open
	}
	data_dir := config.data_dir()
	defer delete(data_dir)
	root := app.install_kind == .Stable ? app.install_root : ""
	done := make([dynamic]string, context.temp_allocator)
	same := make([dynamic]string, context.temp_allocator)
	failed := make([dynamic]string, context.temp_allocator)
	replays_added, chats_added := 0, 0
	for p in v.parts {
		if !p.on {
			continue
		}
		if p.kind == .Replays || p.kind == .Chat {
			for s, i in p.sources {
				os.make_directory_all(os.dir(p.targets[i]))
				// true: never overwrite a replay or chat log that is there
				if win.CopyFileW(win.utf8_to_wstring(s, context.temp_allocator), win.utf8_to_wstring(p.targets[i], context.temp_allocator), true) {
					if p.kind == .Replays {
						replays_added += 1
					} else {
						chats_added += 1
					}
				} else {
					append(&failed, os.base(s))
				}
			}
			continue
		}
		for s, i in p.sources {
			target := p.targets[i]
			data, err := os.read_entire_file(s, context.temp_allocator)
			if err != nil {
				append(&failed, os.base(target))
				continue
			}
			// the same as now: nothing to do, and no needless backup of it
			if current, cerr := os.read_entire_file(target, context.temp_allocator); cerr == nil && string(current) == string(data) {
				append(&same, os.base(target))
				continue
			}
			verify: safefile.Verify_Proc
			switch p.kind {
			case .Osu_Db:        verify = verify_osu_db
			case .Collection_Db: verify = verify_collection
			case .Scores_Db:     verify = verify_scores
			case .Settings, .Replays, .Chat:
			}
			backup, serr := safefile.replace(target, data, safefile.stamp(target), data_dir, backups_dir(), root, verify, nil, context.temp_allocator)
			_ = backup
			if serr != .None {
				append(&failed, fmt.tprintf("%s (%s)", os.base(target), restore_error_text(serr)))
				continue
			}
			append(&done, os.base(target))
		}
	}

	msg := len(done) > 0 ? TF(.Bk_Restored, strings.join(done[:], ", ", context.temp_allocator)) : ""
	if len(same) > 0 {
		msg = fmt.tprintf("%s%s%s", msg, msg != "" ? "\n" : "", TF(.Bk_Restore_Same, strings.join(same[:], ", ", context.temp_allocator)))
	}
	if replays_added > 0 {
		msg = fmt.tprintf("%s%s%s", msg, msg != "" ? "\n" : "", TN(.Bk_Replays_Added, replays_added, replays_added))
	}
	if chats_added > 0 {
		msg = fmt.tprintf("%s%s%s", msg, msg != "" ? "\n" : "", TN(.Bk_Chats_Added, chats_added, chats_added))
	}
	if len(failed) > 0 {
		msg = fmt.tprintf("%s%s%s", msg, msg != "" ? "\n" : "", TF(.Bk_Restore_Failed, strings.join(failed[:], ", ", context.temp_allocator)))
	}
	if msg == "" {
		msg = T(.Bk_Restore_Nothing)
	}
	backups_set_message(app, msg)
	v.open = false
	restore_clear(v)
	app.backups.active = -1
	reload_backups(app)
}

@(private = "file")
verify_osu_db :: proc(data: []byte, user: rawptr) -> bool {
	// temp: the database would own `data`, which safefile read into temp memory
	_, err := osudb.parse(data, context.temp_allocator)
	return err == .None
}

@(private = "file")
verify_collection :: proc(data: []byte, user: rawptr) -> bool {
	db: collectiondb.DB
	defer collectiondb.destroy(&db)
	return collectiondb.parse(data, &db) == .None
}

@(private = "file")
verify_scores :: proc(data: []byte, user: rawptr) -> bool {
	_, _, ok := osudb.check_scores(data)
	return ok
}

// The osu! folder to back up or restore into. Found by osu!.db, else (osu!.db
// was put aside to let osu! rebuild it, or is lost) the known osu!stable
// folder, else the Songs folder's parent if it holds other files of osu!.
osu_folder :: proc(app: ^App) -> (dir: string, ok: bool) {
	parent := os.dir(songs_path(app))
	if os.is_file(fmt.tprintf("%s\\osu!.db", parent)) {
		return parent, true
	}
	if app.install_kind == .Stable && app.install_root != "" {
		return app.install_root, true
	}
	for name in ([]string{"osu!.exe", "scores.db", "collection.db"}) {
		if os.is_file(fmt.tprintf("%s\\%s", parent, name)) {
			return parent, true
		}
	}
	// last: wherever find_database looks (the default place)
	if db_path, found := osudb.find_database(songs_path(app), context.temp_allocator); found {
		return os.dir(db_path), true
	}
	return "", false
}

@(private = "file")
restore_error_text :: proc(e: safefile.Error) -> string {
	#partial switch e {
	case .Osu_Running:
		return T(.Bk_Err_Running)
	case .Verify_Failed:
		return T(.Bk_Err_Verify) // the backup's file does not read as a valid file of its kind
	case .Backup_Failed:
		return T(.Bk_Err_Backup)
	}
	return T(.Bk_Err_Write)
}

// A part of files that are only added: the ones in the backup's <sub> folder
// that osu! does not have (any more). Never overwrites.
@(private = "file")
add_missing_part :: proc(v: ^Restore_View, kind: Part_Kind, src, osu_dir, sub: string) {
	from := fmt.tprintf("%s\\%s", src, sub)
	list, ok := osuclean.list_dir(from, context.temp_allocator)
	if !ok {
		return
	}
	p := Restore_Part{kind = kind}
	total := 0
	for f in list {
		if f.is_dir {
			continue
		}
		total += 1
		to := fmt.tprintf("%s\\%s\\%s", osu_dir, sub, f.name)
		if !os.exists(to) {
			append(&p.sources, strings.clone(fmt.tprintf("%s\\%s", from, f.name)))
			append(&p.targets, strings.clone(to))
		}
	}
	p.usable = len(p.sources) > 0
	p.on = p.usable
	p.label = strings.clone(TF(.Bk_Part_Replays, len(p.sources), total))
	append(&v.parts, p)
}
