package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import rl "vendor:raylib"

import config "../config"
import grades "../grades"
import osuclean "../osuclean"
import osudb "../osudb"
import version "../version"

WINDOW_W :: 980
WINDOW_H :: 780
STARS_NO_LIMIT :: 15

App :: struct {
	shared:          Shared,
	font:            Ui_Font,
	songs_buf:       [1024]u8,
	songs_edit:      bool,
	delete_video:      bool,
	delete_storyboard: bool,
	delete_hitsounds:  bool,
	delete_skin:       bool,
	delete_backgrounds: bool,
	remove:          [osuclean.Game_Mode]bool,
	recycle:         bool,
	star_filter:     bool,
	star_ranges:     [osuclean.Game_Mode][2]f32, // min, max (STARS_NO_LIMIT = no upper limit)
	star_skip_graded: bool, // star filter leaves difficulties with a grade alone
	star_mode:       c.int, // mode whose range the sliders show
	confirm_clean:   bool,
	job_kind:        Job_Kind,
	job_dry_run:     bool,
	noted_lines:     int, // lines already passed to the font
	list_scroll:     c.int,
	list_active:     c.int,
	list_follow:     bool, // the list scrolls along while a job fills it
	list_was_running: bool,
	list_focus:      c.int,
	message:         string, // validation message shown in the status bar

	tab:             c.int, // Tab: 0 = clean, 1 = download beatmaps, 2 = grades
	job_tab:         c.int, // tab whose job filled the result list
	settings_open:   bool,
	lang_edit:       bool, // language dropdown in the settings is open
	backups:         Backups_View,
	extras:          Extras_View, // replays, screenshots, thumbnails
	scores:          Score_View, // the scores of a map clicked in a list
	back_to_settings: bool, // About / API access came from the settings: reopen them afterwards
	user_buf:        [64]u8,
	user_edit:       bool,
	grade_modes:     [osuclean.Game_Mode]bool,
	converts:        bool,
	want:            [Grade_Choice]bool,
	dl_stable:       bool, // download tab: the grade osu!stable shows counts too
	dl_source:       c.int, // download tab: Download_Source
	search_buf:      [256]u8, // download tab: mirror search text
	search_edit:     bool,
	search_status:   [Map_Status]bool,
	search_modes:    [osuclean.Game_Mode]bool,
	confirm_dl:      bool, // the "download the search's sets" question is open
	imp:             Import_View, // download tab: a collection.db to import
	osz_waiting:     int,  // .osz in Songs when the clean question opened (osu! has not imported them yet)
	list_ranks:      [grades.Rank]bool, // grades tab: grades to list maps of
	list_stable:     bool, // grades tab: list by the grade osu!stable shows too
	less_mods:       [Less_Mod]bool, // grades tab: "passed only with these mods"
	less_mods_all:   bool,           // every score with all ticked mods, not just one of them
	remove_grades:   [Grade_Choice]bool, // clean tab: delete difficulties with these grades
	remove_unranked: bool, // delete pending / WIP / graveyard maps the mirror confirms
	remove_duplicates: bool, // delete copies of sets that are in more than one folder
	remove_outdated: bool, // with it: also copies that are older versions of another copy (asks the mirror)
	full_scan:       bool, // grade tab: check all scores again (not saved, unticked after use)
	refill_sets:     bool, // grade tab: also fetch sets whose graded difficulties were deleted
	grade_no_video:  bool,
	db_contents:     bool, // database tab: also read every .osu file (MD5)
	online_recheck:  bool, // database tab: the full online check asks about every set again
	mark_played:     bool, // database tab: maps with a grade -> played
	mark_unplayed:   bool, // database tab: played maps without a grade -> unplayed
	mark_dates:      bool, // database tab: graded maps without a play date get the newest score's
	confirm_played:  bool, // the "write osu!.db" question is open
	confirm_rebuild: bool, // the "let osu! rebuild osu!.db" question is open
	played_for:      int,  // played_key of the last played check
	test_limit:      int, // --limit in test mode
	test_mode:       bool, // --shot given: never write the settings file
	shot_lazer:      bool, // test: show the lazer message in test mode

	setup:           Setup,
	lang_setting:    c.int, // Lang_Setting: 0 = auto, 1 = English, 2 = German
	install_kind:    osuclean.Install_Kind,
	install_root:    string,     // osu!stable folder, when known
	checked_path:    [1024]u8,   // songs path install_kind belongs to
	info_box:        Info_Box,   // open message box, if any
	cred_id:         string, // saved osu! OAuth client id
	cred_secret:     string, // saved client secret, DPAPI protected (base64)
	tip:             Tooltip,
	save_failed:     bool, // osutools.ini could not be written (message shown)

	// score farming tab
	farm_mode:       c.int, // index into FARM_MODES
	farm_converts:   bool,
	farm_taiko_converts: bool, // off by default: few people play them
	farm_stars:      f32, // up to n stars (STARS_NO_LIMIT = any)
	farm_length:     f32, // up to n minutes (FARM_LEN_NO_LIMIT = any)
	farm_min:        f32, // at least n million
	farm_ranked:     bool,
	farm_gain:       bool,
	farm_exclude:    Farm_Exclude,
	log_files:       bool, // Settings: write logs\osutools-<date>.log
	update_check:    bool,   // Settings: ask GitHub for a newer release at startup (update.odin)
	update_time:     i64,    // unix seconds of the last answer: asked again after UPDATE_EVERY
	update_latest:   string, // latest release then ("0.41.0")
	osu_state:       Osu_State, // osu! running, .osz waiting: shown in the Songs folder line
	farm_mods:       [Farm_Mod]bool,
}

// The values are stored in osutools.ini (tab=): never reorder them. The
// order on screen is TAB_ORDER; the labels in .Tabs follow the enum.
Tab :: enum c.int {
	Clean,
	Download,
	Grades,
	Database,
	Score_Farm,
}

TAB_ORDER :: [len(Tab)]Tab{.Download, .Grades, .Score_Farm, .Clean, .Database}

Grade_Choice :: enum {
	SS,
	S,
	A,
	B,
	C,
	D,
}

