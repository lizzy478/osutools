package main

import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import rl "vendor:raylib"

import config "../config"
import grades "../grades"
import osuclean "../osuclean"
import osudb "../osudb"
import safefile "../safefile"

// Played / unplayed in song select: osu! marks a map re-added to Songs as
// unplayed even when you hold a grade on it, and a short failed attempt as
// played. This sets osu!.db's "unplayed" byte by the grade osu! shows,
// like F3 "mark as played" does (the last played date is left alone).
// Marking unplayed also clears the date: osu!'s "unplayed=" filter skips
// maps that have one, and without a grade there was no finished play.
// A map with a grade but no date (under "Never" in Recently Played) can get
// the date of your newest score on it from the scan.
// The only change osutools ever makes to osu!.db, through safefile.replace.

draw_played_controls :: proc(app: ^App, pad, y: f32, running: bool) -> f32 {
	s := &app.shared
	y := y
	if running {
		rl.GuiDisable()
	}
	check(app, pad, y, C(.Played_Mark_Played), &app.mark_played, .Tip_Played_Mark_Played)
	check(app, pad + 480, y, C(.Played_Mark_Unplayed), &app.mark_unplayed, .Tip_Played_Mark_Unplayed)
	y += 32
	check(app, pad, y, C(.Played_Mark_Dates), &app.mark_dates, .Tip_Played_Mark_Dates)
	y += 36
	if rl.GuiButton({pad, y, 460, 36}, C(.Btn_Played_Check)) {
		start_db_played(app, false)
	}
	tip(app, {pad, y, 460, 36}, .Tip_Played_Check)
	n := sync.atomic_load(&s.played_n)
	if n == 0 || app.job_tab != c.int(Tab.Database) || app.job_kind != .Db_Played || app.played_for != played_key(app) {
		rl.GuiDisable()
	}
	label := n > 0 ? CN(.Btn_Played_Write_N, n, n) : C(.Btn_Played_Write)
	if rl.GuiButton({pad + 480, y, 460, 36}, label) {
		if osu_closed_for_db(app) {
			app.confirm_played = true
		}
	}
	tip(app, {pad + 480, y, 460, 36}, .Tip_Played_Write)
	rl.GuiEnable()
	return y + 50
}

// The options the last check ran with: writing needs a check with the same ones.
played_key :: proc(app: ^App) -> int {
	return (app.mark_played ? 1 : 0) | (app.mark_unplayed ? 2 : 0) | (app.mark_dates ? 4 : 0)
}

osu_closed_for_db :: proc(app: ^App) -> bool {
	root := app.install_kind == .Stable ? app.install_root : ""
	if osuclean.osu_stable_running(root) {
		app.info_box = .Osu_Running_Db
		return false
	}
	return true
}

start_db_played :: proc(app: ^App, write: bool) {
	if !app.mark_played && !app.mark_unplayed && !app.mark_dates {
		set_message(app, T(.Played_Need_Choice))
		return
	}
	if !validate(app) {
		return
	}
	if write && app.install_kind != .Stable {
		set_message(app, T(.Col_No_Install))
		return
	}
	app.job_kind = .Db_Played
	app.job_tab = c.int(Tab.Database)
	app.played_for = played_key(app)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	sync.atomic_store(&app.shared.played_n, 0)
	start_job({
		kind          = .Db_Played,
		shared        = &app.shared,
		songs         = songs_path(app),
		root          = strings.clone(app.install_root),
		dry_run       = !write,
		mark_played   = app.mark_played,
		mark_unplayed = app.mark_unplayed,
		mark_dates    = app.mark_dates,
		username      = strings.clone(strings.trim_space(string(cstring(&app.user_buf[0])))),
	})
}

