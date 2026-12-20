package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import rl "vendor:raylib"

import collectiondb "../collectiondb"
import config "../config"
import grades "../grades"
import osuclean "../osuclean"
import osudb "../osudb"
import scorev1 "../scorev1"

// Score farming: the maps in osu!.db with the highest possible score v1
// score, computed from the .osu files (src/scorev1) and kept in a cache.

FARM_LEN_NO_LIMIT :: 30  // minutes: the slider's end means "no limit"
FARM_MIN_MAX :: 100      // million: the "at least" slider's range
FARM_EXCLUDE_W :: 104   // width of one step of the "exclude" toggle
FARM_MAX_LINES :: 2000   // longer lists are cut on screen; the collection takes all maps

Farm_Mod :: enum {
	HD,
	HR,
	DT,
	FL,
}

// What the list leaves out, each step more than the one before: maps where
// the chosen mods can no longer beat the player's best score (SS), maps with
// a full combo of the player with at least the chosen mods (FC), every map
// with a grade of the player (Graded). Stored as farm_exclude= in the ini.
Farm_Exclude :: enum c.int {
	None,
	SS,
	FC,
	Graded,
}

Farm_Options :: struct {
	mode:      osuclean.Game_Mode,
	converts:  bool, // catch / taiko: osu!standard maps too
	max_stars: f32,  // STARS_NO_LIMIT = any
	max_min:   f32,  // drain minutes, FARM_LEN_NO_LIMIT = any
	min_score: f32,  // million
	ranked:    bool, // only ranked / approved / loved (what counts for ranked score)
	gain:      bool, // sort by what beats the player's best classic score
	exclude:   Farm_Exclude,
	mods:      u32,
}

// The mode toggle shows osu!, Taiko, Catch: mania has a fixed maximum.
FARM_MODES := [3]osuclean.Game_Mode{.Standard, .Taiko, .Catch}

farm_defaults :: proc(app: ^App) {
	app.farm_converts = true
	app.farm_stars = STARS_NO_LIMIT
	app.farm_length = FARM_LEN_NO_LIMIT
	app.farm_ranked = true
	app.farm_gain = true
}

