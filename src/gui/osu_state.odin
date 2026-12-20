package main

import "core:fmt"
import "core:strings"
import "core:time"
import win "core:sys/windows"
import rl "vendor:raylib"

import osuclean "../osuclean"
import osudb "../osudb"

// What osu! is up to right now, shown at the right end of the Songs folder
// line before anything is started: osu! running (since when), and
// downloaded sets waiting in Songs as .osz until osu! imports them (F5).
// Polled every few seconds: a process list and one *.osz search.

@(private = "file")
OSU_POLL_SECONDS :: 3

Osu_State :: struct {
	polled:  f64,  // rl.GetTime() of the last poll (0 = never)
	running: bool,
	started: i64,  // FILETIME ticks, 0 = unknown
	osz:     int,  // .osz in Songs
}

@(private = "file")
poll_osu_state :: proc(app: ^App) {
	now := rl.GetTime()
	st := &app.osu_state
	if st.polled != 0 && now - st.polled < OSU_POLL_SECONDS {
		return
	}
	st.polled = now
	if app.install_kind != .Stable {
		st^ = {polled = now}
		return
	}
	st.started, st.running = osuclean.stable_started(app.install_root)
	st.osz = osuclean.count_osz(songs_path(app))
}

// "osu! läuft seit 13:54  ·  3 Sets warten auf Import (F5)", or "" when
// there is nothing to say.
@(private = "file")
osu_state_text :: proc(app: ^App) -> string {
	st := &app.osu_state
	parts := make([dynamic]string, context.temp_allocator)
	if st.running {
		append(&parts, st.started > 0 ? TF(.Osu_State_Running_Since, local_clock(st.started)) : T(.Osu_State_Running))
	}
	if st.osz > 0 {
		append(&parts, TN(.Osu_State_Osz, st.osz, st.osz))
	}
	return strings.join(parts[:], "  ·  ", context.temp_allocator)
}

// Where the state sits at the right end of the Songs folder line (left of
// the update link, if that is there).
osu_state_rect :: proc(app: ^App, line: rl.Rectangle) -> (r: rl.Rectangle, shown: bool) {
	poll_osu_state(app)
	text := osu_state_text(app)
	if text == "" {
		return
	}
	w := rl.MeasureTextEx(rl.GuiGetFont(), fmt.ctprintf("%s", text), f32(FONT_SIZE), 0).x + 20
	return {line.x + line.width - w + 6, line.y - 2, w, line.height + 4}, true
}

draw_osu_state :: proc(app: ^App, r: rl.Rectangle) {
	rl.DrawRectangleRec(r, rl.Fade(rl.SKYBLUE, 0.30))
	rl.GuiLabel({r.x + 10, r.y + 2, r.width - 10, r.height - 4}, fmt.ctprintf("%s", osu_state_text(app)))
	tip(app, r, .Tip_Osu_State)
}

// "13:54" in local time from FILETIME ticks, with the date if not today.
local_clock :: proc(ticks: i64) -> string {
	local, ok := to_local(ticks)
	if !ok {
		return "?"
	}
	today, _ := to_local(time.to_unix_nanoseconds(time.now()) / 100 + 116444736000000000)
	if local.year == today.year && local.month == today.month && local.day == today.day {
		return fmt.tprintf("%02d:%02d", local.hour, local.minute)
	}
	return fmt.tprintf("%02d.%02d. %02d:%02d", local.day, local.month, local.hour, local.minute)
}

@(private = "file")
to_local :: proc(ticks: i64) -> (local: win.SYSTEMTIME, ok: bool) {
	ft := win.FILETIME{dwLowDateTime = u32(ticks), dwHighDateTime = u32(ticks >> 32)}
	utc: win.SYSTEMTIME
	ok = bool(win.FileTimeToSystemTime(&ft, &utc)) && bool(win.SystemTimeToTzSpecificLocalTime(nil, &utc, &local))
	return
}

// Both notes for a job that has just read osu!.db (db_path) for the Songs
// folder `songs`.
note_osu_db :: proc(s: ^Shared, songs, db_path: string, db: ^osudb.Database) {
	note_osu_running(s, songs, db_path)
	note_db_out_of_date(s, songs, db)
}

// For jobs that read osu!.db while osu! runs: since when it runs and how old
// the file is. osu! keeps grades, played marks and new maps in memory and
// writes osu!.db when it closes (and at times in between, e.g. when song
// select opens), so what happened in this session may be missing.
// Adds the line and returns true if osu! runs.
note_osu_running :: proc(s: ^Shared, songs, db_path: string) -> bool {
	kind, root := osuclean.check_install(songs, context.temp_allocator)
	started, running := osuclean.stable_started(kind == .Stable ? root : "")
	if !running {
		return false
	}
	written := osuclean.last_write(db_path)
	switch {
	case started > 0 && written > 0:
		add_lines(s, TF(.Osu_Running_Note, local_clock(started), local_clock(written)))
	case:
		add_line(s, T(.Osu_Running_Note_Plain))
	}
	return true
}

// Folders in Songs that osu!.db does not list (new, osu! has not scanned
// them yet) and folders it lists that are gone: both mean osu! is not up to
// date with the Songs folder until F5 in song select.
db_out_of_date :: proc(songs: string, db: ^osudb.Database) -> (unknown, gone: int) {
	if db == nil || len(db.beatmaps) == 0 {
		return
	}
	listed := make(map[string]bool, len(db.beatmaps) / 2, context.temp_allocator)
	for bm in db.beatmaps {
		if bm.folder != "" {
			listed[strings.to_lower(bm.folder, context.temp_allocator)] = true
		}
	}
	entries, ok := osuclean.list_dir(songs, context.temp_allocator)
	if !ok {
		return
	}
	there := make(map[string]bool, len(entries), context.temp_allocator)
	for e in entries {
		if !e.is_dir {
			continue
		}
		low := strings.to_lower(e.name, context.temp_allocator)
		there[low] = true
		if !listed[low] {
			unknown += 1
		}
	}
	for f in listed {
		if !there[f] {
			gone += 1
		}
	}
	return
}

// Adds the "press F5" line if osu!.db and the Songs folder differ.
note_db_out_of_date :: proc(s: ^Shared, songs: string, db: ^osudb.Database) {
	unknown, gone := db_out_of_date(songs, db)
	if unknown > 0 || gone > 0 {
		add_lines(s, TF(.Osu_Db_Out_Of_Date, unknown, gone))
	}
}

// add_line for each line of a text
@(private = "file")
add_lines :: proc(s: ^Shared, text: string) {
	for line in strings.split_lines(text, context.temp_allocator) {
		add_line(s, line)
	}
}