main :: proc() {
	when !TEST_HOOKS && !ODIN_DEBUG {
		rl.SetTraceLogLevel(.NONE) // no console in a release build: skip raylib's log output
	}
	rl.SetConfigFlags({.MSAA_4X_HINT, .VSYNC_HINT})
	// with the version, so players can tell which one they run (screenshots, reports)
	rl.InitWindow(WINDOW_W, WINDOW_H, fmt.ctprintf("osu!Tools %s", version.VERSION))
	rl.SetExitKey(.KEY_NULL) // Escape closes dialogs, not the program
	defer rl.CloseWindow()
	rl.SetTargetFPS(60)

	app := new(App)
	app.tab = c.int(TAB_ORDER[0]) // new users start on the first tab
	app.recycle = true
	app.db_contents = true
	app.mark_played = true
	app.mark_dates = true
	app.less_mods = {.EZ = true, .HT = true, .NF = true}
	for &r in app.star_ranges {
		r = {0, STARS_NO_LIMIT}
	}
	app.list_active = -1
	app.list_follow = true
	app.update_check = true
	ui_font_init(&app.font)
	defer ui_font_destroy(&app.font)

	rl.GuiSetStyle(.DEFAULT, c.int(rl.GuiDefaultProperty.TEXT_SIZE), FONT_SIZE)
	rl.GuiSetStyle(.DEFAULT, c.int(rl.GuiDefaultProperty.TEXT_SPACING), 0)
	rl.GuiSetStyle(.LISTVIEW, c.int(rl.GuiListViewProperty.LIST_ITEMS_HEIGHT), 24)
	rl.GuiSetStyle(.LISTVIEW, c.int(rl.GuiControlProperty.TEXT_ALIGNMENT), c.int(rl.GuiTextAlignment.TEXT_ALIGN_LEFT))
	rl.GuiSetStyle(.LISTVIEW, c.int(rl.GuiControlProperty.TEXT_PADDING), 10)

	if songs, ok := osuclean.find_songs_folder(); ok {
		set_songs(app, songs)
	}
	grade_defaults(app)
	search_defaults(app)
	farm_defaults(app)
	when TEST_HOOKS {
		app.test_mode = slice_contains_shot()
	}
	load_settings(app)
	set_lang(resolve_lang(Lang_Setting(app.lang_setting)))
	if config.data_place() == .Temp {
		set_message(app, T(.Run_From_Temp))
	}

	when TEST_HOOKS { // "when" opens no scope: test is visible below
		test := parse_test_args(app)
	}
	log_enable(app.log_files)
	if !app.test_mode {
		start_update_check(app)
	}
	if !app.test_mode && !have_credentials() {
		open_setup(app) // first start: ask for the osu! API credentials
	}
	frame := 0
	when TEST_HOOKS {
		idle_frames := 0
		download_started := false
		clean_started := false
		online_started := false
		confirm_shown := false
		replace_started := false
		collection_started := false
		imp_save_started := false
		played_confirmed := false
	}

	for !rl.WindowShouldClose() {
		frame += 1
		when TEST_HOOKS {
			if test.auto_preview && frame == 5 {
				start_clean(app, true)
			}
			if test.try_clean && frame == 5 && validate(app) && osu_closed(app) {
				app.osz_waiting = len(waiting_osz(songs_path(app)))
				app.confirm_clean = true
			}
			if test.auto_scan && frame == 5 {
				start_grades(app, .Grades_Scan)
			}
			if test.auto_select && frame == 5 {
				start_grades(app, .Grades_Select)
			}
			if test.auto_splits && frame == 5 {
				start_grades(app, .Grades_Split)
			}
			if test.auto_history && frame == 5 {
				start_grades(app, .Grades_History)
			}
			if test.auto_played && frame == 5 {
				start_db_played(app, false)
			}
			if test.played_write && !played_confirmed && frame > 10 && !sync.atomic_load(&app.shared.running) {
				played_confirmed = true
				app.confirm_played = true // shows the question; --played-yes answers it
				idle_frames = 0
			}
			if test.songs_later != "" && frame == 20 {
				set_songs(app, test.songs_later)
				idle_frames = 0
			}
			if test.rebuild && frame == 5 {
				app.confirm_rebuild = true
				idle_frames = 0
			}
			if test.rebuild_yes && app.confirm_rebuild && frame > 20 {
				app.confirm_rebuild = false
				if osu_closed_for_db(app) {
					put_db_aside(app)
				}
				idle_frames = 0
			}
			if test.played_yes && app.confirm_played && frame > 20 {
				app.confirm_played = false
				start_db_played(app, true)
				idle_frames = 0
			}
			if test.auto_db_grades && frame == 5 {
				start_grades(app, .Db_Grades)
			}
			if test.auto_farm && frame == 5 {
				start_farm(app)
			}
			if test.auto_db && frame == 5 {
				start_db_check(app)
			}
			if test.auto_online_all && frame == 5 {
				start_db_online_all(app)
			}
			if test.auto_online && !online_started && frame > 10 && !sync.atomic_load(&app.shared.running) {
				online_started = true
				start_db_online(app)
				idle_frames = 0
			} else if test.auto_replace && online_started && !replace_started && !sync.atomic_load(&app.shared.running) {
				replace_started = true
				start_db_replace(app)
				idle_frames = 0
			}
			if test.auto_list && frame == 5 {
				start_grades(app, .Grades_List)
			}
			if test.auto_only_mods && frame == 5 {
				start_grades(app, .Grades_Only_Mods)
			}
			if test.auto_fc_ss && frame == 5 {
				start_grades(app, .Grades_FC_No_SS)
			}
			if test.auto_no_fc && frame == 5 {
				start_grades(app, .Grades_No_FC)
			}
			if test.imp_check && frame == 5 {
				start_import_check(app)
			}
			if test.auto_search && frame == 5 {
				start_mirror_search(app)
			}
			if test.search_confirm && !confirm_shown && frame > 10 && !sync.atomic_load(&app.shared.running) {
				confirm_shown = true
				app.confirm_dl = true
				idle_frames = 0
			}
			if test.auto_download && !download_started && frame > 10 && !sync.atomic_load(&app.shared.running) {
				download_started = true
				start_grades_download(app)
			}
			if test.imp_save && !imp_save_started && frame > 10 && (!test.auto_download || download_started) && !sync.atomic_load(&app.shared.running) {
				imp_save_started = true
				start_import_save(app, test.imp_yes)
				idle_frames = 0
			}
			if test.then_collection && !collection_started && frame > 10 && !sync.atomic_load(&app.shared.running) {
				collection_started = true
				start_collection_export(app)
				idle_frames = 0
			}
			if test.then_clean && !clean_started && frame > 10 && !sync.atomic_load(&app.shared.running) {
				clean_started = true
				start_clean(app, false)
				idle_frames = 0
			}
			if sync.atomic_load(&app.shared.running) {
				idle_frames = 0
			} else {
				idle_frames += 1
			}
			// TakeScreenshot reads the last presented frame: wait until a few idle ones are drawn
			if test.shot_path != "" && frame > (app.tip.test_mouse != nil ? 70 : 30) && idle_frames > 5 { // --hover: wait for the tooltip delay
				rl.TakeScreenshot(fmt.ctprintf("%s", test.shot_path))
				break
			}
		}
		handle_drop(app)
		note_new_lines(app)
		ui_font_update(&app.font)

		rl.BeginDrawing()
		rl.ClearBackground(rl.GetColor(u32(rl.GuiGetStyle(.DEFAULT, c.int(rl.GuiDefaultProperty.BACKGROUND_COLOR)))))
		draw_ui(app)
		rl.EndDrawing()
		free_all(context.temp_allocator)
	}

	// leave cleanly if a job is still running
	save_settings(app)
	sync.atomic_store(&app.shared.cancel, true)
	join_worker(&app.shared)
}

