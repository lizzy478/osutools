// Command line switches for automated screenshots and tests. Compiled in only
// with -define:TEST_HOOKS=true (build.bat test); release builds ignore all arguments.
package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

import grades "../grades"
import osuclean "../osuclean"

TEST_HOOKS :: #config(TEST_HOOKS, false)

Test_Run :: struct {
	shot_path:    string, // save a screenshot when idle, then exit
	auto_preview: bool,
	auto_scan:    bool,
	try_clean:    bool,
	auto_select:  bool, // "show missing" at start
	auto_splits:  bool, // "stable / web" at start
	auto_list:    bool, // "list maps" at start
	auto_only_mods: bool, // "passed only with these mods" at start
	auto_no_fc:   bool, // "without a full combo" at start
	auto_fc_ss:   bool, // "full combo, no SS" at start
	auto_history: bool, // "counter check history" at start
	auto_download: bool, // then download what it found
	auto_search:  bool, // download tab: search the mirror at start (--dl-search <text>)
	search_confirm: bool, // then open the download question
	then_clean:   bool, // after the preview: "Clean now" without the confirm box
	auto_db:      bool, // run the osu!.db check at start
	auto_online:  bool, // then ask the mirror about the candidates
	auto_replace: bool, // then replace the outdated sets it found
	auto_online_all: bool, // ask the mirror about every set at start (use --limit)
	then_collection: bool, // after a grades list: save it as osu! collections
	auto_db_grades: bool, // compare osu!'s grades with the scan at start
	auto_played:  bool, // played / unplayed check at start
	played_write: bool, // then open the "write osu!.db" question
	played_yes:   bool, // and answer it with yes (writes osu!.db!)
	rebuild:      bool, // open the "let osu! rebuild osu!.db" question
	rebuild_yes:  bool, // and answer it with yes (puts osu!.db aside!)
	auto_farm:    bool, // score farming search at start
	songs_later:  string, // set this Songs folder only after the start, as typed in the settings
	imp_check:    bool, // collection import: check the loaded file at start (--import <file>)
	imp_save:     bool, // then take its collections over (after the download, if any)
	imp_yes:      bool, // and overwrite collections of the same name without the question
}

// --shot means test mode: settings are neither read nor written
slice_contains_shot :: proc() -> bool {
	return slice.contains(os.args, "--shot")
}

