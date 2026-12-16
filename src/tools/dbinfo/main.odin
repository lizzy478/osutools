// Prints a summary of an osu!.db: osu-dbinfo <path to osu!.db>
package main

import "core:fmt"
import "core:os"
import "core:strings"

import osuclean "../../osuclean"
import osudb "../../osudb"

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: dbinfo <osu!.db>")
		os.exit(2)
	}
	db, err := osudb.load(os.args[1])
	if err != .None {
		fmt.eprintfln("could not read %s: %v", os.args[1], err)
		os.exit(1)
	}
	defer osudb.destroy(&db)

	fmt.printfln("version %d, %d difficulties", db.version, len(db.beatmaps))

	per_mode: [osuclean.Game_Mode]int
	no_stars: [osuclean.Game_Mode]int
	graded: #sparse[osudb.Grade]int
	sets := make(map[int]bool)
	defer delete(sets)
	for bm in db.beatmaps {
		per_mode[bm.mode] += 1
		if bm.stars[bm.mode] <= 0 {
			no_stars[bm.mode] += 1
		}
		g := bm.grades[bm.mode]
		graded[g] += 1
		if bm.set_id > 0 {
			sets[bm.set_id] = true
		}
	}
	fmt.printfln("%d sets with an id", len(sets))
	// which modes have star ratings at all, over all difficulties
	has_stars: [osuclean.Game_Mode]int
	any_grade: [osuclean.Game_Mode]int
	for bm in db.beatmaps {
		for m in osuclean.Game_Mode {
			if bm.stars[m] > 0 {
				has_stars[m] += 1
			}
			if bm.grades[m] != .None {
				any_grade[m] += 1
			}
		}
	}
	fmt.printfln("star ratings stored per mode (incl. converts): %v", has_stars)
	fmt.printfln("difficulties with a local grade per mode: %v", any_grade)
	for n, mode in per_mode {
		fmt.printfln("  %-8v %6d difficulties, %d without star rating", mode, n, no_stars[mode])
	}
	fmt.println("local grades (own mode):")
	for n, g in graded {
		if n > 0 {
			fmt.printfln("  %-4v %d", g, n)
		}
	}
	// optional: compare the mode with the .osu files in the Songs folder
	if len(os.args) > 2 && os.args[2] != "--find" {
		checked, wrong := 0, 0
		for bm, i in db.beatmaps {
			if i % 50 != 0 {
				continue
			}
			path := fmt.tprintf("%s\\%s\\%s", os.args[2], bm.folder, bm.osu_file)
			info, ok := osuclean.parse_osu_file(path)
			free_all(context.temp_allocator)
			if !ok {
				continue
			}
			checked += 1
			if info.mode != bm.mode {
				wrong += 1
			}
		}
		fmt.printfln("mode check: %d of %d sampled .osu files disagree with osu!.db", wrong, checked)
	}
	// optional: dbinfo <db> --find <text> lists matching difficulties with stars
	if len(os.args) > 3 && os.args[2] == "--find" {
		for bm in db.beatmaps {
			if strings.contains(strings.to_lower(bm.folder, context.temp_allocator), strings.to_lower(os.args[3], context.temp_allocator)) {
				fmt.printfln("  %.2f*  [%v] %s  (%s)", bm.stars[osudb.rated_mode(&db)], bm.mode, bm.version, bm.folder)
			}
			free_all(context.temp_allocator)
		}
		return
	}
	fmt.println("first entries:")
	for bm in db.beatmaps[:min(5, len(db.beatmaps))] {
		fmt.printfln("  [%v %.2f*] %s - %s [%s]  set %d  folder %q", bm.mode, bm.stars[bm.mode], bm.artist, bm.title, bm.version, bm.set_id, bm.folder)
	}
}