draw_ui :: proc(app: ^App) {
	s := &app.shared
	running := sync.atomic_load(&s.running)
	if !running {
		join_worker(s)
	}

	pad: f32 = 20
	y: f32 = 12
	// the dialogs as the frame starts: see settle below
	before := dialogs_open(app)
	// dialogs are modal: the controls behind them don't react
	asking := sync.atomic_load(&s.ask) != .None
	if app.confirm_clean || app.confirm_played || app.confirm_dl || app.imp.confirm || app.confirm_rebuild || app.backups.open || app.extras.open || app.scores.open || app.setup.open || app.info_box != .None || app.settings_open || asking {
		rl.GuiLock()
	}

	draw_tabs(app, {pad, y, 940, 34}, !running)
	// settings are always reachable, even while a job runs (language, About)
	if rl.GuiButton({pad + 790, y, 150, 30}, rl.GuiIconText(.ICON_GEAR, C(.Settings_Btn))) {
		app.settings_open = true
	}
	y += 46

	// --- Songs folder: chosen in the settings, shown here in one line ---
	update_install(app)
	line := app.install_kind == .Stable ? CF(.Songs_Line, cstring(&app.songs_buf[0])) : install_hint(app)
	line_r := rl.Rectangle{pad, y, 940, 22}
	if app.install_kind != .Stable { // a problem: make it stand out
		rl.DrawRectangleRec({pad - 6, y - 2, 952, 26}, rl.Fade(rl.ORANGE, 0.18))
	}
	poll_update_check(app)
	link, has_link := update_link_rect(app, line_r)
	if has_link {
		line_r.width = link.x - line_r.x - 8
	}
	state, has_state := osu_state_rect(app, line_r)
	if has_state {
		line_r.width = state.x - line_r.x - 8
	}
	rl.GuiLabel(line_r, line)
	tip(app, line_r, .Tip_Songs_Line)
	if !rl.GuiIsLocked() && rl.CheckCollisionPointRec(rl.GetMousePosition(), line_r) {
		rl.SetMouseCursor(.POINTING_HAND)
		if rl.IsMouseButtonReleased(.LEFT) {
			app.settings_open = true
		}
	} else {
		rl.SetMouseCursor(.DEFAULT)
	}
	if has_link {
		draw_update_link(app, link)
	}
	if has_state {
		draw_osu_state(app, state)
	}
	y += 36

	switch Tab(app.tab) {
	case .Clean:
		y = draw_clean_controls(app, pad, y, running)
	case .Download:
		y = draw_download_controls(app, pad, y, running)
	case .Grades:
		y = draw_grades_controls(app, pad, y, running)
	case .Database:
		y = draw_db_controls(app, pad, y, running)
	case .Score_Farm:
		y = draw_farm_controls(app, pad, y, running)
	}

	// --- progress ---
	total := sync.atomic_load(&s.total)
	done := sync.atomic_load(&s.done)
	progress: f32 = total > 0 ? f32(done) / f32(total) : 0
	if (app.job_kind == .Redownload || app.job_kind == .Grades_Download) && running && total > 0 {
		now, size := sync.atomic_load(&s.dl_now), sync.atomic_load(&s.dl_total)
		if size > 0 {
			progress += f32(f64(now) / f64(size)) / f32(total)
		}
	}
	rl.GuiProgressBar({pad, y, 940, 24}, nil, nil, &progress, 0, 1)
	y += 30

	stats: cstring
	switch app.job_kind {
	case .Clean:
		stats = CF(sync.atomic_load(&s.executing) ? .Stats_Cleaned : .Stats_Preview,
			done, total, sync.atomic_load(&s.files), format_bytes(sync.atomic_load(&s.bytes)),
			sync.atomic_load(&s.sets_removed), sync.atomic_load(&s.dirs))
	case .Redownload, .Grades_Download:
		now, size := sync.atomic_load(&s.dl_now), sync.atomic_load(&s.dl_total)
		// some downloads come without a size: show only what arrived so far
		got := size > 0 ? fmt.tprintf("%s / %s", format_bytes(now), format_bytes(size)) : format_bytes(now)
		stats = CF(.Stats_Download, done, total, got)
	case .Grades_Scan, .Grades_Select, .Grades_Split, .Grades_List, .Grades_Only_Mods, .Grades_No_FC, .Grades_FC_No_SS, .Grades_History:
		stats = CF(.Stats_Lookups, done, total)
	case .Db_Check:
		stats = CF(.Stats_Db, done, total)
	case .Db_Online, .Db_Online_All:
		stats = CF(.Stats_Db_Online, done, total)
	case .Score_Farm:
		stats = CF(.Stats_Farm, done, total)
	case .Import_Check:
		stats = CF(app.imp.is_backup ? .Stats_Import_Backup : .Stats_Import, done, total)
	case .Collection_Export, .Db_Grades, .Db_Played, .Mirror_Search, .Import_Save:
	}
	own_job := running || app.job_tab == app.tab // the list belongs to the tab that ran the job
	if total > 0 && own_job {
		rl.GuiLabel({pad, y, 940, 22}, stats)
	}
	y += 24

	sync.lock(&s.mutex)
	current := strings.clone_to_cstring(s.current, context.temp_allocator)
	summary := strings.clone_to_cstring(s.summary, context.temp_allocator)
	ui_font_note(&app.font, s.current)
	sync.unlock(&s.mutex)
	if running {
		rl.GuiLabel({pad, y, 940, 22}, current)
	}
	y += 30

	// --- results ---
	list_h := f32(WINDOW_H) - y - 46
	clicked_map := 0
	hover_click_hint := false
	sync.lock(&s.mutex)
	if len(s.lines) == 0 || !own_job {
		rl.GuiPanel({pad, y, 940, list_h}, nil)
		hints := [Tab]Text{.Clean = .List_Hint_Clean, .Download = .List_Hint_Download, .Grades = .List_Hint_Grades, .Database = .List_Hint_Database, .Score_Farm = .List_Hint_Farm}
		hint := hints[Tab(app.tab)]
		if Tab(app.tab) == .Download && Download_Source(app.dl_source) == .Search {
			hint = .List_Hint_Search
		}
		if Tab(app.tab) == .Download && Download_Source(app.dl_source) == .Collection {
			hint = .List_Hint_Import
		}
		rl.GuiLabel({pad + 16, y + 10, 900, 22}, C(hint))
	} else {
		// while a job fills the list, it follows the newest line, unless the
		// user scrolled up: scrolling back to the end follows again
		item_h := rl.GuiGetStyle(.LISTVIEW, c.int(rl.GuiListViewProperty.LIST_ITEMS_HEIGHT)) +
			rl.GuiGetStyle(.LISTVIEW, c.int(rl.GuiListViewProperty.LIST_ITEMS_SPACING))
		bottom := max(0, c.int(len(s.lines)) - c.int(list_h) / max(1, item_h))
		// the frame after a job ends follows once more: its last lines
		// often arrive together with the end
		if (running || app.list_was_running) && app.list_follow {
			app.list_scroll = bottom
		}
		prev := app.list_active
		rl.GuiListViewEx({pad, y, 940, list_h}, raw_data(s.lines), c.int(len(s.lines)), &app.list_scroll, &app.list_active, &app.list_focus)
		switch {
		case running:            app.list_follow = app.list_scroll >= bottom
		case !app.list_was_running: app.list_follow = true // the next job starts following
		}
		app.list_was_running = running
		if len(s.line_maps) > 0 && rl.CheckCollisionPointRec(mouse(app), {pad, y, 940, list_h}) {
			hover_click_hint = true
		}
		if app.list_active != prev && app.list_active >= 0 {
			if id, ok := s.line_maps[int(app.list_active)]; ok {
				clicked_map = id // opened below, outside the lock
			}
		}
	}
	sync.unlock(&s.mutex)
	if clicked_map > 0 {
		open_scores(app, clicked_map)
	}

	// --- status bar ---
	status: cstring
	switch {
	case app.message != "":
		status = fmt.ctprintf("%s", app.message)
	case hover_click_hint:
		status = C(.List_Click_Hint)
	case running && app.job_kind == .Clean:
		status = C(app.job_dry_run ? .Status_Preview : .Status_Cleaning)
	case running && app.job_kind == .Db_Check:
		status = C(.Status_Db)
	case running && (app.job_kind == .Grades_Scan || app.job_kind == .Grades_Select):
		status = C(.Status_Api)
	case running && app.job_kind == .Score_Farm:
		status = C(.Status_Farm)
	case running:
		status = C(.Status_Mirror)
	case summary != "" && own_job:
		status = summary
	case:
		ready := [Tab]Text{.Clean = .Status_Ready_Clean, .Download = .Status_Ready_Download, .Grades = .Status_Ready_Grades, .Database = .Status_Ready_Database, .Score_Farm = .Status_Ready_Farm}
		status = C(ready[Tab(app.tab)])
		if Tab(app.tab) == .Download {
			#partial switch Download_Source(app.dl_source) {
			case .Search:     status = C(.Status_Ready_Search)
			case .Collection: status = C(.Status_Ready_Import)
			}
		}
	}
	rl.GuiStatusBar({0, f32(WINDOW_H) - 30, f32(WINDOW_W), 30}, status)

	rl.GuiUnlock()
	settle(app, before) // a button on the page opened one
	// A click that opens or closes a dialog must not also hit a button of the
	// dialog that shows up in its place in the same frame (About under the
	// settings' About button, the settings' Backups button under API access'
	// Close). Once the dialogs changed, the rest of the frame is locked.
	settle :: proc(app: ^App, before: Open_Dialogs) {
		if dialogs_open(app) != before {
			rl.GuiLock()
		}
	}
	if app.confirm_clean {
		draw_confirm(app)
	}
	settle(app, before)
	if app.confirm_played {
		draw_played_confirm(app)
	}
	settle(app, before)
	if app.confirm_dl {
		draw_dl_confirm(app)
	}
	settle(app, before)
	if app.imp.confirm {
		draw_import_confirm(app)
	}
	settle(app, before)
	if app.confirm_rebuild {
		draw_rebuild_confirm(app)
	}
	settle(app, before)
	if app.setup.open {
		draw_setup(app)
	}
	settle(app, before)
	if app.back_to_settings && !app.setup.open && app.info_box == .None && !app.backups.open {
		app.back_to_settings = false
		app.settings_open = true
	}
	settle(app, before)
	if app.settings_open {
		draw_settings(app)
	}
	settle(app, before)
	if app.backups.open {
		draw_backups(app)
	}
	settle(app, before)
	if app.extras.open {
		draw_extras(app)
	}
	settle(app, before)
	if app.scores.open {
		draw_scores(app)
	}
	settle(app, before)
	if app.info_box != .None {
		draw_info_box(app)
	}
	settle(app, before)
	if asking {
		draw_ask(app)
	}
	rl.GuiUnlock()
	draw_tooltip(app)
}

