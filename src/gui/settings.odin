package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

import config "../config"
import grades "../grades"
import osuclean "../osuclean"

// Settings are kept in osutools.ini in the data folder (config.data_dir), as key=value lines.

@(private = "file")
settings_path :: proc(name := config.INI_NAME) -> string {
	return strings.concatenate({config.data_dir(context.temp_allocator), "\\", name}, context.temp_allocator)
}

// Shows a message when the file can't be written (once, until it works again).
save_settings :: proc(app: ^App) {
	if app.test_mode {
		return
	}
	b := strings.builder_make(context.temp_allocator)
	flag :: proc(b: ^strings.Builder, key: string, v: bool) {
		fmt.sbprintfln(b, "%s=%d", key, v ? 1 : 0)
	}
	fmt.sbprintfln(&b, "songs=%s", cstring(&app.songs_buf[0]))
	fmt.sbprintfln(&b, "user=%s", cstring(&app.user_buf[0]))
	flag(&b, "delete_video", app.delete_video)
	flag(&b, "delete_storyboard", app.delete_storyboard)
	flag(&b, "delete_hitsounds", app.delete_hitsounds)
	flag(&b, "delete_skin", app.delete_skin)
	flag(&b, "delete_backgrounds", app.delete_backgrounds)
	for on, m in app.remove {
		flag(&b, fmt.tprintf("remove_mode_%d", int(m)), on)
	}
	flag(&b, "recycle", app.recycle)
	fmt.sbprintfln(&b, "remove_grades=%s", grade_groups_text(remove_grade_groups(app)))
	flag(&b, "star_filter", app.star_filter)
	flag(&b, "star_skip_graded", app.star_skip_graded)
	flag(&b, "remove_unranked", app.remove_unranked)
	flag(&b, "remove_duplicates", app.remove_duplicates)
	flag(&b, "remove_outdated", app.remove_outdated)
	flag(&b, "db_contents", app.db_contents)
	for r, m in app.star_ranges {
		fmt.sbprintfln(&b, "stars_%d=%.1f-%.1f", int(m), r[0], r[1])
	}
	fmt.sbprintfln(&b, "star_mode=%d", app.star_mode)
	for on, m in app.grade_modes {
		flag(&b, fmt.tprintf("grade_mode_%d", int(m)), on)
	}
	flag(&b, "converts", app.converts)
	for on, g in app.want {
		flag(&b, fmt.tprintf("want_%v", g), on)
	}
	flag(&b, "grade_no_video", app.grade_no_video)
	flag(&b, "refill_sets", app.refill_sets)
	flag(&b, "dl_stable", app.dl_stable)
	fmt.sbprintfln(&b, "dl_source=%d", app.dl_source)
	if app.imp.dir != "" {
		fmt.sbprintfln(&b, "import_dir=%s", app.imp.dir)
	}
	fmt.sbprintfln(&b, "search=%s", cstring(&app.search_buf[0]))
	for on, st in app.search_status {
		flag(&b, fmt.tprintf("search_status_%v", st), on)
	}
	for on, m in app.search_modes {
		flag(&b, fmt.tprintf("search_mode_%d", int(m)), on)
	}
	flag(&b, "list_stable", app.list_stable)
	for on, r in app.list_ranks {
		flag(&b, fmt.tprintf("list_%v", r), on)
	}
	for on, m in app.less_mods {
		flag(&b, fmt.tprintf("only_mod_%v", m), on)
	}
	flag(&b, "only_mods_all", app.less_mods_all)
	fmt.sbprintfln(&b, "farm_mode=%d", app.farm_mode)
	flag(&b, "farm_converts", app.farm_converts)
	flag(&b, "farm_taiko_converts", app.farm_taiko_converts)
	fmt.sbprintfln(&b, "farm_stars=%.1f", app.farm_stars)
	fmt.sbprintfln(&b, "farm_length=%.0f", app.farm_length)
	fmt.sbprintfln(&b, "farm_min=%.1f", app.farm_min)
	flag(&b, "farm_ranked", app.farm_ranked)
	flag(&b, "farm_gain", app.farm_gain)
	fmt.sbprintfln(&b, "farm_exclude=%d", app.farm_exclude)
	flag(&b, "log_files", app.log_files)
	flag(&b, "update_check", app.update_check)
	if app.update_time > 0 {
		fmt.sbprintfln(&b, "update_time=%d", app.update_time)
		fmt.sbprintfln(&b, "update_latest=%s", app.update_latest)
	}
	for on, m in app.farm_mods {
		flag(&b, fmt.tprintf("farm_mod_%v", m), on)
	}
	fmt.sbprintfln(&b, "tab=%d", app.tab)
	lang_names := [3]string{"auto", "en", "de"}
	fmt.sbprintfln(&b, "language=%s", lang_names[clamp(app.lang_setting, 0, 2)])
	theme_names := [Theme]string{.Light = "light", .Dark = "dark", .Cute = "cute"}
	fmt.sbprintfln(&b, "theme=%s", theme_names[current_theme])
	if app.cred_id != "" && app.cred_secret != "" {
		fmt.sbprintfln(&b, "%s=%s", config.KEY_CLIENT_ID, app.cred_id)
		fmt.sbprintfln(&b, "%s=%s", config.KEY_SECRET, app.cred_secret)
	}
	path := settings_path()
	if os.write_entire_file(path, strings.to_string(b)) != nil {
		if !app.save_failed {
			app.save_failed = true
			set_message(app, TF(.Save_Failed, path))
		}
	} else {
		app.save_failed = false
	}
}