// osutools --songs <dir> [--preview] [--lang de] ... --shot <file.png>
parse_test_args :: proc(app: ^App) -> (t: Test_Run) {
	argv := os.args[1:]
	for i := 0; i < len(argv); i += 1 {
		switch argv[i] {
		case "--songs":
			if i + 1 < len(argv) {
				set_songs(app, argv[i + 1])
				i += 1
			}
		case "--shot":
			if i + 1 < len(argv) {
				t.shot_path = argv[i + 1]
				i += 1
			}
		case "--preview":
			t.auto_preview = true
		case "--about":
			app.info_box = .About
		case "--lazer-box":
			app.shot_lazer = true
		case "--try-clean":
			// test: press "Clean now" (stops at the osu!-running check or the confirm box)
			t.try_clean = true
		case "--delete-backgrounds":
			app.delete_backgrounds = true
		case "--lang":
			if i + 1 < len(argv) {
				app.lang_setting = argv[i + 1] == "de" ? 2 : 1
				set_lang(resolve_lang(Lang_Setting(app.lang_setting)))
				i += 1
			}
		case "--remove":
			// test: tick modes in "remove difficulties of these modes", e.g. taiko,mania
			if i + 1 < len(argv) {
				for m in osuclean.Game_Mode {
					names := [osuclean.Game_Mode]string{.Standard = "std", .Taiko = "taiko", .Catch = "catch", .Mania = "mania"}
					app.remove[m] = strings.contains(argv[i + 1], names[m])
				}
				i += 1
			}
		case "--grade-modes":
			// test: modes ticked in the grade tab, e.g. std
			if i + 1 < len(argv) {
				for m in osuclean.Game_Mode {
					names := [osuclean.Game_Mode]string{.Standard = "std", .Taiko = "taiko", .Catch = "catch", .Mania = "mania"}
					app.grade_modes[m] = strings.contains(argv[i + 1], names[m])
				}
				i += 1
			}
		case "--remove-grades":
			// test: tick grades in the clean tab, e.g. SS,S
			if i + 1 < len(argv) {
				for g in Grade_Choice {
					for part in strings.split(argv[i + 1], ",", context.temp_allocator) {
						if part == fmt.tprintf("%v", g) {
							app.remove_grades[g] = true
						}
					}
				}
				i += 1
			}
		case "--then-clean":
			// test: preview, then clean with the preview's plan (no confirm box)
			t.auto_preview = true
			t.then_clean = true
		case "--no-recycle":
			app.recycle = false
		case "--ask":
			// test: show a Recycle Bin question (off, none, big, policy, evict, unknown, full, full-evict)
			if i + 1 < len(argv) {
				s := &app.shared
				s.ask_need, s.ask_room, s.ask_max, s.ask_evict = 25 << 30, 3 << 30, 20 << 30, 22 << 30
				s.ask_can_evict = argv[i + 1] == "full-evict"
				set_text(&s.ask_drive, "D:\\")
				switch argv[i + 1] {
				case "big":     s.ask = .Bin_Too_Big
				case "evict":   s.ask = .Bin_Evicts
				case "unknown": s.ask = .Bin_Unknown
				case "none":    s.ask = .Bin_None
				case "policy":  s.ask, s.ask_policy = .Bin_Too_Big, true
				case "full", "full-evict": s.ask = .Bin_Full
				case:           s.ask = .Bin_Off
				}
				i += 1
			}
		case "--refill":
			app.refill_sets = true
		case "--full-scan":
			app.full_scan = true
		case "--unranked":
			app.remove_unranked = true
		case "--hover":
			// test: pretend the mouse rests at x,y (shows the tooltip there)
			if i + 1 < len(argv) {
				parts := strings.split(argv[i + 1], ",", context.temp_allocator)
				if len(parts) == 2 {
					x, _ := strconv.parse_f32(parts[0])
					y, _ := strconv.parse_f32(parts[1])
					app.tip.test_mouse = [2]f32{x, y}
				}
				i += 1
			}
		case "--duplicates":
			app.remove_duplicates = true
		case "--outdated-copies":
			app.remove_duplicates = true
			app.remove_outdated = true
		case "--skip-graded":
			app.star_skip_graded = true
		case "--tab-clean":
			app.tab = c.int(Tab.Clean)
		case "--tab-download":
			app.tab = c.int(Tab.Download)
		case "--tab-grades":
			app.tab = c.int(Tab.Grades)
		case "--tab-db":
			app.tab = c.int(Tab.Database)
		case "--db-check":
			// test: run the osu!.db check at start
			app.tab = c.int(Tab.Database)
			t.auto_db = true
		case "--db-online":
			// test: osu!.db check, then the online check of its candidates
			app.tab = c.int(Tab.Database)
			t.auto_db = true
			t.auto_online = true
		case "--db-replace":
			// test: --db-online, then "Replace outdated sets" (downloads, recycles old folders!)
			app.tab = c.int(Tab.Database)
			t.auto_db = true
			t.auto_online = true
			t.auto_replace = true
		case "--db-online-all":
			// test: the full online check (resumable cache in the data folder)
			app.tab = c.int(Tab.Database)
			t.auto_online_all = true
		case "--recheck":
			app.online_recheck = true
		case "--db-quick":
			app.db_contents = false
		case "--settings":
			app.settings_open = true
		case "--settings-lang":
			// test: settings with the language list open
			app.settings_open = true
			app.lang_edit = true
		case "--setup":
			open_setup(app)
		case "--setup-stored":
			// test: the dialog as it looks with saved credentials (fake values)
			app.cred_id, app.cred_secret = "12345", "not-really-encrypted"
			open_setup(app)
		case "--setup-try":
			// test: fill in a wrong id/secret and press "Test & save"
			open_setup(app)
			copy(app.setup.id_buf[:], "12345")
			copy(app.setup.secret_buf[:], "not-a-real-secret")
			app.setup.testing = 1
		case "--user":
			if i + 1 < len(argv) {
				n := min(len(argv[i + 1]), len(app.user_buf) - 1)
				copy(app.user_buf[:], argv[i + 1][:n])
				app.user_buf[n] = 0
				i += 1
			}
		case "--scan":
			t.auto_scan = true
		case "--show-missing":
			t.auto_select = true
		case "--played":
			// test: played/unplayed check; "played", "unplayed" or "both"
			app.tab = c.int(Tab.Database)
			t.auto_played = true
			if i + 1 < len(argv) {
				app.mark_played = argv[i + 1] != "unplayed" && argv[i + 1] != "dates"
				app.mark_unplayed = argv[i + 1] != "played" && argv[i + 1] != "dates"
				i += 1
			}
		case "--extras":
			// test: the replays / screenshots / thumbnails dialog; with a list
			// like "r,s,t" those parts are ticked
			open_extras(app)
			if i + 1 < len(argv) && !strings.has_prefix(argv[i + 1], "--") {
				for part in strings.split(argv[i + 1], ",", context.temp_allocator) {
					k: Extra_Kind
					switch part {
					case "r": k = .Replays
					case "s": k = .Screenshots
					case "t": k = .Thumbnails
					case: continue
					}
					app.extras.parts[k].on = app.extras.parts[k].count > 0
				}
				i += 1
			}
		case "--extras-no-backup":
			app.extras.backup_first = false
		case "--extras-yes":
			app.extras.auto_yes = true
		case "--backups":
			open_backups(app)
		case "--backup-now":
			open_backups(app)
			app.backups.auto_now = true
		case "--backup-maps":
			// test: press "Back up the map list"
			open_backups(app)
			app.backups.auto_maps = true
		case "--restore":
			// test: open the restore dialog for backup number N of the list (0 = newest)
			open_backups(app)
			if i + 1 < len(argv) {
				n, _ := strconv.parse_int(argv[i + 1])
				if n >= 0 && n < len(app.backups.entries) {
					app.backups.active = c.int(n)
					app.backups.restore_test = true
				}
				i += 1
			}
		case "--restore-yes":
			app.backups.restore.auto_yes = true
		case "--backup-prune":
			app.backups.auto_prune = true
		case "--rebuild":
			app.tab = c.int(Tab.Database)
			t.rebuild = true
		case "--rebuild-yes":
			app.tab = c.int(Tab.Database)
			t.rebuild = true
			t.rebuild_yes = true
		case "--played-ask":
			t.played_write = true
		case "--played-yes":
			t.played_write = true
			t.played_yes = true
		case "--db-grades":
			app.tab = c.int(Tab.Database)
			t.auto_db_grades = true
		case "--farm":
			// test: score farming search; optional "catch", "osu" or "taiko"
			app.tab = c.int(Tab.Score_Farm)
			t.auto_farm = true
			if i + 1 < len(argv) && !strings.has_prefix(argv[i + 1], "--") {
				switch argv[i + 1] {
				case "osu":   app.farm_mode = 0
				case "taiko": app.farm_mode = 1
				case "catch": app.farm_mode = 2
				}
			}
		case "--theme":
			// test: colour scheme light, dark or cute (theme.odin)
			if i + 1 < len(argv) {
				switch argv[i + 1] {
				case "dark": apply_theme(.Dark)
				case "cute": apply_theme(.Cute)
				case:        apply_theme(.Light)
				}
				i += 1
			}
		case "--songs-later":
			if i + 1 < len(argv) {
				t.songs_later = argv[i + 1]
				i += 1
			}
		case "--update-latest":
			// test: pretend GitHub named this as the latest release, e.g. 0.41.0
			if i + 1 < len(argv) {
				delete(app.update_latest)
				app.update_latest = strings.clone(argv[i + 1])
				i += 1
			}
		case "--update-check":
			// test: ask GitHub now, whatever the date
			start_update_check(app, true)
		case "--farm-tab":
			app.tab = c.int(Tab.Score_Farm)
		case "--log":
			app.log_files = true
		case "--farm-filter":
			// test: "stars,minutes,million[,mods][,NEW|NOSS|NOFC][,CONV]", e.g. 5,5,10,HR (0 = no limit)
			if i + 1 < len(argv) {
				parts := strings.split(argv[i + 1], ",", context.temp_allocator)
				if len(parts) >= 3 {
					st, _ := strconv.parse_f32(parts[0])
					mi, _ := strconv.parse_f32(parts[1])
					mn, _ := strconv.parse_f32(parts[2])
					app.farm_stars = st > 0 ? st : STARS_NO_LIMIT
					app.farm_length = mi > 0 ? mi : FARM_LEN_NO_LIMIT
					app.farm_min = mn
				}
				for p in parts[min(3, len(parts)):] {
					if p == "NEW" {
						app.farm_exclude = .Graded
					}
					if p == "NOSS" {
						app.farm_exclude = .SS
					}
					if p == "NOFC" {
						app.farm_exclude = .FC
					}
					if p == "CONV" {
						app.farm_taiko_converts = true
					}
					for m in Farm_Mod {
						if p == fmt.tprintf("%v", m) {
							app.farm_mods[m] = true
						}
					}
				}
			}
		case "--splits":
			t.auto_splits = true
		case "--list-grades":
			// test: list maps with these grades, e.g. S,SH (API names)
			app.tab = c.int(Tab.Grades)
			if i + 1 < len(argv) {
				for part in strings.split(argv[i + 1], ",", context.temp_allocator) {
					if r, ok := grades.parse_rank(strings.trim_space(part)); ok {
						app.list_ranks[r] = true
					}
				}
				t.auto_list = true
				i += 1
			}
		case "--only-mods":
			app.tab = c.int(Tab.Grades)
			t.auto_only_mods = true
		case "--only-mods-all":
			// test: "passed only with these mods" with all ticked mods per score
			app.tab = c.int(Tab.Grades)
			app.less_mods_all = true
			t.auto_only_mods = true
		case "--less-mods":
			// test: tick exactly these, e.g. EZ,NF
			if i + 1 < len(argv) {
				for m in Less_Mod {
					app.less_mods[m] = strings.contains(argv[i + 1], fmt.tprintf("%v", m))
				}
				i += 1
			}
		case "--fc-no-ss":
			app.tab = c.int(Tab.Grades)
			t.auto_fc_ss = true
		case "--no-fc":
			app.tab = c.int(Tab.Grades)
			t.auto_no_fc = true
		case "--modes":
			// test: grades tab modes, e.g. taiko or osu,fruits (API names)
			if i + 1 < len(argv) {
				app.grade_modes = {}
				for part in strings.split(argv[i + 1], ",", context.temp_allocator) {
					if m, ok := grades.mode_from_api(strings.trim_space(part)); ok {
						app.grade_modes[m] = true
					}
				}
				i += 1
			}
		case "--scores":
			// test: the score view of this beatmap id
			if i + 1 < len(argv) {
				id, _ := strconv.parse_int(argv[i + 1])
				open_scores(app, id)
				i += 1
			}
		case "--then-collection":
			t.then_collection = true
		case "--history":
			t.auto_history = true
		case "--list-stable":
			app.list_stable = true
		case "--dl-stable":
			app.dl_stable = true
		case "--dl-search":
			// test: mirror search with this text at start
			app.tab = c.int(Tab.Download)
			app.dl_source = c.int(Download_Source.Search)
			t.auto_search = true
			if i + 1 < len(argv) {
				n := min(len(argv[i + 1]), len(app.search_buf) - 1)
				copy(app.search_buf[:], argv[i + 1][:n])
				app.search_buf[n] = 0
				i += 1
			}
		case "--search-modes":
			// test: comma list of osu,taiko,catch,mania
			if i + 1 < len(argv) {
				app.search_modes = {}
				for part in strings.split(argv[i + 1], ",", context.temp_allocator) {
					switch part {
					case "osu":   app.search_modes[.Standard] = true
					case "taiko": app.search_modes[.Taiko] = true
					case "catch": app.search_modes[.Catch] = true
					case "mania": app.search_modes[.Mania] = true
					}
				}
				i += 1
			}
		case "--import":
			// test: load this collection.db into the download tab
			if i + 1 < len(argv) {
				load_import(app, argv[i + 1])
				i += 1
			}
		case "--import-only":
			// test: tick only the collection with this index (0 = first)
			if i + 1 < len(argv) {
				n, _ := strconv.parse_int(argv[i + 1])
				for &on, j in app.imp.on {
					on = j == n
				}
				i += 1
			}
		case "--import-check":
			t.imp_check = true
		case "--import-download":
			t.auto_download = true
		case "--import-save":
			t.imp_save = true
		case "--import-yes":
			t.imp_yes = true
		case "--dl-confirm":
			t.search_confirm = true
		case "--download-ids":
			// test: download these set ids (comma list) as if "show missing" had listed them
			if i + 1 < len(argv) {
				for part in strings.split(argv[i + 1], ",", context.temp_allocator) {
					if id, ok := strconv.parse_int(part); ok {
						append(&app.shared.missing, id)
					}
				}
				t.auto_download = true
				i += 1
			}
		case "--download-missing":
			t.auto_select = true
			t.auto_download = true
		case "--limit":
			if i + 1 < len(argv) {
				app.test_limit, _ = strconv.parse_int(argv[i + 1])
				i += 1
			}
		case "--stars":
			if i + 2 < len(argv) {
				app.star_filter = true
				lo, _ := strconv.parse_f32(argv[i + 1])
				hi, _ := strconv.parse_f32(argv[i + 2])
				for &r in app.star_ranges {
					r = {lo, hi}
				}
				i += 2
			}
		}
	}
	return
}