draw_played_confirm :: proc(app: ^App) {
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.4))
	n := sync.atomic_load(&app.shared.played_n)
	data_dir := config.data_dir()
	defer delete(data_dir)
	msg := CN(.Played_Confirm_Text, n, n, fmt.tprintf("%s\\backups", data_dir))
	active: c.int
	res := rl.GuiMessageBox({WINDOW_W / 2 - 340, WINDOW_H / 2 - 150, 680, 300}, C(.Played_Confirm_Title), msg, C(.Played_Confirm_Buttons), &active)
	// raygui 5: the result is 1 for every button, the window's X included;
	// which one was pressed is in `active` (1 = write, 2 = cancel, 0 = X).
	// Only button 1 acts: cancel, X and Escape just close.
	switch {
	case res != 0 && active == 1:
		app.confirm_played = false
		if osu_closed_for_db(app) { // osu! may have been started meanwhile
			start_db_played(app, true)
		}
	case res != 0, rl.IsKeyPressed(.ESCAPE):
		app.confirm_played = false
	}
}

@(private = "file")
Change_Kind :: enum {
	Played,   // graded, listed as unplayed: played (and the date, if it has none and a score has one)
	Unplayed, // no grade: unplayed, date cleared (without a grade there was no finished play)
	Date,     // graded and played, but no date: the date of the newest score
}

@(private = "file")
Change :: struct {
	kind:     Change_Kind,
	offset:   int,  // the unplayed byte; the last played date (8 bytes) follows it
	unplayed: u8,   // new unplayed byte
	date:     i64,  // new last played date (Windows ticks, UTC)
	set_date: bool, // whether the date changes
	bm:       ^osudb.Beatmap,
}

// "2026-11-09T13:05:24Z" -> .NET ticks (100 ns since 0001-01-01, UTC), as osu!.db stores dates.
@(private = "file")
ticks_of :: proc(iso: string) -> (ticks: i64, ok: bool) {
	t, consumed := time.rfc3339_to_time_utc(iso)
	if consumed == 0 {
		return
	}
	return time.to_unix_nanoseconds(t) / 100 + 621_355_968_000_000_000, true
}

@(private = "file")
date_text :: proc(ticks: i64) -> string {
	t := time.from_nanoseconds((ticks - 621_355_968_000_000_000) * 100)
	y, mon, d := time.date(t)
	return fmt.tprintf("%d-%02d-%02d", y, int(mon), d)
}

@(private = "file")
Verify_Data :: struct {
	orig:    []byte,
	changes: []Change,
}