@(private = "file")
Open_Dialogs :: struct {
	settings, backups, extras, setup, confirm_clean, confirm_played, confirm_dl, confirm_import, confirm_rebuild, scores: bool,
	info:                                                    Info_Box,
}

@(private = "file")
dialogs_open :: proc(app: ^App) -> Open_Dialogs {
	return {app.settings_open, app.backups.open, app.extras.open, app.setup.open, app.confirm_clean, app.confirm_played, app.confirm_dl, app.imp.confirm, app.confirm_rebuild, app.scores.open, app.info_box}
}

// Tabs drawn by hand: raygui's tab bar looks like a row of buttons. The active
// tab is open towards the page below; the line under the tabs closes the rest.
draw_tabs :: proc(app: ^App, r: rl.Rectangle, enabled: bool) {
	style :: proc(p: rl.GuiControlProperty) -> rl.Color {
		return rl.GetColor(u32(rl.GuiGetStyle(.DEFAULT, c.int(p))))
	}
	bg := rl.GetColor(u32(rl.GuiGetStyle(.DEFAULT, c.int(rl.GuiDefaultProperty.BACKGROUND_COLOR))))
	border := style(.BORDER_COLOR_NORMAL)
	names := strings.split(T(.Tabs), ";", context.temp_allocator)
	line_y := r.y + r.height - 1
	rl.DrawRectangleRec({r.x, line_y, r.width, 1}, border)
	old_tab := app.tab
	tab_x := r.x
	for tab in TAB_ORDER {
		name := names[tab]
		active := c.int(tab) == app.tab
		w := max(110, rl.MeasureTextEx(rl.GuiGetFont(), fmt.ctprintf("%s", name), f32(FONT_SIZE), 0).x + 36)
		t := rl.Rectangle{tab_x, r.y + (active ? 0 : 4), w, r.height - (active ? 0 : 4)}
		tab_x += w + 4
		hover := enabled && !active && !rl.GuiIsLocked() && rl.CheckCollisionPointRec(rl.GetMousePosition(), t)
		fill, edge, text := style(.BASE_COLOR_NORMAL), border, style(.TEXT_COLOR_NORMAL)
		switch {
		case active:
			fill, edge, text = bg, style(.BORDER_COLOR_PRESSED), style(.TEXT_COLOR_PRESSED)
		case !enabled:
			fill, edge, text = style(.BASE_COLOR_DISABLED), style(.BORDER_COLOR_DISABLED), style(.TEXT_COLOR_DISABLED)
		case hover:
			fill, edge, text = style(.BASE_COLOR_FOCUSED), style(.BORDER_COLOR_FOCUSED), style(.TEXT_COLOR_FOCUSED)
		}
		rl.DrawRectangleRec(t, fill)
		rl.DrawRectangleLinesEx(t, 1, edge)
		if active { // open at the bottom, with an accent on top
			rl.DrawRectangleRec({t.x + 1, line_y, t.width - 2, 1}, bg)
			rl.DrawRectangleRec({t.x, t.y, t.width, 3}, edge)
		}
		label := fmt.ctprintf("%s", name)
		size := rl.MeasureTextEx(rl.GuiGetFont(), label, f32(FONT_SIZE), 0)
		rl.DrawTextEx(rl.GuiGetFont(), label, {t.x + (t.width - size.x) / 2, t.y + (t.height - size.y) / 2 + 1}, f32(FONT_SIZE), 0, text)
		if hover && rl.IsMouseButtonReleased(.LEFT) {
			app.tab = c.int(tab)
		}
	}
	if app.tab != old_tab {
		set_message(app, "") // a hint from the other tab would only confuse
	}
}