draw_farm_controls :: proc(app: ^App, pad, top: f32, running: bool) -> f32 {
	s := &app.shared
	y := top
	if running {
		rl.GuiDisable()
	}

	rl.GuiGroupBox({pad, y, 940, 64}, C(.Farm_Group_Mode))
	app.farm_mode = clamp(app.farm_mode, 0, len(FARM_MODES) - 1)
	rl.GuiToggleGroup({pad + 16, y + 20, 90, 28}, "osu!;Taiko;Catch", &app.farm_mode)
	tip(app, {pad + 16, y + 20, 276, 28}, .Tip_Farm_Mode)
	mode := FARM_MODES[app.farm_mode]
	if mode == .Catch {
		check(app, pad + 330, y + 23, C(.Farm_Converts), &app.farm_converts, .Tip_Farm_Converts)
	} else if mode == .Taiko {
		check(app, pad + 330, y + 23, C(.Farm_Converts), &app.farm_taiko_converts, .Tip_Farm_Taiko_Converts)
	}
	y += 80

	rl.GuiGroupBox({pad, y, 940, 144}, C(.Farm_Group_Filter))
	tip(app, {pad, y - 8, 940, 152}, .Tip_Farm_Filter)
	// up to n stars (osu!'s own rating of that mode, as in song select)
	rl.GuiLabel({pad + 16, y + 18, 150, 22}, C(.Farm_Stars))
	stars_label := app.farm_stars >= STARS_NO_LIMIT ? C(.Stars_No_Limit) : fmt.ctprintf("%s", stars_text(app.farm_stars, 1))
	rl.GuiSliderBar({pad + 170, y + 20, 160, 18}, nil, stars_label, &app.farm_stars, 1, STARS_NO_LIMIT)
	app.farm_stars = f32(int(app.farm_stars * 10 + 0.5)) / 10
	// up to n minutes drain time
	rl.GuiLabel({pad + 480, y + 18, 150, 22}, C(.Farm_Length))
	len_text := app.farm_length >= FARM_LEN_NO_LIMIT ? C(.Stars_No_Limit) : fmt.ctprintf("%d:00", int(app.farm_length))
	rl.GuiSliderBar({pad + 640, y + 20, 160, 18}, nil, len_text, &app.farm_length, 1, FARM_LEN_NO_LIMIT)
	app.farm_length = f32(int(app.farm_length + 0.5))
	// at least n million
	rl.GuiLabel({pad + 16, y + 50, 150, 22}, C(.Farm_Min))
	min_text := app.farm_min <= 0 ? C(.Farm_Min_Any) : fmt.ctprintf("%s", farm_millions(i64(app.farm_min * 1e6)))
	rl.GuiSliderBar({pad + 170, y + 52, 160, 18}, nil, min_text, &app.farm_min, 0, FARM_MIN_MAX)
	app.farm_min = f32(int(app.farm_min * 2 + 0.5)) / 2
	check(app, pad + 480, y + 50, C(.Farm_Ranked), &app.farm_ranked, .Tip_Farm_Ranked)
	// mods raise the score (multiplier on the combo bonus)
	rl.GuiLabel({pad + 16, y + 82, 150, 22}, C(.Farm_Mods))
	mod_x := pad + 170
	for m in Farm_Mod {
		rl.GuiCheckBox({mod_x, y + 82, 22, 22}, fmt.ctprintf("%v", m), &app.farm_mods[m])
		mod_x += 70
	}
	tip(app, {pad + 16, y + 80, 440, 26}, .Tip_Farm_Mods)
	// Leaving out every graded map leaves no score of the player on the rest:
	// the gain is always the full score, so the switch shows off and does
	// nothing. Its own setting stays for when that filter is off again.
	if app.farm_exclude == .Graded {
		off := false
		rl.GuiDisable()
		check(app, pad + 480, y + 82, C(.Farm_Gain), &off, .Tip_Farm_Gain_Off)
		if !running {
			rl.GuiEnable()
		}
	} else {
		check(app, pad + 480, y + 82, C(.Farm_Gain), &app.farm_gain, .Tip_Farm_Gain)
	}
	rl.GuiLabel({pad + 16, y + 114, 150, 22}, C(.Farm_Exclude))
	app.farm_exclude = clamp(app.farm_exclude, .None, .Graded)
	ex := c.int(app.farm_exclude)
	rl.GuiToggleGroup({pad + 170, y + 111, FARM_EXCLUDE_W, 28}, C(.Farm_Exclude_Steps), &ex)
	app.farm_exclude = Farm_Exclude(ex)
	tip(app, {pad + 16, y + 111, 154 + 4 * FARM_EXCLUDE_W + 6, 28}, .Tip_Farm_Exclude)
	y += 160

	if rl.GuiButton({pad, y, 200, 36}, C(.Btn_Farm)) {
		start_farm(app)
	}
	tip(app, {pad, y, 200, 36}, .Tip_Farm_Search)
	rl.GuiEnable()
	if !running {
		rl.GuiDisable()
	}
	if rl.GuiButton({pad + 220, y, 120, 36}, C(.Btn_Cancel)) {
		sync.atomic_store(&s.cancel, true)
	}
	rl.GuiEnable()
	draw_collection_button(app, {pad + 480, y, 460, 36}, .Score_Farm, running)
	y += 50
	return y
}

@(private = "file")
mode_is_taiko :: proc(app: ^App) -> bool {
	return FARM_MODES[clamp(app.farm_mode, 0, len(FARM_MODES) - 1)] == .Taiko
}

farm_mod_bits :: proc(app: ^App) -> (bits: u32) {
	if app.farm_mods[.HD] {bits |= scorev1.HD}
	if app.farm_mods[.HR] {bits |= scorev1.HR}
	if app.farm_mods[.DT] {bits |= scorev1.DT}
	if app.farm_mods[.FL] {bits |= scorev1.FL}
	return
}

start_farm :: proc(app: ^App) {
	if !validate(app) {
		return
	}
	username := strings.trim_space(string(cstring(&app.user_buf[0])))
	app.job_kind = .Score_Farm
	app.job_tab = c.int(Tab.Score_Farm)
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	save_settings(app)
	start_job({
		kind     = .Score_Farm,
		shared   = &app.shared,
		songs    = songs_path(app),
		username = strings.clone(username),
		farm     = Farm_Options{
			mode      = FARM_MODES[clamp(app.farm_mode, 0, len(FARM_MODES) - 1)],
			converts  = mode_is_taiko(app) ? app.farm_taiko_converts : app.farm_converts,
			max_stars = app.farm_stars,
			max_min   = app.farm_length,
			min_score = app.farm_min,
			ranked    = app.farm_ranked,
			gain      = app.farm_gain && app.farm_exclude != .Graded,
			exclude   = app.farm_exclude,
			mods      = farm_mod_bits(app),
		},
	})
}