load_settings :: proc(app: ^App) {
	if app.test_mode {
		return
	}
	data, err := os.read_entire_file(settings_path(), context.temp_allocator)
	if err != nil {
		return
	}
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		eq := strings.index_byte(line, '=')
		if eq < 0 {
			continue
		}
		key, value := line[:eq], strings.trim_space(line[eq + 1:])
		on := value == "1"
		switch key {
		case "songs":
			if value != "" {
				set_songs(app, value)
			}
		case "user":
			n := min(len(value), len(app.user_buf) - 1)
			copy(app.user_buf[:], value[:n])
			app.user_buf[n] = 0
		case "delete_video":      app.delete_video = on
		case "delete_storyboard": app.delete_storyboard = on
		case "delete_hitsounds":  app.delete_hitsounds = on
		case "delete_skin":       app.delete_skin = on
		case "delete_backgrounds": app.delete_backgrounds = on
		case "recycle":           app.recycle = on
		case "star_filter":       app.star_filter = on
		case "star_skip_graded":  app.star_skip_graded = on
		case "remove_unranked":   app.remove_unranked = on
		case "remove_duplicates": app.remove_duplicates = on
		case "remove_outdated":   app.remove_outdated = on
		case "db_contents":       app.db_contents = on
		case "theme":
			switch value {
			case "dark": apply_theme(.Dark)
			case "cute": apply_theme(.Cute)
			case:        apply_theme(.Light)
			}
		case "language":
			switch value {
			case "en": app.lang_setting = 1
			case "de": app.lang_setting = 2
			case:      app.lang_setting = 0
			}
		case "star_mode":
			if v, ok := strconv.parse_int(value); ok && v >= 0 && v <= 3 {
				app.star_mode = i32(v)
			}
		case "converts":          app.converts = on
		case "grade_no_video":    app.grade_no_video = on
		case "refill_sets":       app.refill_sets = on
		case "dl_stable":         app.dl_stable = on
		case "list_stable":       app.list_stable = on
		case "farm_converts":     app.farm_converts = on
		case "farm_taiko_converts": app.farm_taiko_converts = on
		case "farm_ranked":       app.farm_ranked = on
		case "farm_gain":         app.farm_gain = on
		case "only_mods_all":     app.less_mods_all = on
		case "farm_unplayed": // up to 0.40.0: only maps without a grade
			if on {
				app.farm_exclude = .Graded
			}
		case "farm_exclude":
			if v, ok := strconv.parse_int(value); ok && v >= 0 && v <= int(Farm_Exclude.Graded) {
				app.farm_exclude = Farm_Exclude(v)
			}
		case "log_files":         app.log_files = on
		case "update_check":      app.update_check = on
		case "update_time": // older versions wrote update_date (once a day): ignored, so the next start asks
			if n, ok := strconv.parse_i64(value); ok {
				app.update_time = n
			}
		case "update_latest":
			delete(app.update_latest)
			app.update_latest = strings.clone(value)
		case "farm_mode":
			if v, ok := strconv.parse_int(value); ok && v >= 0 && v < len(FARM_MODES) {
				app.farm_mode = c.int(v)
			}
		case "farm_stars":
			if v, ok := strconv.parse_f32(value); ok {
				app.farm_stars = clamp(v, 1, STARS_NO_LIMIT)
			}
		case "farm_length":
			if v, ok := strconv.parse_f32(value); ok {
				app.farm_length = clamp(v, 1, FARM_LEN_NO_LIMIT)
			}
		case "farm_min":
			if v, ok := strconv.parse_f32(value); ok {
				app.farm_min = clamp(v, 0, FARM_MIN_MAX)
			}
		case config.KEY_CLIENT_ID:
			delete(app.cred_id)
			app.cred_id = strings.clone(value)
		case config.KEY_SECRET:
			delete(app.cred_secret)
			app.cred_secret = strings.clone(value)
		case "remove_grades":
			for part in strings.split(value, ",", context.temp_allocator) {
				for g in Grade_Choice {
					if strings.trim_space(part) == fmt.tprintf("%v", g) {
						app.remove_grades[g] = true
					}
				}
			}
		case "import_dir":
			delete(app.imp.dir)
			app.imp.dir = strings.clone(value)
		case "dl_source":
			if v, ok := strconv.parse_int(value); ok && v >= 0 && v < len(Download_Source) {
				app.dl_source = c.int(v)
			}
		case "search":
			n := min(len(value), len(app.search_buf) - 1)
			copy(app.search_buf[:], value[:n])
			app.search_buf[n] = 0
		case "tab":
			if t, ok := strconv.parse_int(value); ok && t >= 0 && t < len(Tab) {
				app.tab = i32(t)
			}
		case:
			for m in osuclean.Game_Mode {
				if key == fmt.tprintf("remove_mode_%d", int(m)) {
					app.remove[m] = on
				}
				if key == fmt.tprintf("grade_mode_%d", int(m)) {
					app.grade_modes[m] = on
				}
				if key == fmt.tprintf("search_mode_%d", int(m)) {
					app.search_modes[m] = on
				}
				if key == fmt.tprintf("stars_%d", int(m)) {
					if dash := strings.index_byte(value, '-'); dash > 0 {
						app.star_ranges[m][0], _ = strconv.parse_f32(value[:dash])
						app.star_ranges[m][1], _ = strconv.parse_f32(value[dash + 1:])
					}
				}
			}
			for st in Map_Status {
				if key == fmt.tprintf("search_status_%v", st) {
					app.search_status[st] = on
				}
			}
			for g in Grade_Choice {
				if key == fmt.tprintf("want_%v", g) {
					app.want[g] = on
				}
			}
			for r in grades.Rank {
				if key == fmt.tprintf("list_%v", r) {
					app.list_ranks[r] = on
				}
			}
			for m in Less_Mod {
				if key == fmt.tprintf("only_mod_%v", m) {
					app.less_mods[m] = on
				}
			}
			for m in Farm_Mod {
				if key == fmt.tprintf("farm_mod_%v", m) {
					app.farm_mods[m] = on
				}
			}
		}
	}
}