// Language, osu! API access and About: things set once, kept out of the tabs.
draw_settings :: proc(app: ^App) {
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.45))
	w, h: f32 = 680, 592
	x, y := (f32(WINDOW_W) - w) / 2, (f32(WINDOW_H) - h) / 2
	rl.GuiPanel({x, y, w, h}, C(.Settings_Title))
	locked := rl.GuiIsLocked() // opened in this frame: see settle in draw
	if app.lang_edit { // the open dropdown covers the rows below
		rl.GuiLock()
	}

	// Songs folder (not while a job works on it)
	running := sync.atomic_load(&app.shared.running)
	if running {
		rl.GuiDisable()
	}
	rl.GuiLabel({x + 24, y + 44, 300, 22}, C(.Songs_Folder))
	if rl.GuiTextBox({x + 24, y + 68, w - 48 - 140, 32}, cstring(&app.songs_buf[0]), c.int(len(app.songs_buf)), app.songs_edit) {
		app.songs_edit = !app.songs_edit
	}
	if rl.GuiButton({x + w - 154, y + 68, 130, 32}, C(.Detect)) {
		if songs, ok := osuclean.find_songs_folder(); ok {
			set_songs(app, songs)
		} else {
			set_message(app, T(.No_Install))
		}
	}
	rl.GuiEnable() // the rest of the dialog works during a job (OK, About, language)
	update_install(app)
	rl.GuiLabel({x + 24, y + 104, w - 48, 20}, install_hint(app))

	// colour scheme (theme.odin), applied at once
	theme_y := y + 194
	rl.GuiLabel({x + 24, theme_y, 200, 34}, C(.Theme))
	theme := c.int(current_theme)
	rl.GuiToggleGroup({x + w - 224, theme_y, 64, 34}, C(.Theme_Options), &theme)
	if Theme(theme) != current_theme {
		apply_theme(Theme(theme))
		save_settings(app)
	}

	// whose scores the grade scan asks for (see fill_user), not while a job runs
	user_y := y + 246
	rl.GuiLabel({x + 24, user_y, 300, 22}, C(.User))
	rl.GuiLabel({x + 24, user_y + 22, w - 260, 20}, C(.User_Hint))
	if running {
		rl.GuiDisable()
	}
	if rl.GuiTextBox({x + w - 224, user_y + 2, 200, 34}, cstring(&app.user_buf[0]), c.int(len(app.user_buf)), app.user_edit) {
		app.user_edit = !app.user_edit
	}
	rl.GuiEnable()

	api_y := y + 306
	rl.GuiLabel({x + 24, api_y, 300, 20}, C(.Settings_Api))
	rl.GuiLabel({x + 24, api_y + 22, 300, 20}, C(have_credentials() ? .Settings_Api_Ok : .Settings_Api_Missing))
	if running { // a scan uses the saved access right now
		rl.GuiDisable()
	}
	api_pressed := rl.GuiButton({x + w - 224, api_y + 2, 200, 34}, C(.Api_Access))
	rl.GuiEnable()
	if api_pressed {
		app.settings_open = false
		app.back_to_settings = true
		open_setup(app)
	}
	// where settings and scan results are kept (see config.data_dir)
	data_y := api_y + 62
	reasons := [config.Data_Place]Text{.Exe_Dir = .Data_Exe, .Not_Writable = .Data_Not_Writable, .Temp = .Data_Temp}
	dir := config.data_dir(context.temp_allocator)
	rl.GuiLabel({x + 24, data_y, w - 260, 20}, C(.Data_Folder))
	rl.GuiLabel({x + 24, data_y + 22, w - 260, 20}, fmt.ctprintf("%s", dir))
	rl.GuiLabel({x + 24, data_y + 44, w - 48, 20}, C(reasons[config.data_place()]))
	if rl.GuiButton({x + w - 224, data_y + 2, 200, 34}, C(.Data_Open)) {
		open_folder(dir)
	}
	// optional log of every job and its list
	log_y := data_y + 76
	old_log := app.log_files
	check(app, x + 24, log_y + 6, C(.Settings_Log), &app.log_files, .Tip_Settings_Log)
	if app.log_files != old_log {
		log_enable(app.log_files)
		save_settings(app)
	}
	old_update := app.update_check
	check(app, x + 24, log_y + 46, C(.Settings_Update_Check), &app.update_check, .Tip_Settings_Update_Check)
	if app.update_check != old_update {
		save_settings(app)
	}
	if !os.exists(logs_dir()) {
		rl.GuiDisable()
	}
	if rl.GuiButton({x + w - 224, log_y, 200, 34}, C(.Settings_Log_Open)) {
		open_folder(logs_dir())
	}
	rl.GuiEnable()
	// delete them (Recycle Bin); the size is read again every 2 seconds
	@(static) log_bytes: i64
	@(static) log_count: int
	@(static) log_read_at: f64
	if now := rl.GetTime(); log_read_at == 0 || now - log_read_at > 2 {
		paths, total := log_files()
		log_count, log_bytes, log_read_at = len(paths), total, now
	}
	if log_count == 0 {
		rl.GuiDisable()
	}
	del_label := log_count == 0 ? C(.Settings_Log_Delete_None) : CF(.Settings_Log_Delete, format_bytes(log_bytes))
	if rl.GuiButton({x + w - 224, log_y + 40, 200, 34}, del_label) {
		n, ok := delete_logs()
		set_message(app, ok ? TN(.Settings_Log_Deleted, n, n) : T(.Settings_Log_Delete_Failed))
		log_read_at = 0
	}
	rl.GuiEnable()
	tip(app, {x + w - 224, log_y + 40, 200, 34}, .Tip_Settings_Log_Delete)

	if rl.GuiButton({x + 24, y + h - 50, 220, 34}, C(.Settings_About)) {
		app.settings_open = false
		app.back_to_settings = true
		app.info_box = .About
	}
	if rl.GuiButton({x + 260, y + h - 50, 220, 34}, C(.Bk_Open)) {
		app.settings_open = false
		app.back_to_settings = true
		open_backups(app)
	}
	if rl.GuiButton({x + w - 144, y + h - 50, 120, 34}, C(.Btn_Ok)) || (rl.IsKeyPressed(.ESCAPE) && !app.lang_edit) {
		app.settings_open = false
	}
	if !app.settings_open {
		app.songs_edit = false
		app.user_edit = false
		save_settings(app)
	}
	if !locked {
		rl.GuiUnlock()
	}
	rl.GuiEnable()

	// drawn last, so its open list lies on top
	lang_y := y + 148
	rl.GuiLabel({x + 24, lang_y, 200, 34}, C(.Language))
	old_lang := app.lang_setting
	if rl.GuiDropdownBox({x + w - 224, lang_y, 200, 34}, C(.Lang_Options), &app.lang_setting, app.lang_edit) != 0 {
		app.lang_edit = !app.lang_edit
	}
	if app.lang_edit && rl.IsKeyPressed(.ESCAPE) {
		app.lang_edit = false
	}
	if app.lang_setting != old_lang {
		set_lang(resolve_lang(Lang_Setting(app.lang_setting)))
		save_settings(app)
	}
}

