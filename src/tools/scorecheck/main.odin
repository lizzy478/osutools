// Checks the score v1 simulation against real scores: every SS (X / XH) with
// a classic score in the grades cache should equal the computed maximum
// (minus spinner bonus the player did not spin).
//   scorecheck <osu!.db> <grades_<id>.json> <Songs folder> [verbose]
// or one map, to compare with a leaderboard score:
//   scorecheck --map <file.osu> <osu|taiko|catch> [mods, e.g. HD,HR]
// or the SS in a scores.db (anyone's local stable scores):
//   scorecheck --scoresdb <scores.db> <osu!.db> <Songs folder> [verbose]
package main

import "core:fmt"
import "core:os"
import "core:strings"

import grades "../../grades"
import osuclean "../../osuclean"
import osudb "../../osudb"
import scorev1 "../../scorev1"

main :: proc() {
	if len(os.args) >= 4 && os.args[1] == "--map" {
		one_map(os.args[2], os.args[3], len(os.args) > 4 ? os.args[4] : "")
		return
	}
	if len(os.args) >= 5 && os.args[1] == "--scoresdb" {
		scores_db(os.args[2], os.args[3], os.args[4], len(os.args) > 5)
		return
	}
	if len(os.args) < 4 {
		fmt.eprintln("usage: scorecheck <osu!.db> <grades json> <Songs> [verbose]")
		os.exit(2)
	}
	verbose := len(os.args) > 4
	db, err := osudb.load(os.args[1])
	if err != .None {
		fmt.eprintln("osu!.db:", err)
		os.exit(1)
	}
	cache, ok := grades.load_cache(os.args[2])
	if !ok {
		fmt.eprintln("cannot read the grades cache")
		os.exit(1)
	}
	songs := os.args[3]
	by_id := make(map[int]^osudb.Beatmap)
	for &bm in db.beatmaps {
		if bm.beatmap_id > 0 {
			by_id[bm.beatmap_id] = &bm
		}
	}

	Stats :: struct {
		checked, exact, low, high, spinner_ok, no_file, unsupported: int,
	}
	stats: [osuclean.Game_Mode]Stats
	shown := 0
	for c in cache.checked {
		mode, m_ok := grades.mode_from_api(c.mode)
		if !m_ok || mode == .Mania {
			continue
		}
		bm := by_id[c.beatmap_id]
		for sc in c.scores {
			if sc.classic <= 0 || (sc.rank != "X" && sc.rank != "XH") {
				continue
			}
			st := &stats[mode]
			if bm == nil {
				st.no_file += 1
				continue
			}
			mods, mods_ok := mod_bits(sc.mods)
			if !mods_ok {
				st.unsupported += 1
				continue
			}
			path := strings.concatenate({songs, "\\", bm.folder, "\\", bm.osu_file}, context.temp_allocator)
			m, loaded := scorev1.load(path, context.temp_allocator)
			if !loaded {
				st.no_file += 1
				free_all(context.temp_allocator)
				continue
			}
			r, sim_ok := scorev1.simulate(&m, mode, mods)
			if !sim_ok {
				st.unsupported += 1
				free_all(context.temp_allocator)
				continue
			}
			want := scorev1.total(r)
			st.checked += 1
			has_spinner := false
			for o in m.objects {
				if o.kind == .Spinner {
					has_spinner = true
				}
			}
			switch {
			case want == sc.classic:
				st.exact += 1
			case has_spinner && short_of_bonus(mode, want - sc.classic, r.bonus):
				st.spinner_ok += 1 // short of a full-speed spin
			case sc.classic < want:
				st.low += 1
			case:
				st.high += 1
			}
			if want != sc.classic && !(has_spinner && short_of_bonus(mode, want - sc.classic, r.bonus)) && (verbose || shown < 25) {
				shown += 1
				fmt.printfln("%v b%d %s mods=%s stars=%d combo %d/%d  real %d  sim %d  diff %d  (v%d, %s)",
					mode, c.beatmap_id, bm.version, sc.mods, r.stars, sc.combo, r.max_combo,
					sc.classic, want, want - sc.classic, m.version, bm.md5)
			}
			free_all(context.temp_allocator)
		}
	}
	for st, mode in stats {
		if st == {} {
			continue
		}
		fmt.printfln("%v: %d SS checked, %d exact, %d only short of spinner bonus, %d sim too high, %d sim too low; %d without file, %d unsupported",
			mode, st.checked, st.exact, st.spinner_ok, st.low, st.high, st.no_file, st.unsupported)
	}
}

mod_bits :: proc(s: string) -> (bits: u32, ok: bool) {
	if s == "" {
		return 0, true
	}
	for m in strings.split(s, ",", context.temp_allocator) {
		switch m {
		case "NF": bits |= scorev1.NF
		case "EZ": bits |= scorev1.EZ
		case "HD": bits |= scorev1.HD
		case "HR": bits |= scorev1.HR
		case "DT": bits |= scorev1.DT
		case "NC": bits |= scorev1.DT | scorev1.NC
		case "HT": bits |= scorev1.HT
		case "FL": bits |= scorev1.FL
		case "SO": bits |= scorev1.SO
		case "SD", "PF", "TD":
		case: return 0, false
		}
	}
	return bits, true
}

