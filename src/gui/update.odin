package main

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import rl "vendor:raylib"

import version "../version"
import web "../web"

// Update check: once a day at startup (if ticked in the settings) osutools
// asks GitHub for the latest release. A newer version shows a link in the
// Songs folder line that opens the release page. Nothing is downloaded.

UPDATE_API :: "https://api.github.com/repos/lizzy478/osutools/releases/latest"
UPDATE_PAGE :: version.REPO + "/releases/latest"

@(private = "file")
Update_State :: struct {
	mutex:  sync.Mutex,
	done:   bool,   // the thread finished (answer or not)
	latest: string, // "0.41.0", empty if there was no usable answer
	worker: ^thread.Thread,
}

@(private = "file")
update_state: Update_State

// "2026-12-19", local date
@(private = "file")
today :: proc(allocator := context.temp_allocator) -> string {
	now, _ := time.time_to_datetime(time.now())
	return fmt.aprintf("%04d-%02d-%02d", now.year, now.month, now.day, allocator = allocator)
}

// Starts the check in the background, if it is on and not done today
// (`force`: test switch, asks anyway).
start_update_check :: proc(app: ^App, force := false) {
	if !force && (!app.update_check || app.update_date == today()) {
		return
	}
	update_state.worker = thread.create_and_start(update_proc)
}

@(private = "file")
update_proc :: proc() {
	web.init()
	defer web.shutdown()
	latest := ""
	resp, ok := web.request(.Get, UPDATE_API, {"Accept: application/vnd.github+json", "X-GitHub-Api-Version: 2022-11-28"})
	defer delete(resp.body)
	if ok && resp.status == 200 {
		Release :: struct {
			tag_name: string,
		}
		rel: Release
		if json.unmarshal(resp.body, &rel) == nil {
			tag := strings.trim_prefix(rel.tag_name, "v")
			if _, valid := parse_version(tag); valid {
				latest = strings.clone(tag)
			}
			delete(rel.tag_name)
		}
	}
	sync.guard(&update_state.mutex)
	update_state.latest = latest
	update_state.done = true
}

// Takes the thread's answer once it is there. UI thread, every frame.
poll_update_check :: proc(app: ^App) {
	if update_state.worker == nil {
		return
	}
	latest: string
	{
		sync.guard(&update_state.mutex)
		if !update_state.done {
			return
		}
		latest = update_state.latest
	}
	thread.join(update_state.worker)
	thread.destroy(update_state.worker)
	update_state.worker = nil
	if latest == "" {
		return // no answer (offline, GitHub busy): ask again at the next start
	}
	delete(app.update_latest)
	app.update_latest = latest
	delete(app.update_date)
	app.update_date = today(context.allocator)
	save_settings(app)
}

// "0.41.0" -> {0, 41, 0}
parse_version :: proc(s: string) -> (v: [3]int, ok: bool) {
	parts := strings.split(s, ".", context.temp_allocator)
	if len(parts) != 3 {
		return
	}
	for p, i in parts {
		n, num_ok := strconv.parse_int(p, 10)
		if !num_ok || n < 0 {
			return
		}
		v[i] = n
	}
	return v, true
}

// The latest release is newer than this program (and the check is on).
update_available :: proc(app: ^App) -> bool {
	if !app.update_check {
		return false
	}
	latest, ok := parse_version(app.update_latest)
	if !ok {
		return false
	}
	own, _ := parse_version(version.VERSION)
	for i in 0 ..< 3 {
		if latest[i] != own[i] {
			return latest[i] > own[i]
		}
	}
	return false
}

// Where the link sits at the right end of the Songs folder line, if there is
// a newer version: the line's own click (open the settings) leaves it out.
update_link_rect :: proc(app: ^App, line: rl.Rectangle) -> (r: rl.Rectangle, shown: bool) {
	if !update_available(app) {
		return
	}
	w := rl.MeasureTextEx(rl.GuiGetFont(), CF(.Update_Available, app.update_latest), f32(FONT_SIZE), 0).x + 20
	return {line.x + line.width - w + 6, line.y - 2, w, line.height + 4}, true
}

// Draws the link; a click opens the release page.
draw_update_link :: proc(app: ^App, r: rl.Rectangle) {
	rl.DrawRectangleRec(r, rl.Fade(rl.ORANGE, 0.35))
	rl.GuiLabel({r.x + 10, r.y + 2, r.width - 10, r.height - 4}, CF(.Update_Available, app.update_latest))
	tip(app, r, .Tip_Update_Available)
	if !rl.GuiIsLocked() && rl.CheckCollisionPointRec(mouse(app), r) {
		rl.SetMouseCursor(.POINTING_HAND)
		if rl.IsMouseButtonReleased(.LEFT) {
			rl.OpenURL(UPDATE_PAGE)
		}
	}
}