draw_clean_controls :: proc(app: ^App, pad, top: f32, running: bool) -> f32 {
	s := &app.shared
	y := top
	if running {
		rl.GuiDisable()
	}
	// --- options ---
	rl.GuiGroupBox({pad, y, 580, 64}, C(.Group_Delete))
	tip(app, {pad, y - 8, 580, 72}, .Tip_Group_Delete)
	check(app, pad + 16, y + 24, C(.Videos), &app.delete_video, .Tip_Videos)
	check(app, pad + 106, y + 24, C(.Storyboards), &app.delete_storyboard, .Tip_Storyboards)
	check(app, pad + 236, y + 24, C(.Hitsounds), &app.delete_hitsounds, .Tip_Hitsounds)
	check(app, pad + 346, y + 24, C(.Skins), &app.delete_skin, .Tip_Skins)
	check(app, pad + 436, y + 24, C(.Backgrounds), &app.delete_backgrounds, .Tip_Backgrounds)

	rl.GuiGroupBox({pad + 600, y, 340, 64}, C(.Group_Remove_Modes))
	tip(app, {pad + 600, y - 8, 340, 72}, .Tip_Remove_Modes)
	rl.GuiCheckBox({pad + 616, y + 24, 22, 22}, "osu!", &app.remove[.Standard])
	rl.GuiCheckBox({pad + 696, y + 24, 22, 22}, "Taiko", &app.remove[.Taiko])
	rl.GuiCheckBox({pad + 776, y + 24, 22, 22}, "Catch", &app.remove[.Catch])
	rl.GuiCheckBox({pad + 856, y + 24, 22, 22}, "Mania", &app.remove[.Mania])
	y += 80

	check(app, pad, y, C(.Stars_Check), &app.star_filter, .Tip_Stars)
	if !app.star_filter && !running {
		rl.GuiDisable()
	}
	rl.GuiToggleGroup({pad + 230, y - 3, 62, 28}, "osu!;Taiko;Catch;Mania", &app.star_mode)
	app.star_mode = clamp(app.star_mode, 0, 3)
	r := &app.star_ranges[osuclean.Game_Mode(app.star_mode)]
	rl.GuiSliderBar({pad + 500, y + 2, 130, 18}, nil, fmt.ctprintf("%s", stars_text(r[0], 1)), &r[0], 0, STARS_NO_LIMIT)
	rl.GuiLabel({pad + 685, y, 30, 22}, C(.Stars_To))
	max_text := r[1] >= STARS_NO_LIMIT ? C(.Stars_No_Limit) : fmt.ctprintf("%s", stars_text(r[1], 1))
	rl.GuiSliderBar({pad + 715, y + 2, 150, 18}, nil, max_text, &r[1], 0, STARS_NO_LIMIT)
	r[0] = f32(int(r[0] * 10 + 0.5)) / 10
	r[1] = f32(int(r[1] * 10 + 0.5)) / 10
	if r[1] < r[0] {
		r[1] = r[0]
	}
	rl.GuiLabel({pad + 30, y + 28, 910, 20}, star_summary(app))
	check(app, pad + 30, y + 54, C(.Stars_Skip_Graded), &app.star_skip_graded, .Tip_Skip_Graded)
	if !running {
		rl.GuiEnable()
	}
	y += 92

	rl.GuiLabel({pad, y, 370, 22}, C(.Grades_Remove))
	tip(app, {pad, y - 4, 820, 30}, .Grades_Remove_Hint)
	for g in Grade_Choice {
		names := [Grade_Choice]cstring{.SS = "SS", .S = "S", .A = "A", .B = "B", .C = "C", .D = "D"}
		rl.GuiCheckBox({pad + 380 + f32(int(g)) * 70, y, 22, 22}, names[g], &app.remove_grades[g])
	}
	y += 36
	check(app, pad, y, C(.Unranked_Check), &app.remove_unranked, .Tip_Unranked)
	y += 34
	check(app, pad, y, C(.Dup_Check), &app.remove_duplicates, .Tip_Duplicates)
	if !app.remove_duplicates {
		rl.GuiDisable()
	}
	check(app, pad + 480, y, C(.Dup_Outdated), &app.remove_outdated, .Tip_Dup_Outdated)
	if !running {
		rl.GuiEnable()
	}
	y += 46

	// how, next to the buttons that start it
	check(app, pad, y, C(.Recycle), &app.recycle, .Tip_Recycle)
	if running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad + 640, y - 4, 300, 30}, C(.Btn_Extras)) {
		open_extras(app)
	}
	tip(app, {pad + 640, y - 4, 300, 30}, .Tip_Extras)
	rl.GuiEnable()
	y += 36

	// --- actions ---
	if rl.GuiButton({pad, y, 200, 36}, C(.Btn_Preview)) {
		start_clean(app, true)
	}
	tip(app, {pad, y, 200, 36}, .Tip_Preview)
	if rl.GuiButton({pad + 210, y, 160, 36}, C(.Btn_Clean)) {
		if validate(app) && osu_closed(app) {
			app.osz_waiting = len(waiting_osz(songs_path(app)))
			app.confirm_clean = true
		}
	}
	rl.GuiEnable()

	if !running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad + 380, y, 120, 36}, C(.Btn_Cancel)) {
		sync.atomic_store(&s.cancel, true)
	}
	rl.GuiEnable()

	sync.lock(&s.mutex)
	broken_count := len(s.broken)
	sync.unlock(&s.mutex)
	if running || broken_count == 0 {
		rl.GuiDisable()
	}
	label := broken_count > 0 ? CN(.Btn_Redownload_N, broken_count, broken_count) : C(.Btn_Redownload)
	if rl.GuiButton({pad + 640, y, 300, 36}, label) {
		start_redownload(app)
	}
	tip(app, {pad + 640, y, 300, 36}, .Tip_Redownload)
	rl.GuiEnable()
	y += 52
	return y
}

// One line about the Songs folder: where osu!stable is, or what is wrong.
install_hint :: proc(app: ^App) -> cstring {
	switch app.install_kind {
	case .Stable, .Stable_Root:
		return CF(.Hint_Stable, app.install_root != "" ? app.install_root : "?")
	case .Lazer:
		return C(.Hint_Lazer)
	case .Unknown:
		return C(.Hint_Unknown)
	case .Missing:
		return C(.Hint_Tip)
	}
	return ""
}

// Re-checks what kind of folder the Songs path is, when it changed.
update_install :: proc(app: ^App) {
	path := string(cstring(&app.songs_buf[0]))
	if path == string(cstring(&app.checked_path[0])) && path != "" {
		return
	}
	n := copy(app.checked_path[:len(app.checked_path) - 1], path)
	app.checked_path[n] = 0
	kind, root := osuclean.check_install(path)
	delete(app.install_root)
	app.install_root = root
	app.install_kind = kind
	switch kind {
	case .Stable_Root:
		// the osu! folder itself was picked: use its Songs folder
		songs := strings.clone(root, context.temp_allocator)
		set_songs(app, songs)
		set_message(app, T(.Root_Switched))
		app.checked_path = {}
		update_install(app)
	case .Lazer:
		if !app.test_mode || app.shot_lazer {
			app.info_box = .Lazer
		}
	case .Stable:
		fill_user(app)
	case .Unknown, .Missing:
	}
}

