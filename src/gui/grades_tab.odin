package main

import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import rl "vendor:raylib"

import grades "../grades"
import osuclean "../osuclean"

// Download beatmaps, source "My grades": the sets you hold the chosen grades
// on, from the scan in the Grades tab (the mirror search is in search_tab.odin).
draw_download_controls :: proc(app: ^App, pad, top: f32, running: bool) -> f32 {
	s := &app.shared
	y := top
	if running {
		rl.GuiDisable()
	}
	app.dl_source = clamp(app.dl_source, 0, c.int(len(Download_Source) - 1))
	rl.GuiToggleGroup({pad, y, 230, 30}, C(.Dl_Sources), &app.dl_source)
	tip(app, {pad, y, 694, 30}, .Tip_Dl_Sources)
	y += 44
	#partial switch Download_Source(app.dl_source) {
	case .Search:
		rl.GuiEnable()
		return draw_search_controls(app, pad, y, running)
	case .Collection:
		rl.GuiEnable()
		return draw_import_controls(app, pad, y, running)
	}

	rl.GuiGroupBox({pad, y, 940, 92}, C(.Group_Grades))
	tip(app, {pad, y - 8, 940, 100}, .Tip_Dl_Grades)
	names := [Grade_Choice]cstring{.SS = "SS", .S = "S", .A = "A", .B = "B", .C = "C", .D = "D"}
	for g in Grade_Choice {
		rl.GuiCheckBox({pad + 16 + f32(int(g)) * 90, y + 24, 22, 22}, names[g], &app.want[g])
	}
	rl.GuiLabel({pad + 16, y + 58, 900, 22}, CF(.Dl_Modes, scan_modes_text(app)))
	y += 108

	check(app, pad, y, C(.Dl_Stable), &app.dl_stable, .Tip_Stable)
	y += 34
	check(app, pad, y, C(.No_Video), &app.grade_no_video, .Tip_No_Video)
	y += 34
	check(app, pad, y, C(.Refill_Sets), &app.refill_sets, .Tip_Refill)
	y += 40

	if rl.GuiButton({pad, y, 200, 36}, C(.Btn_Show_Missing)) {
		start_grades(app, .Grades_Select)
	}
	tip(app, {pad, y, 200, 36}, .Tip_Show_Missing)
	rl.GuiEnable()

	if !running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad + 380, y, 120, 36}, C(.Btn_Cancel)) {
		sync.atomic_store(&s.cancel, true)
	}
	rl.GuiEnable()

	sync.lock(&s.mutex)
	missing := s.missing_kind == .Grades_Scan || s.missing_kind == .Grades_Select ? len(s.missing) : 0
	sync.unlock(&s.mutex)
	if running || missing == 0 {
		rl.GuiDisable()
	}
	label := missing > 0 ? CN(.Btn_Download_N, missing, missing) : C(.Btn_Download)
	if rl.GuiButton({pad + 640, y, 300, 36}, label) {
		start_grades_download(app)
	}
	rl.GuiEnable()
	y += 52
	return y
}