run_db_played :: proc(job: ^Job) {
	s := job.shared
	db_path, found := osudb.find_database(job.songs)
	defer delete(db_path)
	if !found {
		db_finish_text(s, T(.Db_Missing))
		return
	}
	before := safefile.stamp(db_path) // before reading: any later change is noticed
	db_set_status(s, T(.Db_Loading))
	db, err := osudb.load(db_path)
	defer osudb.destroy(&db)
	if err != .None {
		db_finish_text(s, TF(.Db_Error, db_path, err))
		return
	}
	note_osu_db(s, job.songs, db_path, &db)

	// beatmap id -> date of the newest score on it (any mode), from the scan
	newest := make(map[int]i64)
	defer delete(newest)
	if job.mark_dates {
		data_dir := config.data_dir()
		defer delete(data_dir)
		if cache, found_cache := grades.find_cache(data_dir, job.username, context.temp_allocator); found_cache {
			for c in cache.checked {
				for sc in c.scores {
					if t, ok := ticks_of(sc.date); ok && t > newest[c.beatmap_id] {
						newest[c.beatmap_id] = t
					}
				}
			}
		} else {
			add_line(s, T(.Played_No_Cache))
			add_line(s, "")
		}
		free_all(context.temp_allocator)
	}

	changes := make([dynamic]Change)
	defer delete(changes)
	counts: [Change_Kind]int
	dated := 0
	for &bm in db.beatmaps {
		graded := false
		for g in bm.grades {
			if g != .None {
				graded = true
			}
		}
		date, has_date := newest[bm.beatmap_id]
		date_wanted := job.mark_dates && graded && bm.last_played == 0 && has_date && bm.beatmap_id > 0
		ch := Change{offset = bm.unplayed_at, unplayed = bm.unplayed ? 1 : 0, bm = &bm}
		switch {
		case job.mark_played && bm.unplayed && graded:
			ch.kind, ch.unplayed = .Played, 0
		case job.mark_unplayed && !graded && (!bm.unplayed || bm.last_played != 0):
			// osu!'s "unplayed=" filter also wants no date
			ch.kind, ch.unplayed, ch.set_date = .Unplayed, 1, true
		case date_wanted && !bm.unplayed:
			ch.kind = .Date
		case:
			continue
		}
		if date_wanted && ch.kind != .Unplayed {
			ch.date, ch.set_date = date, true
			dated += 1
		}
		append(&changes, ch)
		counts[ch.kind] += 1
	}
	heads := [Change_Kind]Text{.Played = .Played_H_Played, .Unplayed = .Played_H_Unplayed, .Date = .Played_H_Date}
	for kind in Change_Kind {
		n := counts[kind]
		if n == 0 {
			continue
		}
		add_line(s, TF(heads[kind], n))
		shown := 0
		for ch in changes {
			if ch.kind != kind {
				continue
			}
			if shown == 400 {
				add_line(s, TF(.Db_More, n - 400))
				break
			}
			shown += 1
			if ch.set_date && ch.date != 0 {
				add_line(s, TF(.Played_L_Date, ch.bm.artist, ch.bm.title, ch.bm.version, date_text(ch.date)))
			} else {
				add_line(s, TF(.Played_L, ch.bm.artist, ch.bm.title, ch.bm.version))
			}
		}
		add_line(s, "")
	}
	sync.atomic_store(&s.played_n, len(changes))
	to_played, to_unplayed := counts[.Played], counts[.Unplayed]

	if job.dry_run || len(changes) == 0 {
		summary := len(changes) == 0 ? T(.Played_Nothing) : TF(.Played_Preview, to_played, to_unplayed, dated)
		add_line(s, summary)
		db_finish_text(s, summary)
		return
	}

	// only the unplayed bytes and dates change; everything else stays byte for byte
	data := make([]byte, len(db.data))
	defer delete(data)
	copy(data, db.data)
	for ch in changes {
		data[ch.offset] = ch.unplayed
		if ch.set_date {
			for i in 0 ..< 8 {
				data[ch.offset + 1 + i] = u8(u64(ch.date) >> (8 * uint(i))) // little endian
			}
		}
	}
	verify :: proc(back: []byte, user: rawptr) -> bool {
		vd := (^Verify_Data)(user)
		if len(back) != len(vd.orig) {
			return false
		}
		// every byte that may change, with the value it must have
		want := make(map[int]u8, len(vd.changes) * 9)
		defer delete(want)
		for ch in vd.changes {
			want[ch.offset] = ch.unplayed
			if ch.set_date {
				for i in 0 ..< 8 {
					want[ch.offset + 1 + i] = u8(u64(ch.date) >> (8 * uint(i)))
				}
			}
		}
		for i in 0 ..< len(back) {
			if v, ok := want[i]; ok {
				if back[i] != v {
					return false
				}
			} else if back[i] != vd.orig[i] {
				return false // a byte changed that should not have
			}
		}
		// and osu!.db still reads as a whole
		copy_of := make([]byte, len(back))
		copy(copy_of, back)
		parsed, perr := osudb.parse(copy_of)
		defer osudb.destroy(&parsed)
		return perr == .None
	}
	vd := Verify_Data{orig = db.data, changes = changes[:]}
	data_dir := config.data_dir()
	defer delete(data_dir)
	db_set_status(s, T(.Played_Saving))
	backup, serr := safefile.replace(db_path, data, before, data_dir, fmt.tprintf("%s\\backups", data_dir), job.root, verify, &vd)
	defer delete(backup)
	if serr != .None {
		msg := safe_error_text(serr, "osu!.db")
		add_line(s, msg)
		if backup != "" {
			add_line(s, TF(.Col_Backup, backup))
		}
		db_finish_text(s, msg)
		return
	}
	sync.atomic_store(&s.played_n, 0) // written: a second write needs a new check
	if backup != "" {
		add_line(s, TF(.Col_Backup, backup))
	}
	summary := TF(.Played_Done, to_played, to_unplayed, dated)
	add_line(s, summary)
	db_finish_text(s, summary)
}

@(private = "file")
db_set_status :: proc(s: ^Shared, text: string) {
	sync.guard(&s.mutex)
	set_text(&s.current, text)
}

@(private = "file")
db_finish_text :: proc(s: ^Shared, summary: string) {
	sync.guard(&s.mutex)
	set_text(&s.summary, summary)
	set_text(&s.current, "")
}