// An empty osu! name is taken from osu!.db's header: the account osu!stable
// is logged in with. A name already set (also another player's) stays.
fill_user :: proc(app: ^App) {
	if strings.trim_space(string(cstring(&app.user_buf[0]))) != "" {
		return
	}
	db_path, found := osudb.find_database(songs_path(app), context.temp_allocator)
	if !found {
		return
	}
	name, ok := osudb.player_name(db_path, context.temp_allocator)
	name = strings.trim_space(name)
	if !ok || name == "" {
		return
	}
	n := copy(app.user_buf[:len(app.user_buf) - 1], name)
	app.user_buf[n] = 0
}

Info_Box :: enum {
	None,
	Lazer,
	Osu_Running,
	Osu_Running_Collection,
	Osu_Running_Db,
	About,
}

draw_info_box :: proc(app: ^App) {
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.45))
	title, text: Text
	switch app.info_box {
	case .None:
		return
	case .Lazer:
		title, text = .Lazer_Title, .Lazer_Text
	case .Osu_Running:
		title, text = .Running_Title, .Running_Text
	case .Osu_Running_Collection:
		title, text = .Running_Title, .Col_Running_Text
	case .Osu_Running_Db:
		title, text = .Running_Title, .Played_Running_Text
	case .About:
		title, text = .About_Title, .About_Text
	}
	w, h: f32 = 640, 250
	x, y := (f32(WINDOW_W) - w) / 2, (f32(WINDOW_H) - h) / 2
	body := text == .About_Text ? TF(.About_Text, version.VERSION, version.AUTHOR) : T(text)
	if app.info_box == .About {
		h = 400
		y = (f32(WINDOW_H) - h) / 2
	}
	rl.GuiPanel({x, y, w, h}, C(title))
	ly := y + 40
	for l in strings.split_lines_iterator(&body) {
		rl.GuiLabel({x + 24, ly, w - 48, 20}, fmt.ctprintf("%s", l))
		ly += 20
	}
	if app.info_box == .About && rl.GuiButton({x + 24, y + h - 50, 240, 34}, C(.About_Mirror)) {
		rl.OpenURL("https://mirror.nekoha.moe/")
	}
	// the source code, releases and issues
	if app.info_box == .About && rl.GuiButton({x + 276, y + h - 50, 200, 34}, C(.About_Repo)) {
		rl.OpenURL(version.REPO)
	}
	if rl.GuiButton({x + w - 144, y + h - 50, 120, 34}, C(.Btn_Ok)) {
		app.info_box = .None
	}
}

// Deleting while osu! runs leaves its in-memory beatmap list stale.
osu_closed :: proc(app: ^App) -> bool {
	root := app.install_kind == .Stable ? app.install_root : ""
	if osuclean.osu_stable_running(root) {
		app.info_box = .Osu_Running
		return false
	}
	return true
}

// "osu! (converts) 0.0-3.2*  ·  Catch 0.0-4.1*  ·  Taiko, Mania: all"
star_summary :: proc(app: ^App) -> cstring {
	names := [osuclean.Game_Mode]string{.Standard = T(.Stars_Osu_Converts), .Taiko = "Taiko", .Catch = "Catch", .Mania = "Mania"}
	b := strings.builder_make(context.temp_allocator)
	kept := T(.Stars_Kept)
	strings.write_string(&b, kept)
	all: [dynamic]string
	all.allocator = context.temp_allocator
	for r, m in app.star_ranges {
		if r[0] <= 0 && r[1] >= STARS_NO_LIMIT {
			append(&all, m == .Standard ? "osu!" : names[m])
			continue
		}
		if strings.builder_len(b) > len(kept) {
			strings.write_string(&b, "   ·   ")
		}
		hi := r[1] >= STARS_NO_LIMIT ? T(.Stars_No_Limit) : stars_text(r[1], 1)
		fmt.sbprintf(&b, "%s %s - %s", names[m], stars_text(r[0], 1), hi)
	}
	if len(all) > 0 {
		if strings.builder_len(b) > len(kept) {
			strings.write_string(&b, "   ·   ")
		}
		strings.write_string(&b, TF(.Stars_All, strings.join(all[:], ", ", context.temp_allocator)))
	}
	strings.write_string(&b, T(.Stars_Outside))
	return strings.to_cstring(&b)
}

draw_confirm :: proc(app: ^App) {
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.4))
	where_to := T(app.recycle ? .Confirm_Recycle : .Confirm_Delete)
	bg_note := app.delete_backgrounds ? T(.Confirm_Backgrounds) : ""
	if app.remove_unranked {
		bg_note = fmt.tprintf("%s%s", bg_note, T(.Confirm_Unranked))
	}
	if app.remove_duplicates {
		bg_note = fmt.tprintf("%s%s", bg_note, T(app.remove_outdated ? .Confirm_Duplicates_Outdated : .Confirm_Duplicates))
	}
	if g := remove_grade_groups(app); g != {} {
		bg_note = fmt.tprintf("%s%s", bg_note, TF(.Confirm_Grades, grade_groups_text(g)))
	}
	if app.install_kind == .Unknown {
		bg_note = fmt.tprintf("%s%s", bg_note, T(.Confirm_Unknown))
	}
	if app.osz_waiting > 0 {
		bg_note = fmt.tprintf("%s%s", bg_note, TN(.Confirm_Osz, app.osz_waiting, app.osz_waiting))
	}
	msg := CF(.Confirm_Text, cstring(&app.songs_buf[0]), where_to, bg_note)
	active: c.int
	res := rl.GuiMessageBox({WINDOW_W / 2 - 320, WINDOW_H / 2 - 160, 640, 320}, C(.Confirm_Title), msg, C(.Confirm_Buttons), &active)
	// raygui 5: the result is 1 for every button, the window's X included;
	// which one was pressed is in `active` (1 = Clean now, 2 = cancel, 0 = X).
	// Only button 1 acts: cancel, X and Escape just close.
	switch {
	case res != 0 && active == 1:
		app.confirm_clean = false
		if osu_closed(app) { // osu! may have been started meanwhile
			start_clean(app, false)
		}
	case res != 0, rl.IsKeyPressed(.ESCAPE):
		app.confirm_clean = false
	}
}