// Catch: whole bananas (1100 each) missing. Standard: spinner spins (100 or
// 1100). Taiko: swell / drum roll ticks.
short_of_bonus :: proc(mode: osuclean.Game_Mode, diff, bonus: i64) -> bool {
	if diff <= 0 || diff > bonus {
		return false
	}
	#partial switch mode {
	case .Catch: return diff % 1100 == 0
	case: return diff % 100 == 0
	}
}

one_map :: proc(path, mode_name, mods_text: string) {
	mode: osuclean.Game_Mode
	switch mode_name {
	case "osu":   mode = .Standard
	case "taiko": mode = .Taiko
	case "catch": mode = .Catch
	case:
		fmt.eprintln("mode must be osu, taiko or catch")
		os.exit(2)
	}
	mods, ok := mod_bits(mods_text)
	if !ok {
		fmt.eprintln("unknown mod in", mods_text)
		os.exit(2)
	}
	m, loaded := scorev1.load(path)
	if !loaded {
		fmt.eprintln("cannot read", path)
		os.exit(1)
	}
	r, sim_ok := scorev1.simulate(&m, mode, mods)
	if !sim_ok {
		fmt.eprintln("this map cannot be simulated in", mode_name)
		os.exit(1)
	}
	fmt.printfln("objects %d, drain %d s, old stars %d, max combo %d", r.objects, r.drain, r.stars, r.max_combo)
	fmt.printfln("accuracy %d + combo %d + bonus %d = %d", r.accuracy, r.combo, r.bonus, scorev1.total(r))
}

// Every SS in scores.db against the computed maximum of that exact map
// version (found by MD5 in osu!.db).
scores_db :: proc(scores_path, db_path, songs: string, verbose: bool) {
	data, err := os.read_entire_file(scores_path, context.allocator)
	if err != nil {
		fmt.eprintln("cannot read", scores_path)
		os.exit(1)
	}
	list, ok := osudb.read_scores(data)
	if !ok {
		fmt.eprintln("scores.db: unknown format")
		os.exit(1)
	}
	db, derr := osudb.load(db_path)
	if derr != .None {
		fmt.eprintln("osu!.db:", derr)
		os.exit(1)
	}
	by_md5 := make(map[string]^osudb.Beatmap)
	for &bm in db.beatmaps {
		by_md5[bm.md5] = &bm
	}
	Stats :: struct {
		scores, ss, checked, exact, bonus_short, high, low, no_map: int,
		plain, plain_exact: int, // maps without bonus objects: must match exactly
	}
	stats: [osuclean.Game_Mode]Stats
	SKIP :: scorev1.RX | scorev1.AP | (1 << 11) | (1 << 29) // relax, autopilot, auto, score v2
	shown := 0
	for sc in list {
		if sc.mode > 2 {
			continue
		}
		mode := osuclean.Game_Mode(sc.mode)
		st := &stats[mode]
		st.scores += 1
		ss: bool
		#partial switch mode {
		case .Standard: ss = sc.n100 == 0 && sc.n50 == 0 && sc.miss == 0 && sc.perfect
		case .Taiko:    ss = sc.n100 == 0 && sc.miss == 0
		case .Catch:    ss = sc.miss == 0 && sc.katu == 0
		}
		if !ss || sc.mods & SKIP != 0 {
			continue
		}
		st.ss += 1
		bm := by_md5[sc.md5]
		if bm == nil {
			st.no_map += 1
			continue
		}
		path := strings.concatenate({songs, "\\", bm.folder, "\\", bm.osu_file}, context.temp_allocator)
		m, loaded := scorev1.load(path, context.temp_allocator)
		if !loaded {
			st.no_map += 1
			free_all(context.temp_allocator)
			continue
		}
		r, sim_ok := scorev1.simulate(&m, mode, sc.mods)
		if !sim_ok {
			free_all(context.temp_allocator)
			continue
		}
		st.checked += 1
		want := scorev1.total(r)
		if r.bonus == 0 {
			st.plain += 1
			if want == sc.score {
				st.plain_exact += 1
			}
		}
		switch {
		case want == sc.score:                               st.exact += 1
		case short_of_bonus(mode, want - sc.score, r.bonus): st.bonus_short += 1
		case sc.score < want:                                st.low += 1
		case:                                                st.high += 1
		}
		if want != sc.score && !short_of_bonus(mode, want - sc.score, r.bonus) && (verbose || shown < 25) {
			shown += 1
			fmt.printfln("%v %s [%s] mods=%d stars=%d combo %d/%d  real %d  sim %d  diff %d  bonus %d",
				mode, bm.title, bm.version, sc.mods, r.stars, sc.combo, r.max_combo, sc.score, want, want - sc.score, r.bonus)
		}
		free_all(context.temp_allocator)
	}
	for st, mode in stats {
		if st.scores == 0 {
			continue
		}
		fmt.printfln("%v: %d scores, %d SS; %d checked: %d exact, %d only short of bonus (spins / bananas / ticks), %d sim too high, %d sim too low; %d map not here",
			mode, st.scores, st.ss, st.checked, st.exact, st.bonus_short, st.low, st.high, st.no_map)
		fmt.printfln("  without spinners / bananas / swells: %d of %d exact", st.plain_exact, st.plain)
	}
}
