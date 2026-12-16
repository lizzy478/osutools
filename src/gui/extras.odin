package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import rl "vendor:raylib"

import osuclean "../osuclean"

// Files of osu! outside the Songs folder that can grow large: the replays of
// your local scores, your screenshots and the beatmap thumbnails. Moved to
// the Recycle Bin only (never deleted for good), with osu! closed, after the
// dialog has shown how many files and how much space each holds.

Extra_Kind :: enum {
	Replays,     // Data\r
	Screenshots, // Screenshots
	Thumbnails,  // Data\bt: osu! makes them again when needed
}

@(private = "file")
EXTRA_DIRS := [Extra_Kind]string {
	.Replays     = "Data\\r",
	.Screenshots = "Screenshots",
	.Thumbnails  = "Data\\bt",
}

Extra_Part :: struct {
	on:    bool,
	count: int,
	size:  i64,
}

Extras_View :: struct {
	open:         bool,
	osu_dir:      string, // heap
	parts:        [Extra_Kind]Extra_Part,
	backup_first: bool,   // a full backup (with the replays) before replays go
	message:      string, // heap
	auto_yes:     bool,   // test hook: press the button once the dialog is up
}

open_extras :: proc(app: ^App) {
	v := &app.extras
	dir, found := osu_folder(app)
	if !found {
		set_message(app, T(.Ex_No_Osu))
		return
	}
	delete(v.osu_dir, runtime.heap_allocator())
	v.osu_dir = strings.clone(dir, runtime.heap_allocator())
	for &p in v.parts {
		p.on = false
	}
	v.backup_first = true
	extras_set_message(v, "")
	count_extras(v)
	v.open = true
}

@(private = "file")
extras_set_message :: proc(v: ^Extras_View, text: string) {
	delete(v.message, runtime.heap_allocator())
	v.message = strings.clone(text, runtime.heap_allocator())
}

@(private = "file")
count_extras :: proc(v: ^Extras_View) {
	for k in Extra_Kind {
		p := &v.parts[k]
		p.count, p.size = 0, 0
		if list, ok := osuclean.list_dir(fmt.tprintf("%s\\%s", v.osu_dir, EXTRA_DIRS[k]), context.temp_allocator); ok {
			for e in list {
				if !e.is_dir {
					p.count += 1
					p.size += e.size
				}
			}
		}
		if p.count == 0 {
			p.on = false
		}
	}
}

draw_extras :: proc(app: ^App) {
	v := &app.extras
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.45))
	w, h: f32 = 800, 470
	x, y := (f32(WINDOW_W) - w) / 2, (f32(WINDOW_H) - h) / 2
	rl.GuiPanel({x, y, w, h}, C(.Ex_Title))
	rl.GuiLabel({x + 24, y + 40, w - 48, 20}, CF(.Ex_Intro, v.osu_dir))
	rl.GuiLabel({x + 24, y + 62, w - 48, 20}, C(.Ex_Intro2))

	names := [Extra_Kind]Text{.Replays = .Ex_Replays, .Screenshots = .Ex_Screenshots, .Thumbnails = .Ex_Thumbnails}
	notes := [Extra_Kind]Text{.Replays = .Ex_Replays_Note, .Screenshots = .Ex_Screenshots_Note, .Thumbnails = .Ex_Thumbnails_Note}
	ry := y + 104
	count, size := 0, i64(0)
	for k in Extra_Kind {
		p := &v.parts[k]
		if p.count == 0 {
			rl.GuiDisable()
		}
		rl.GuiCheckBox({x + 24, ry, 20, 20}, fmt.ctprintf("%s  (%s)", T(names[k]), EXTRA_DIRS[k]), &p.on)
		rl.GuiEnable()
		amount := p.count > 0 ? TN(.Ex_Amount, p.count, p.count, format_bytes(p.size)) : T(.Ex_None)
		rl.GuiLabel({x + 400, ry, w - 424, 20}, fmt.ctprintf("%s", amount))
		rl.GuiLabel({x + 56, ry + 24, w - 80, 20}, C(notes[k]))
		ry += 56
		if k == .Replays {
			if !p.on {
				rl.GuiDisable()
			}
			rl.GuiCheckBox({x + 56, ry - 6, 20, 20}, C(.Ex_Backup_First), &v.backup_first)
			rl.GuiEnable()
			ry += 34
		}
		if p.on {
			count += p.count
			size += p.size
		}
	}

	// a restore-like message may take two lines
	lines := strings.split_lines(v.message, context.temp_allocator)
	for line, i in lines {
		rl.GuiLabel({x + 24, y + h - 104 + f32(i) * 20, w - 48, 20}, fmt.ctprintf("%s", line))
	}

	if count == 0 {
		rl.GuiDisable()
	}
	go := rl.GuiButton({x + 24, y + h - 54, 420, 34}, count > 0 ? CN(.Ex_Go, count, count, format_bytes(size)) : C(.Ex_Go_None))
	rl.GuiEnable()
	if v.auto_yes && count > 0 {
		v.auto_yes = false
		go = true
	}
	if go {
		recycle_extras(app)
	}
	if rl.GuiButton({x + w - 144, y + h - 54, 120, 34}, C(.Btn_Ok)) || rl.IsKeyPressed(.ESCAPE) {
		v.open = false
	}
}

@(private = "file")
recycle_extras :: proc(app: ^App) {
	v := &app.extras
	root := app.install_kind == .Stable ? app.install_root : ""
	if osuclean.osu_stable_running(root) {
		extras_set_message(v, T(.Ex_Running))
		return
	}
	// only ever to the Recycle Bin: refuse where there is none, or it is off
	bin := osuclean.bin_info(v.osu_dir)
	defer delete(bin.root)
	total: i64
	for p in v.parts {
		if p.on {
			total += p.size
		}
	}
	switch {
	case bin.no_bin:
		extras_set_message(v, TF(.Bin_Line_None, bin.root))
		return
	case bin.off:
		extras_set_message(v, TF(.Bin_Line_Off, bin.root))
		return
	case bin.known && bin.max > 0 && total > bin.max:
		extras_set_message(v, TF(.Ex_Bin_Too_Small, bin.root, format_bytes(total), format_bytes(bin.max)))
		return
	}
	backup_note := ""
	if v.parts[.Replays].on && v.backup_first {
		folder, n, ok := make_full_backup(app)
		if !ok {
			extras_set_message(v, T(.Ex_Backup_Failed))
			return
		}
		backup_note = TN(.Bk_Done, n, n, os.base(folder))
	}
	failed := 0
	for k in Extra_Kind {
		p := v.parts[k]
		if !p.on {
			continue
		}
		dir := fmt.tprintf("%s\\%s", v.osu_dir, EXTRA_DIRS[k])
		paths := make([dynamic]string, context.temp_allocator)
		if list, ok := osuclean.list_dir(dir, context.temp_allocator); ok {
			for e in list {
				if !e.is_dir {
					append(&paths, fmt.tprintf("%s\\%s", dir, e.name))
				}
			}
		}
		if !osuclean.recycle_paths(paths[:]) {
			failed += 1
		}
	}
	before := v.parts
	count_extras(v)
	gone := 0
	for k in Extra_Kind {
		gone += max(before[k].count - v.parts[k].count, 0)
	}
	msg := TN(.Ex_Done, gone, gone)
	if failed > 0 {
		msg = fmt.tprintf("%s %s", msg, T(.Ex_Some_Failed))
	}
	if backup_note != "" {
		msg = fmt.tprintf("%s\n%s", backup_note, msg)
	}
	extras_set_message(v, msg)
	reload_backups(app)
}
