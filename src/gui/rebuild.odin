package main

import "core:fmt"
import "core:os"
import rl "vendor:raylib"
import win "core:sys/windows"

import osuclean "../osuclean"
import safefile "../safefile"

// Last resort for a broken map list: osu!.db is put aside (copied to the
// backups, then to the Recycle Bin) while osu! is closed, and osu! builds a
// new one from the Songs folder on its next start. Scores, collections and
// replays live in their own files and stay. Undo: restore the backup.

draw_rebuild_confirm :: proc(app: ^App) {
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.4))
	active: i32
	res := rl.GuiMessageBox({WINDOW_W / 2 - 380, WINDOW_H / 2 - 200, 760, 400}, C(.Rebuild_Title), C(.Rebuild_Text), C(.Rebuild_Buttons), &active)
	// raygui 5: the result is 1 for every button, the window's X included;
	// which one was pressed is in `active` (1 = put aside, 2 = cancel, 0 = X).
	// Only button 1 acts: cancel, X and Escape just close.
	switch {
	case res != 0 && active == 1:
		app.confirm_rebuild = false
		if osu_closed_for_db(app) { // osu! may have been started meanwhile
			put_db_aside(app)
		}
	case res != 0, rl.IsKeyPressed(.ESCAPE):
		app.confirm_rebuild = false
	}
}

// Copies osu!.db into the backups (never overwriting one), checks the copy,
// then moves osu!.db to the Recycle Bin. Says what happened in the status bar.
put_db_aside :: proc(app: ^App) {
	// the osu! folder backups and restore use, so the backup fits it
	osu_dir, known := osu_folder(app)
	db_path := fmt.tprintf("%s\\osu!.db", osu_dir)
	if !known || !os.is_file(db_path) {
		set_message(app, T(.Rebuild_No_Db))
		return
	}
	dir := backups_dir()
	os.make_directory_all(dir)
	backup := fmt.tprintf("%s\\osu! %s.db", dir, safefile.now_stamp())
	if !win.CopyFileW(win.utf8_to_wstring(db_path, context.temp_allocator), win.utf8_to_wstring(backup, context.temp_allocator), true) {
		set_message(app, T(.Rebuild_Backup_Failed))
		return
	}
	a, _ := osuclean.file_size(db_path)
	b, _ := osuclean.file_size(backup)
	if a != b || a == 0 {
		set_message(app, T(.Rebuild_Backup_Failed))
		return
	}
	if !osuclean.recycle_paths({db_path}) || os.exists(db_path) {
		set_message(app, T(.Rebuild_Recycle_Failed)) // the backup stays, osu!.db too
		return
	}
	set_message(app, TF(.Rebuild_Done, os.base(backup)))
}