// "1,234,567" in English, "1.234.567" in German
grouped :: proc(n: i64) -> string {
	digits := fmt.tprintf("%d", abs(n))
	sep := get_lang() == .DE ? '.' : ','
	b := strings.builder_make(context.temp_allocator)
	if n < 0 {
		strings.write_byte(&b, '-')
	}
	for ch, i in digits {
		if i > 0 && (len(digits) - i) % 3 == 0 {
			strings.write_rune(&b, sep)
		}
		strings.write_rune(&b, ch)
	}
	return strings.to_string(b)
}

// "12.35M" (decimal comma in German)
farm_millions :: proc(n: i64) -> string {
	return decimal(fmt.tprintf("%.2fM", f64(n) / 1e6))
}

@(private = "file")
Farm_Row :: struct {
	bm:    ^osudb.Beatmap,
	score: i64,
	best:  i64, // the player's best classic score, -1 = unknown
	gain:  i64,
	r:     scorev1.Result,
}

run_farm :: proc(job: ^Job) {
	s := job.shared
	o := job.farm
	farm_status(s, T(.Db_Loading))
	db_path, found := osudb.find_database(job.songs)
	defer delete(db_path)
	if !found {
		farm_finish(s, T(.Farm_No_Db))
		return
	}
	db, derr := osudb.load(db_path)
	defer osudb.destroy(&db)
	if derr != .None {
		farm_finish(s, TF(.Col_Db_Error, db_path, derr))
		return
	}
	note_osu_db(s, job.songs, db_path, &db)
	data_dir := config.data_dir()
	defer delete(data_dir)
	cache_file := fmt.aprintf("%s\\score_cache.txt", data_dir)
	defer delete(cache_file)
	cache := scorev1.load_cache(cache_file)
	defer scorev1.destroy_cache(&cache)

	// candidates from osu!.db: mode, status, stars, length
	cands := make([dynamic]^osudb.Beatmap)
	defer delete(cands)
	all_maps := make([dynamic]^osudb.Beatmap) // the mode's maps that count for ranked score, no other filters: the total
	defer delete(all_maps)
	rated := false // osu! rates only the mode you play (converts included)
	for &bm in db.beatmaps {
		if bm.stars[o.mode] > 0 {
			rated = true
		}
		switch {
		case bm.md5 == "":
			continue
		case bm.mode == o.mode:
		case (o.mode == .Catch || o.mode == .Taiko) && o.converts && bm.mode == .Standard:
		case:
			continue
		}
		counts := bm.status == .Ranked || bm.status == .Approved || bm.status == .Loved
		if counts {
			append(&all_maps, &bm)
		}
		if o.ranked && !counts {
			continue
		}
		if o.max_stars < STARS_NO_LIMIT {
			st := bm.stars[o.mode]
			if st <= 0 || st > o.max_stars + 0.005 {
				continue // not rated in this mode: unknown, so not "up to n stars"
			}
		}
		if o.max_min < FARM_LEN_NO_LIMIT && f32(bm.drain_time) > o.max_min * 60 {
			continue
		}
		if o.exclude == .Graded && bm.grades[o.mode] != .None {
			continue // a local grade in this mode (osu!.db)
		}
		append(&cands, &bm)
	}

	// read the .osu files the cache does not know yet
	todo := make([dynamic]^osudb.Beatmap)
	defer delete(todo)
	queued := make(map[^osudb.Beatmap]bool)
	defer delete(queued)
	for list in ([2][]^osudb.Beatmap{cands[:], all_maps[:]}) {
		for bm in list {
			if bm not_in queued && scorev1.cache_key(bm.md5, o.mode) not_in cache.entries {
				queued[bm] = true
				append(&todo, bm)
			}
		}
	}
	free_all(context.temp_allocator)
	sync.atomic_store(&s.total, len(todo))
	unreadable := 0
	cancelled := false
	for bm in todo {
		if sync.atomic_load(&s.cancel) {
			cancelled = true
			break
		}
		defer sync.atomic_add(&s.done, 1)
		defer free_all(context.temp_allocator)
		farm_status(s, TF(.Farm_Reading, bm.artist, bm.title, bm.version))
		path := strings.concatenate({job.songs, "\\", bm.folder, "\\", bm.osu_file}, context.temp_allocator)
		m, ok := scorev1.load(path, context.temp_allocator)
		if !ok && len(m.objects) == 0 && m.version == 0 {
			unreadable += 1 // no file (yet): ask again next time
			continue
		}
		e: scorev1.Entry
		if ok {
			e.result, e.ok = scorev1.simulate(&m, o.mode)
		}
		cache.entries[scorev1.cache_key(bm.md5, o.mode, runtime.heap_allocator())] = e
		cache.added += 1
		if cache.added >= 2000 {
			scorev1.save_cache(cache_file, &cache) // keep the work when the program is closed
		}
	}
	if cache.added > 0 {
		scorev1.save_cache(cache_file, &cache)
	}

	// the player's best classic score per map, the maps with a full combo
	// with at least the chosen mods, and the maps with a grade online, from
	// the Grades tab's scan
	best := make(map[int]i64)
	defer delete(best)
	full_combo := make(map[int]bool)
	defer delete(full_combo)
	graded := make(map[int]bool)
	defer delete(graded)
	have_scores, have_scan := false, false
	if (o.gain || o.exclude != .None) && job.username != "" {
		if gc, ok := grades.find_cache(data_dir, job.username); ok {
			have_scan = true
			have_scores = o.gain
			api := grades.api_mode_name(o.mode)
			for ch in gc.checked {
				if ch.mode != api {
					continue
				}
				if ch.rank != "" || len(ch.scores) > 0 {
					graded[ch.beatmap_id] = true
				}
				for sc in ch.scores {
					if sc.classic > best[ch.beatmap_id] {
						best[ch.beatmap_id] = sc.classic
					}
					if sc.classic > 0 && sc.fc && fc_counts(sc.mods, o.mods) {
						full_combo[ch.beatmap_id] = true
					}
				}
			}
		}
	}
	excluded := 0 // left out by SS / FC (by the scan's scores)

	farm_status(s, T(.Farm_Sorting))
	rows := make([dynamic]Farm_Row)
	defer delete(rows)
	min_score := i64(f64(o.min_score) * 1e6)
	for bm in cands {
		if o.exclude == .Graded && bm.beatmap_id > 0 && bm.beatmap_id in graded {
			continue
		}
		e, ok := cache.entries[scorev1.cache_key(bm.md5, o.mode)]
		if !ok || !e.ok {
			continue
		}
		score := scorev1.total_with_mods(e.result, o.mode, o.mods)
		if score < min_score {
			continue
		}
		if (o.exclude == .SS || o.exclude == .FC) && bm.beatmap_id > 0 {
			b, has := best[bm.beatmap_id]
			if (has && b >= score) || (o.exclude == .FC && bm.beatmap_id in full_combo) {
				excluded += 1
				continue
			}
		}
		row := Farm_Row{bm = bm, score = score, best = -1, gain = score, r = e.result}
		if have_scores {
			if b, has := best[bm.beatmap_id]; has && bm.beatmap_id > 0 {
				row.best = b
				row.gain = max(0, score - b)
			}
		}
		append(&rows, row)
	}
	list_sum: i64 // what the list adds up to: the gains, or the full scores
	for row in rows {
		list_sum += row.gain
	}
	total: i64 // every map of the mode that counts for ranked score, no mods, no other filters, no grades
	for bm in all_maps {
		if e, ok := cache.entries[scorev1.cache_key(bm.md5, o.mode)]; ok && e.ok {
			total += scorev1.total_with_mods(e.result, o.mode, 0)
		}
	}
	free_all(context.temp_allocator)
	if have_scores {
		slice.sort_by(rows[:], proc(a, b: Farm_Row) -> bool {
			if a.gain != b.gain {
				return a.gain > b.gain
			}
			return a.score > b.score
		})
	} else {
		slice.sort_by(rows[:], proc(a, b: Farm_Row) -> bool {return a.score > b.score})
	}

	modes := [osuclean.Game_Mode]string{.Standard = "osu!", .Taiko = "taiko", .Catch = "catch", .Mania = "mania"}
	name := fmt.aprintf("%sfarm %s", collectiondb.PREFIX, modes[o.mode])
	defer delete(name)
	export_name(s, name)
	shown := min(len(rows), FARM_MAX_LINES)
	unrated_shown := 0
	for row in rows[:shown] {
		bm := row.bm
		stars := bm.stars[o.mode]
		star_col := stars > 0 ? stars_text(stars, 2) : "?*"
		if stars <= 0 {
			unrated_shown += 1
		}
		length := fmt.tprintf("%d:%02d", bm.drain_time / 60, bm.drain_time % 60)
		gain := ""
		switch {
		case row.best < 0:
		case row.gain <= 0: gain = T(.Farm_Gain_None)
		case:               gain = TF(.Farm_Gain_Text, farm_millions(row.gain))
		}
		text := TF(.Farm_Line, farm_millions(row.score), gain, star_col, length, row.r.max_combo, bm.artist, bm.title, bm.version)
		if bm.status == .Loved {
			text = fmt.tprintf("%s%s", text, T(.Farm_Loved_Mark)) // ranked score, but no pp
		}
		if bm.beatmap_id > 0 {
			add_map_line(s, text, bm.beatmap_id)
		} else {
			add_line(s, text)
		}
		export_add_md5(s, name, bm.md5)
		free_all(context.temp_allocator)
	}

	// collection.db has no size limit (an i32 count per collection), and
	// osu!stable loads collections of many thousand maps: the rest goes in too
	for row in rows[shown:] {
		export_add_md5(s, name, row.bm.md5)
	}
	if len(rows) > shown {
		add_line(s, "")
		add_line(s, TF(.Farm_Cut, len(rows) - shown))
	}
	if !cancelled {
		add_line(s, "")
		if len(rows) > 0 {
			add_line(s, TF(have_scores ? .Farm_Sum_Gain : .Farm_Sum, grouped(list_sum), len(rows)))
		}
		with_conv := o.mode != .Standard && o.converts
		add_line(s, TF(with_conv ? .Farm_Total_Conv : .Farm_Total, len(all_maps), modes[o.mode], grouped(total)))
		add_line(s, T(.Farm_Total_Hint))
	}
	if unreadable > 0 {
		add_line(s, TF(.Farm_Unreadable, unreadable))
	}
	if !rated {
		add_line(s, T(.Farm_No_Stars))
	} else if unrated_shown > 0 {
		add_line(s, T(.Farm_Some_No_Stars))
	}
	if o.gain && !have_scores {
		add_line(s, T(.Farm_No_Scores))
	}
	if o.exclude == .Graded && !have_scan {
		add_line(s, T(.Farm_Unplayed_Local))
	}
	if (o.exclude == .SS || o.exclude == .FC) && !have_scan {
		add_line(s, T(.Farm_Exclude_No_Scan))
	} else if excluded > 0 {
		add_line(s, TF(o.exclude == .SS ? .Farm_Excluded_SS : .Farm_Excluded_FC, excluded))
	}
	if o.mods != 0 {
		add_line(s, T(.Farm_Mods_Note))
	}
	if shown > 0 {
		click_hint(s)
	}
	switch {
	case cancelled:  farm_finish(s, TF(.Farm_Cancelled, len(rows)))
	case len(rows) == 0: farm_finish(s, T(.Farm_None))
	case:
		top: i64
		for row in rows {
			top = max(top, row.score)
		}
		farm_finish(s, TF(.Farm_Summary, len(rows), farm_millions(top)))
	}
}