// Grades: who you are, which modes to scan, and lists drawn from the scan.
draw_grades_controls :: proc(app: ^App, pad, top: f32, running: bool) -> f32 {
	s := &app.shared
	y := top
	if running {
		rl.GuiDisable()
	}

	rl.GuiGroupBox({pad, y, 940, 64}, C(.Group_Score_Modes))
	tip(app, {pad, y - 8, 940, 72}, .Tip_Scan_Modes)
	rl.GuiCheckBox({pad + 16, y + 24, 22, 22}, "osu!", &app.grade_modes[.Standard])
	rl.GuiCheckBox({pad + 116, y + 24, 22, 22}, "Taiko", &app.grade_modes[.Taiko])
	rl.GuiCheckBox({pad + 226, y + 24, 22, 22}, "Catch", &app.grade_modes[.Catch])
	rl.GuiCheckBox({pad + 336, y + 24, 22, 22}, "Mania", &app.grade_modes[.Mania])
	check(app, pad + 480, y + 24, C(.Converts), &app.converts, .Tip_Converts)
	check(app, pad + 740, y + 24, C(.Full_Scan), &app.full_scan, .Tip_Full_Scan)
	y += 80

	if rl.GuiButton({pad, y, 200, 36}, C(.Btn_Scan)) {
		start_grades(app, .Grades_Scan)
	}
	tip(app, {pad, y, 200, 36}, .Tip_Scan)
	if rl.GuiButton({pad + 640, y, 300, 36}, C(.Btn_History)) {
		start_grades(app, .Grades_History)
	}
	tip(app, {pad + 640, y, 300, 36}, .Tip_History)
	rl.GuiEnable()
	if !running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad + 380, y, 120, 36}, C(.Btn_Cancel)) {
		sync.atomic_store(&s.cancel, true)
	}
	rl.GuiEnable()
	y += 52

	// lists from the scan results (no API requests)
	if running {
		rl.GuiDisable()
	}
	rl.GuiGroupBox({pad, y, 940, 104}, C(.Group_List))
	silver := T(.Silver)
	labels := [grades.Rank]cstring{
		.XH = fmt.ctprintf("SS %s", silver), .X = "SS", .SH = fmt.ctprintf("S %s", silver), .S = "S",
		.A = "A", .B = "B", .C = "C", .D = "D",
	}
	cx := pad + 16
	for r in grades.Rank {
		rl.GuiCheckBox({cx, y + 22, 22, 22}, labels[r], &app.list_ranks[r])
		cx += r == .XH || r == .SH ? 140 : 80
	}
	check(app, pad + 16, y + 60, C(.List_Stable), &app.list_stable, .Tip_Stable)
	if rl.GuiButton({pad + 740, y + 18, 184, 32}, C(.Btn_List_Maps)) {
		start_grades(app, .Grades_List)
	}
	tip(app, {pad + 740, y + 18, 184, 32}, .Tip_List)
	if rl.GuiButton({pad + 640, y + 58, 284, 32}, C(.Btn_Splits)) {
		start_grades(app, .Grades_Split)
	}
	tip(app, {pad + 640, y + 58, 284, 32}, .Tip_Splits)
	y += 116

	// lists from the stored scores: mods and combo
	rl.GuiGroupBox({pad, y, 940, 60}, C(.Group_Scores))
	mod_x := pad + 16
	for m in Less_Mod {
		rl.GuiCheckBox({mod_x, y + 20, 22, 22}, fmt.ctprintf("%v", m), &app.less_mods[m])
		mod_x += 70
	}
	// one of the ticked mods per score, or all of them
	all := c.int(app.less_mods_all ? 1 : 0)
	rl.GuiToggleGroup({pad + 230, y + 18, 56, 28}, C(.Less_Mods_Any_All), &all)
	app.less_mods_all = all == 1
	tip(app, {pad + 230, y + 18, 114, 28}, .Tip_Less_Mods_Any_All)
	if rl.GuiButton({pad + 360, y + 16, 250, 32}, C(.Btn_Only_Mods)) {
		start_grades(app, .Grades_Only_Mods)
	}
	tip(app, {pad + 360, y + 16, 250, 32}, .Tip_Only_Mods)
	if rl.GuiButton({pad + 622, y + 16, 146, 32}, C(.Btn_No_FC)) {
		start_grades(app, .Grades_No_FC)
	}
	tip(app, {pad + 622, y + 16, 146, 32}, .Tip_No_FC)
	if rl.GuiButton({pad + 778, y + 16, 146, 32}, C(.Btn_FC_No_SS)) {
		start_grades(app, .Grades_FC_No_SS)
	}
	tip(app, {pad + 778, y + 16, 146, 32}, .Tip_FC_No_SS)
	rl.GuiEnable()
	y += 72

	draw_collection_button(app, {pad, y, 460, 36}, .Grades, running)
	y += 50
	return y
}