// A question of the running clean job about the Recycle Bin (see ask_user).
draw_ask :: proc(app: ^App) {
	s := &app.shared
	kind := sync.atomic_load(&s.ask)
	sync.lock(&s.mutex)
	need, room, whole, evict := format_bytes(s.ask_need), format_bytes(s.ask_room), format_bytes(s.ask_max), format_bytes(s.ask_evict)
	drive := strings.clone(s.ask_drive, context.temp_allocator)
	can_evict, policy := s.ask_can_evict, s.ask_policy
	sync.unlock(&s.mutex)

	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.4))
	title, msg, buttons: cstring
	answers: []Ask_Answer
	switch kind {
	case .None:
		return
	case .Bin_None:
		title, msg, buttons = C(.Ask_None_Title), CF(.Ask_None_Text, drive, need), C(.Ask_Permanent_Buttons)
		answers = {.Permanent, .Cancel}
	case .Bin_Off:
		title, msg, buttons = C(.Ask_Off_Title), CF(.Ask_Off_Text, drive, need), C(.Ask_Permanent_Buttons)
		answers = {.Permanent, .Cancel}
	case .Bin_Too_Big:
		title, msg, buttons = C(.Ask_Too_Big_Title), CF(.Ask_Too_Big_Text, need, drive, whole), C(.Ask_Permanent_Buttons)
		answers = {.Permanent, .Cancel}
	case .Bin_Evicts:
		title, msg, buttons = C(.Ask_Evicts_Title), CF(.Ask_Evicts_Text, need, drive, room, evict), C(.Ask_Evicts_Buttons)
		answers = {.Evict, .Cancel}
	case .Bin_Unknown:
		title, msg, buttons = C(.Ask_Unknown_Title), CF(.Ask_Unknown_Text, drive), C(.Ask_Unknown_Buttons)
		answers = {.Go_On, .Cancel}
	case .Bin_Full:
		title, msg = C(.Ask_Full_Title), CF(.Ask_Full_Text, drive, need, room)
		if can_evict {
			buttons = C(.Ask_Full_Buttons_Evict)
			answers = {.Evict, .Permanent, .Cancel}
		} else {
			buttons = C(.Ask_Full_Buttons)
			answers = {.Permanent, .Cancel}
		}
	}
	if policy {
		msg = fmt.ctprintf("%s%s", msg, T(.Ask_Policy_Note))
	}
	// buttons one below the other: their texts say what happens, which is long
	labels := strings.split(string(buttons), ";", context.temp_allocator)
	lines := strings.count(string(msg), "\n") + 1
	w := f32(720)
	msg_h := f32(lines) * 30 + 8 // raygui draws about 30 px per line
	h := 24 + 16 + msg_h + 16 + f32(len(labels)) * 44 + 8
	x, y := (f32(WINDOW_W) - w) / 2, (f32(WINDOW_H) - h) / 2
	// the close button and Escape give the safe answer: nothing more happens
	answer, answered := Ask_Answer.Cancel, false
	if rl.GuiWindowBox({x, y, w, h}, title) != 0 || rl.IsKeyPressed(.ESCAPE) {
		answered = true
	}
	rl.GuiLabel({x + 28, y + 24 + 16, w - 56, msg_h}, msg)
	by := y + 24 + 16 + msg_h + 16
	for label, i in labels {
		if rl.GuiButton({x + 28, by, w - 56, 36}, fmt.ctprintf("%s", label)) && i < len(answers) {
			answer, answered = answers[i], true
		}
		by += 44
	}
	if answered {
		sync.atomic_store(&s.answer, answer)
		sync.atomic_store(&s.ask, Ask_Kind.None)
	}
}

start_clean :: proc(app: ^App, dry_run: bool) {
	if !validate(app) {
		return
	}
	save_settings(app)
	opts := osuclean.Options {
		keep_video      = !app.delete_video,
		keep_storyboard = !app.delete_storyboard,
		keep_hitsounds  = !app.delete_hitsounds,
		keep_skin       = !app.delete_skin,
		delete_backgrounds = app.delete_backgrounds,
		stars           = {enabled = app.star_filter, skip_graded = app.star_skip_graded},
	}
	for r, m in app.star_ranges {
		opts.stars.ranges[m] = {min_stars = r[0], max_stars = r[1] >= STARS_NO_LIMIT ? 0 : r[1]}
	}
	for on, mode in app.remove {
		if on {
			opts.remove_modes += {mode}
		}
	}
	opts.grades.remove = remove_grade_groups(app)
	app.job_kind = .Clean
	app.job_tab = c.int(Tab.Clean)
	app.job_dry_run = dry_run
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	user := strings.trim_space(string(cstring(&app.user_buf[0])))
	waiting := len(waiting_osz(songs_path(app)))
	start_job({kind = .Clean, shared = &app.shared, songs = songs_path(app), osz_waiting = waiting, opts = opts, dry_run = dry_run, recycle = app.recycle, username = strings.clone(user), remove_unranked = app.remove_unranked, remove_duplicates = app.remove_duplicates, remove_outdated = app.remove_duplicates && app.remove_outdated})
}

remove_grade_groups :: proc(app: ^App) -> (g: osuclean.Grade_Groups) {
	for on, choice in app.remove_grades {
		if on {
			g += {osuclean.Grade_Group(int(choice))}
		}
	}
	return
}

// "SS, S" for a set of grades.
grade_groups_text :: proc(g: osuclean.Grade_Groups) -> string {
	b := strings.builder_make(context.temp_allocator)
	for x in g {
		if strings.builder_len(b) > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, "%v", x)
	}
	return strings.to_string(b)
}

start_redownload :: proc(app: ^App) {
	s := &app.shared
	if !osu_closed(app) {
		return
	}
	sync.lock(&s.mutex)
	broken := make([]string, len(s.broken))
	copy(broken, s.broken[:]) // the strings stay owned by Shared until the next clean
	sync.unlock(&s.mutex)

	app.job_kind = .Redownload
	app.job_tab = c.int(Tab.Clean)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	start_job({kind = .Redownload, shared = s, songs = songs_path(app), no_video = app.delete_video, broken = broken})
}

validate :: proc(app: ^App) -> bool {
	update_install(app)
	if !os.is_directory(songs_path(app)) {
		set_message(app, T(.Folder_Missing))
		return false
	}
	if app.install_kind == .Lazer {
		app.info_box = .Lazer
		return false
	}
	if app.remove[.Standard] && app.remove[.Taiko] && app.remove[.Catch] && app.remove[.Mania] {
		set_message(app, T(.All_Modes))
		return false
	}
	return true
}

// the worker keeps this string for the whole job, so it lives on the heap
songs_path :: proc(app: ^App) -> string {
	@(static) path: string
	delete(path)
	path = strings.clone(string(cstring(&app.songs_buf[0])))
	return path
}

set_songs :: proc(app: ^App, path: string) {
	n := min(len(path), len(app.songs_buf) - 1)
	copy(app.songs_buf[:], path[:n])
	app.songs_buf[n] = 0
	ui_font_note(&app.font, path)
}

set_message :: proc(app: ^App, msg: string) {
	delete(app.message)
	app.message = strings.clone(msg)
}

handle_drop :: proc(app: ^App) {
	if !rl.IsFileDropped() {
		return
	}
	files := rl.LoadDroppedFiles()
	defer rl.UnloadDroppedFiles(files)
	if files.count > 0 && !sync.atomic_load(&app.shared.running) {
		path := string(files.paths[0])
		if os.is_directory(path) {
			set_songs(app, path)
			set_message(app, "")
		} else {
			load_import(app, path) // a collection.db to import
		}
	}
}

// new result lines may contain characters the font doesn't have yet
note_new_lines :: proc(app: ^App) {
	s := &app.shared
	sync.guard(&s.mutex)
	if app.noted_lines > len(s.lines) {
		app.noted_lines = 0
	}
	for l in s.lines[app.noted_lines:] {
		ui_font_note(&app.font, string(l))
	}
	app.noted_lines = len(s.lines)
}

// "4.5*" in English, "4,5*" in German
stars_text :: proc(stars: f32, decimals: int) -> string {
	return decimal(fmt.tprintf("%.*f*", decimals, stars))
}

// the decimal point of a formatted number as the language writes it:
// a comma in German
decimal :: proc(t: string) -> string {
	if get_lang() != .DE {
		return t
	}
	r, _ := strings.replace_all(t, ".", ",", context.temp_allocator)
	return r
}