// A full combo leaves only crumbs to gain when it was set with every chosen
// mod (NC counts as DT) and without a mod that lowers the score.
@(private = "file")
fc_counts :: proc(score_mods: string, chosen: u32) -> bool {
	has :: proc(list, mod: string) -> bool {
		for m in strings.split(list, ",", context.temp_allocator) {
			if m == mod {
				return true
			}
		}
		return false
	}
	for m in ([?]string{"EZ", "NF", "HT", "DC", "SO"}) {
		if has(score_mods, m) {
			return false
		}
	}
	if chosen & scorev1.HD != 0 && !has(score_mods, "HD") {return false}
	if chosen & scorev1.HR != 0 && !has(score_mods, "HR") {return false}
	if chosen & scorev1.DT != 0 && !has(score_mods, "DT") && !has(score_mods, "NC") {return false}
	if chosen & scorev1.FL != 0 && !has(score_mods, "FL") {return false}
	return true
}

@(private = "file")
farm_status :: proc(s: ^Shared, text: string) {
	sync.guard(&s.mutex)
	set_text(&s.current, text)
}

@(private = "file")
farm_finish :: proc(s: ^Shared, summary: string) {
	sync.guard(&s.mutex)
	set_text(&s.summary, summary)
	set_text(&s.current, "")
}