// "Save as osu! collection" for the list the tab's last job filled.
draw_collection_button :: proc(app: ^App, rect: rl.Rectangle, tab: Tab, running: bool) {
	s := &app.shared
	sync.lock(&s.mutex)
	n_cols := len(s.exports)
	col_name := n_cols == 1 ? strings.clone(s.exports[0].name, context.temp_allocator) : ""
	n_maps := 0
	for e in s.exports {
		n_maps += len(e.ids) + len(e.md5s)
	}
	has_prefix := s.export_prefix != ""
	sync.unlock(&s.mutex)
	if running || (n_cols == 0 && !has_prefix) || app.job_tab != c.int(tab) {
		rl.GuiDisable()
	}
	label := C(.Btn_Collection)
	switch {
	case running || app.job_tab != c.int(tab):
	case n_maps == 0 && n_cols == 1: label = CF(.Btn_Collection_Clear_One, col_name)
	case n_maps == 0 && (n_cols > 0 || has_prefix): label = C(.Btn_Collection_Clear)
	case n_cols == 1: label = CF(.Btn_Collection_One, col_name)
	case n_cols > 1:  label = CF(.Btn_Collection_N, n_cols)
	}
	if rl.GuiButton(rect, label) {
		start_collection_export(app)
	}
	tip(app, rect, .Tip_Collection)
	rl.GuiEnable()
}

// "catch, with osu!standard converts" for the download tab.
scan_modes_text :: proc(app: ^App) -> string {
	m: osuclean.Game_Modes
	for on, mode in app.grade_modes {
		if on {
			m += {mode}
		}
	}
	text := m == {} ? "-" : modes_text(m)
	if app.converts && m - {.Standard} != {} {
		text = fmt.tprintf("%s, %s", text, T(.Dl_Converts))
	}
	return text
}

start_grades :: proc(app: ^App, kind: Job_Kind) {
	username := strings.trim_space(string(cstring(&app.user_buf[0])))
	if username == "" {
		set_message(app, T(.Need_User))
		return
	}
	filter := grades.Mode_Filter{converts = app.converts}
	for on, m in app.grade_modes {
		if on {
			filter.modes += {m}
		}
	}
	if filter.modes == {} {
		set_message(app, T(.Need_Mode))
		return
	}
	wanted := wanted_ranks(app)
	if kind == .Grades_List {
		wanted = {}
		for on, r in app.list_ranks {
			if on {
				wanted += {r}
			}
		}
	}
	if wanted == {} && (kind == .Grades_Select || kind == .Grades_List) {
		set_message(app, T(.Need_Grade))
		return
	}
	less: Less_Mods
	for on, m in app.less_mods {
		if on {
			less += {m}
		}
	}
	if kind == .Grades_Only_Mods && less == {} {
		set_message(app, T(.Need_Less_Mod))
		return
	}
	if !validate(app) {
		return
	}
	if (kind == .Grades_Scan || kind == .Grades_Select) && !have_credentials() {
		open_setup(app)
		return
	}
	app.job_kind = kind
	app.job_tab = c.int(kind == .Grades_Select ? Tab.Download : kind == .Db_Grades ? Tab.Database : Tab.Grades)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	save_settings(app)
	start_job({
		kind     = kind,
		shared   = &app.shared,
		songs    = songs_path(app),
		username = strings.clone(username),
		filter   = filter,
		wanted   = wanted,
		limit    = app.test_limit,
		full_scan = kind == .Grades_Scan && app.full_scan,
		refill    = app.refill_sets,
		stable    = kind == .Grades_List ? app.list_stable : app.dl_stable,
		less_mods = less,
		less_mods_all = app.less_mods_all,
	})
	if kind == .Grades_Scan {
		app.full_scan = false // a full scan takes hours: never repeat it by accident
	}
}

start_grades_download :: proc(app: ^App) {
	s := &app.shared
	sync.lock(&s.mutex)
	ids := make([]int, len(s.missing))
	copy(ids, s.missing[:])
	sync.unlock(&s.mutex)
	if !validate(app) {
		delete(ids)
		return
	}
	app.job_kind = .Grades_Download
	app.job_tab = c.int(Tab.Download)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	start_job({kind = .Grades_Download, shared = s, songs = songs_path(app), no_video = app.grade_no_video, set_ids = ids, refill = app.refill_sets})
}

wanted_ranks :: proc(app: ^App) -> (r: grades.Ranks) {
	if app.want[.SS] {r += {.X, .XH}}
	if app.want[.S] {r += {.S, .SH}}
	if app.want[.A] {r += {.A}}
	if app.want[.B] {r += {.B}}
	if app.want[.C] {r += {.C}}
	if app.want[.D] {r += {.D}}
	return
}

grade_defaults :: proc(app: ^App) {
	app.grade_modes[osuclean.Game_Mode.Standard] = true
	app.converts = true
	app.want[.S] = true
	app.want[.A] = true
}
