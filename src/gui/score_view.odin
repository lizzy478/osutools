package main

import "base:runtime"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import rl "vendor:raylib"

import config "../config"
import grades "../grades"

// Every stored score of one map, opened by a click on a map in a list.
// The scores come from the scan (0.19+ keeps every score).

Score_Row :: struct {
	mode:   string, // API mode the score was set in
	score:  grades.Score_Info,
	stable: bool, // the score osu!stable shows (highest classic score in its mode)
	web:    bool, // the score the website counts (highest score in its mode)
}

Score_View :: struct {
	open:       bool,
	beatmap_id: int,
	title:      string,
	rows:       [dynamic]Score_Row,
	arena:      vmem.Arena, // title and rows
	scroll:     int,
	no_cache:   bool,
}

// Remembers which list line shows which beatmap (caller holds no lock).
add_map_line :: proc(s: ^Shared, text: string, beatmap_id: int) {
	context.allocator = runtime.heap_allocator()
	log_line(beatmap_id > 0 ? fmt.tprintf("%s  [b/%d]", text, beatmap_id) : text)
	sync.guard(&s.mutex)
	append(&s.lines, strings.clone_to_cstring(text))
	if beatmap_id > 0 {
		s.line_maps[len(s.lines) - 1] = beatmap_id
	}
}

// "Click a map to see its scores" under a list that has such lines.
click_hint :: proc(s: ^Shared) {
	sync.lock(&s.mutex)
	has := len(s.line_maps) > 0
	sync.unlock(&s.mutex)
	if has {
		add_line(s, "")
		add_line(s, T(.List_Click_Hint))
	}
}

open_scores :: proc(app: ^App, beatmap_id: int) {
	v := &app.scores
	close_scores(app)
	v.open = true
	v.beatmap_id = beatmap_id
	v.scroll = 0
	v.no_cache = false
	a := vmem.arena_allocator(&v.arena)
	v.rows = make([dynamic]Score_Row, a)

	// the scan results, read in a scratch arena and freed right after
	scratch: vmem.Arena
	defer vmem.arena_destroy(&scratch)
	sa := vmem.arena_allocator(&scratch)
	data_dir := config.data_dir(sa)
	username := strings.trim_space(string(cstring(&app.user_buf[0])))
	cache, ok := grades.find_cache(data_dir, username, sa)
	if !ok {
		v.no_cache = true
		v.title = fmt.aprintf("beatmap %d", beatmap_id, allocator = a)
		return
	}
	v.title = fmt.aprintf("beatmap %d", beatmap_id, allocator = a)
	for p in cache.played {
		if p.beatmap_id == beatmap_id {
			v.title = fmt.aprintf("%s - %s [%s]", p.artist, p.title, p.version, allocator = a)
			break
		}
	}
	for c in cache.checked {
		if c.beatmap_id != beatmap_id {
			continue
		}
		first := len(v.rows)
		for sc in c.scores {
			row := Score_Row{mode = strings.clone(c.mode, a), score = sc}
			row.score.rank = strings.clone(sc.rank, a)
			row.score.mods = strings.clone(sc.mods, a)
			row.score.date = strings.clone(sc.date, a)
			append(&v.rows, row)
		}
		// mark the best of this mode, as stable and as the website count them
		best_c, best_w := -1, -1
		for i in first ..< len(v.rows) {
			r := v.rows[i].score
			if best_c < 0 || r.classic > v.rows[best_c].score.classic {
				best_c = i
			}
			if best_w < 0 || r.score > v.rows[best_w].score.score {
				best_w = i
			}
		}
		if best_c >= 0 {
			v.rows[best_c].stable = v.rows[best_c].score.classic > 0
			v.rows[best_w].web = true
		}
	}
	slice.sort_by(v.rows[:], proc(a, b: Score_Row) -> bool {return a.score.date > b.score.date})
}

@(private = "file")
mode_label :: proc(api: string) -> string {
	if m, ok := grades.mode_from_api(api); ok {
		return modes_text({m})
	}
	return api
}

close_scores :: proc(app: ^App) {
	app.scores.open = false
	vmem.arena_destroy(&app.scores.arena)
	app.scores.arena = {}
	app.scores.rows = nil
	app.scores.title = ""
}

draw_scores :: proc(app: ^App) {
	v := &app.scores
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.45))
	w, h: f32 = 920, 520
	x, y := (f32(WINDOW_W) - w) / 2, (f32(WINDOW_H) - h) / 2
	rl.GuiPanel({x, y, w, h}, C(.Sv_Title))
	rl.GuiLabel({x + 20, y + 36, w - 40, 22}, fmt.ctprintf("%s   (beatmap %d)", v.title, v.beatmap_id))

	cols := [?]struct {
		x:    f32,
		head: Text,
	}{{0, .Sv_Date}, {150, .Sv_Mode}, {220, .Sv_Grade}, {320, .Sv_Acc}, {400, .Sv_Mods}, {500, .Sv_Combo}, {570, .Sv_Misses}, {640, .Sv_PP}, {710, .Sv_Classic}, {800, .Sv_Score}}
	hy := y + 66
	for col in cols {
		rl.GuiLabel({x + 20 + col.x, hy, 100, 20}, C(col.head))
	}
	rl.DrawRectangleRec({x + 20, hy + 22, w - 40, 1}, rl.Fade(rl.GRAY, 0.6))

	row_h: f32 = 24
	top := hy + 28
	visible := int((h - 160) / row_h)
	if len(v.rows) == 0 {
		rl.GuiLabel({x + 20, top, w - 40, 22}, C(v.no_cache ? .Sv_No_Cache : .Sv_None))
	} else {
		wheel := rl.GetMouseWheelMove()
		if wheel != 0 {
			v.scroll -= int(wheel) * 3
		}
		v.scroll = clamp(v.scroll, 0, max(0, len(v.rows) - visible))
		for i in v.scroll ..< min(len(v.rows), v.scroll + visible) {
			r := v.rows[i]
			ry := top + f32(i - v.scroll) * row_h
			date := r.score.date
			if len(date) >= 16 {
				date = fmt.tprintf("%s %s", date[:10], date[11:16])
			}
			rank, _ := grades.parse_rank(r.score.rank)
			mark := ""
			switch {
			case r.stable && r.web: mark = "  *w"
			case r.stable:          mark = "  *"
			case r.web:             mark = "  w"
			}
			mods := r.score.mods == "" ? "-" : r.score.mods
			combo := fmt.tprintf("%d%s", r.score.combo, r.score.fc ? " FC" : "")
			pp := r.score.pp > 0 ? fmt.tprintf("%.0f", r.score.pp) : "-"
			classic := r.score.classic > 0 ? fmt.tprintf("%d", r.score.classic) : "-"
			cells := [?]string{date, mode_label(r.mode), fmt.tprintf("%s%s", ranks_text({rank}), mark), decimal(fmt.tprintf("%.2f%%", r.score.accuracy * 100)), mods, combo, fmt.tprintf("%d", r.score.misses), pp, classic, fmt.tprintf("%d", r.score.score)}
			for col, k in cols {
				rl.GuiLabel({x + 20 + col.x, ry, 110, row_h}, fmt.ctprintf("%s", cells[k]))
			}
		}
	}
	rl.GuiLabel({x + 20, y + h - 84, w - 40, 20}, CF(.Sv_Legend, len(v.rows)))
	if rl.GuiButton({x + w - 144, y + h - 50, 120, 34}, C(.Btn_Ok)) || rl.IsKeyPressed(.ESCAPE) {
		close_scores(app)
	}
}
