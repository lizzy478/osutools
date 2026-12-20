package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import config "../config"
import grades "../grades"
import mirror "../mirror"
import osuclean "../osuclean"
import osudb "../osudb"
import unranked "../unranked"
import web "../web"

HELP :: `osuclean - removes unneeded files from osu! stable beatmap folders

Keeps every .osu file plus the audio and background it uses.
Everything else (videos, storyboards, hitsounds, skin elements, junk) goes.

Usage: osuclean [options]

  --songs <path>  Songs folder. Default: .\Songs, otherwise the one of the first
                  osu!stable install found (running osu!, registry,
                  %LOCALAPPDATA%\osu!, X:\osu!), BeatmapDirectory in its
                  osu!.<user>.cfg respected
  --delete        actually delete files. Without it, nothing is touched (dry run)
  --recycle       move files to the Recycle Bin instead of deleting them.
                  The bin of the Songs drive is checked first: if it is off,
                  too small, or older items would have to leave it, nothing
                  is touched unless one of these is given:
  --allow-evict      Windows may push older items out of the Recycle Bin
  --allow-permanent  what does not fit into the Recycle Bin is deleted
                     permanently

What to keep (default: nothing but .osu, audio and background):
  --keep-video        keep videos
  --keep-storyboard   keep .osb files and storyboard images/sounds
  --keep-hitsounds    keep custom hitsound samples
  --keep-skin         keep beatmap skin overrides (hitcircle.png, combobreak.wav...)
  --delete-backgrounds  also delete background images; osu! then shows a
                      "missing resources" notice on those maps, but plays them

  --min-stars <x>        delete difficulties below x stars (all modes)
  --max-stars <x>        delete difficulties above x stars (all modes)
  --stars <mode>=<min>-<max>
                         star range for difficulties of one mode, e.g.
                         --stars std=0-3.2 --stars catch=0-4.1 (no max: "catch=3-")
                         Ratings come from osu!.db (next to the Songs folder,
                         or --osu-db <path>). osu!standard difficulties are
                         rated as converts in the mode you play (the one
                         osu!.db has the most ratings for), the other modes
                         in their own mode. Difficulties without a rating are kept.

  --remove-modes <list>  delete difficulties of these modes, comma separated:
                         std, taiko, catch, mania. Sets left with no
                         difficulty are removed entirely.

  --stars-skip-graded    the star range does not apply to difficulties you have
                         a grade on (from the grade scan, like --remove-grades)
  --remove-unranked      delete pending / WIP / graveyard maps. osu!.db only names
                         candidates; each difficulty is confirmed at mirror.nekoha.moe
                         first, anything not confirmed is kept. Unsubmitted maps
                         (your own editor maps, for one) are never touched.
  --remove-duplicates    a set in more than one folder (for example "123" next to
                         "123 Artist - Title"): the copy with the most
                         difficulties stays, the others go if all their .osu
                         files are in it; copies with other difficulties stay
  --remove-grades <list> delete difficulties on which your best grade is one of
                         these, comma separated: SS,S,A,B,C,D (silver counts as
                         normal). Grades come from the scan of osugrades.exe /
                         the Grades tab (grades_<id>.json next to the
                         program); maps that were not scanned are kept.
  --user <name>          whose scan to use, if there is more than one

Broken sets (audio file missing) are listed at the end with a download link.
  --redownload-broken  download broken sets again from the mirror (one at a
                       time) into the Songs folder as .osz, osu! imports them
                       on the next start or F5. The broken folder is moved to
                       the Recycle Bin after a successful download.

  --log <file>    write every deleted (or would-be deleted) path to <file>
  --verbose       print every path to the console as well
  --no-pause      don't wait for Enter at the end
  --help          show this text
`

Args :: struct {
	songs:    string,
	delete:   bool,
	log_path: string,
	verbose:  bool,
	no_pause: bool,
	redownload_broken: bool,
	osu_db:   string,
	remove_unranked: bool,
	remove_duplicates: bool,
	user:     string,
	recycle:  bool,
	allow_evict: bool,
	allow_permanent: bool,
	opts:     osuclean.Options,
}

Report_State :: struct {
	log:     ^os.File,
	verbose: bool,
	dry_run: bool,
}

main :: proc() {
	args, ok := parse_args()
	if !ok {
		os.exit(2)
	}
	exit_code := run(args)
	if !args.no_pause {
		fmt.println("press Enter to exit...")
		buf: [16]byte
		_, _ = os.read(os.stdin, buf[:])
	}
	os.exit(exit_code)
}

run :: proc(args: Args) -> int {
	songs := args.songs
	if songs == "" {
		found: bool
		songs, found = osuclean.find_songs_folder()
		if !found {
			fmt.eprintln("could not find the Songs folder, pass it with --songs <path>")
			return 1
		}
	}
	kind, root := osuclean.check_install(songs)
	switch kind {
	case .Missing:
		fmt.eprintfln("not a folder: %s", songs)
		return 1
	case .Lazer:
		fmt.eprintln(osuclean.LAZER_TEXT)
		return 1
	case .Stable_Root:
		fmt.printfln("that is the osu! folder, using its Songs folder: %s", root)
		songs = root
	case .Unknown:
		fmt.eprintfln("warning: no osu!.exe next to %s - is this really an osu!stable Songs folder?", songs)
	case .Stable:
	}

	if (args.delete || args.redownload_broken) && osuclean.osu_stable_running(kind == .Stable ? root : "") {
		fmt.eprintln("osu! is running. Close it first: osu! keeps the beatmap list in memory and would")
		fmt.eprintln("write the old state back on exit. (A preview without --delete is fine.)")
		return 1
	}

	opts := args.opts
	dry_run := !args.delete
	plan: osuclean.Plan
	if !osuclean.plan_init(&plan, songs) {
		fmt.eprintln("out of memory")
		return 1
	}
	defer osuclean.plan_destroy(&plan)
	opts.plan = &plan

	db: osudb.Database
	ratings: map[string]osuclean.Star_Ratings
	ids: map[string]int
	defer {
		delete(ratings)
		delete(ids)
		osudb.destroy(&db)
	}
	doomed: unranked.Result
	defer unranked.destroy(&doomed)
	db_path := args.osu_db
	uses_grades := opts.grades.remove != {} || (opts.stars.enabled && opts.stars.skip_graded)
	needs_db := opts.stars.enabled || args.remove_unranked || args.remove_duplicates
	if db_path == "" && (needs_db || uses_grades) {
		found: bool
		db_path, found = osudb.find_database(songs)
		if !found && needs_db {
			fmt.eprintln("star / status / duplicate filter: osu!.db not found, pass it with --osu-db <path>")
			return 1
		}
		if !found {
			db_path = ""
		}
	}
	// the grade filter also reads it: old .osu files have no beatmap id of their own
	if db_path != "" && (needs_db || uses_grades) {
		err: osudb.Error
		db, err = osudb.load(db_path)
		if err != .None {
			fmt.eprintfln("star / status / duplicate filter: could not read %s (%v)", db_path, err)
			return 1
		}
		if uses_grades {
			ids = osudb.id_table(&db)
			opts.grades.ids = &ids
		}
		if args.remove_unranked {
			web.init()
			defer web.shutdown()
			doomed = unranked.find(&db, progress = proc(_: rawptr, done, total, id: int) {
				fmt.printf("\rstatus filter: checking set %d at the mirror (%d / %d)   ", id, done + 1, total)
			})
			fmt.printfln("\nstatus filter: %d pending difficulties in %d sets in osu!.db, %d confirmed by the mirror", doomed.candidates, doomed.sets, doomed.confirmed)
			for k in doomed.kept {
				fmt.printfln("  kept %d / %d: %v %s", k.set_id, k.beatmap_id, k.why, k.status)
			}
			opts.unranked = &doomed.doomed
		}
	}
	if opts.stars.enabled {
		opts.stars.convert_mode = osudb.rated_mode(&db)
		ratings = osudb.star_table(&db)
		opts.stars.ratings = &ratings
		fmt.printfln("star filter: ratings from %s (%d difficulties rated)", db_path, len(ratings))
		for r, m in opts.stars.ranges {
			if r.min_stars <= 0 && r.max_stars <= 0 {
				continue
			}
			as_convert := m == .Standard && opts.stars.convert_mode != .Standard ? fmt.tprintf(" (rated as %s converts)", mode_name(opts.stars.convert_mode)) : ""
			max_text := r.max_stars > 0 ? fmt.tprintf("%.1f", r.max_stars) : "no limit"
			fmt.printfln("  keep %s difficulties from %.1f to %s stars%s", mode_name(m), r.min_stars, max_text, as_convert)
		}
	}
	held: map[int]osuclean.Grade_Groups
	defer delete(held)
	if opts.grades.remove != {} || (opts.stars.enabled && opts.stars.skip_graded) {
		exe_dir := config.data_dir(context.temp_allocator)
		cache, cache_ok := grades.find_cache(exe_dir, args.user)
		if !cache_ok {
			fmt.eprintln("grade filter: no grade scan found next to the program (run osugrades first, and pass --user if there are several)")
			return 1
		}
		held = grades.held_grades(&cache)
		opts.grades.held = &held
		names: [dynamic]string
		names.allocator = context.temp_allocator
		for g in opts.grades.remove {
			append(&names, fmt.tprintf("%v", g))
		}
		if len(names) > 0 {
			fmt.printfln("grade filter: %d scanned difficulties of %s, deleting those graded %s", len(held), cache.username, strings.join(names[:], ", ", context.temp_allocator))
		}
		if opts.stars.enabled && opts.stars.skip_graded {
			fmt.printfln("star filter: difficulties %s has a grade on are kept whatever their stars", cache.username)
		}
	}
	state := Report_State{verbose = args.verbose, dry_run = dry_run}

	if args.log_path != "" {
		f, err := os.create(args.log_path)
		if err != nil {
			fmt.eprintfln("could not create log file %s: %v", args.log_path, err)
			return 1
		}
		state.log = f
	}
	defer if state.log != nil {
		os.close(state.log)
	}

	folders, list_ok := osuclean.list_beatmap_folders(songs)
	if !list_ok {
		fmt.eprintfln("could not read %s", songs)
		return 1
	}

	fmt.printfln("Songs folder: %s", songs)
	fmt.printfln("found %d beatmap folders", len(folders))
	if dry_run {
		fmt.println("*** DRY RUN: nothing will be deleted, run with --delete to clean ***")
	}
	fmt.println()

	start := time.tick_now()
	total: osuclean.Folder_Result
	skipped := 0
	sets_removed := 0
	broken: [dynamic]string

	skip: map[string]bool
	defer delete(skip)
	if args.remove_duplicates {
		known := make(map[string]int, len(db.beatmaps))
		defer delete(known)
		for bm in db.beatmaps {
			known[bm.folder] = bm.set_id
		}
		groups, _ := osuclean.find_duplicates(folders, &known, progress = proc(_: rawptr, done, total: int) {
			fmt.printf("\rduplicates: comparing set %d / %d   ", done + 1, total)
		})
		fmt.println()
		removed, differ := 0, 0
		for g in groups {
			for f in g.remove {
				r := osuclean.plan_duplicate(f, opts)
				if r.status == .Error {
					total.errors += 1
					fmt.printfln("  could not remove duplicate %s", f)
					continue
				}
				removed += 1
				skip[f] = true
				total.files_deleted += r.files_deleted
				total.bytes_freed += r.bytes_freed
				fmt.printfln("  duplicate %s (%s), the copy in %q stays", os.base(f), format_bytes(r.bytes_freed), os.base(g.keep))
			}
			for f in g.differ {
				differ += 1
				fmt.printfln("  duplicate kept, it has other difficulties: %s (next to %q)", os.base(f), os.base(g.keep))
			}
			delete(g.remove)
			delete(g.differ)
		}
		fmt.printfln("duplicates: %d sets in more than one folder, %d copies to remove, %d kept (other difficulties)", len(groups), removed, differ)
		delete(groups)
		fmt.println()
	}

	opts.remove_osu_copies = args.remove_duplicates
	osu_copies := 0
	for folder, i in folders {
		if folder in skip {
			continue
		}
		r := osuclean.process_beatmap_folder(folder, opts, report, &state)
		free_all(context.temp_allocator)

		total.files_deleted += r.files_deleted
		total.bytes_freed += r.bytes_freed
		total.dirs_removed += r.dirs_removed
		total.errors += r.errors
		osu_copies += r.osu_copies

		if r.status == .Removed_Set {
			sets_removed += 1
		} else if r.status != .Cleaned {
			skipped += 1
			if r.status == .Skipped_Audio_Missing {
				append(&broken, folder)
			}
			fmt.printfln("  skipped (%s): %s", status_text(r.status), os.base(folder))
		}
		if (i + 1) % 100 == 0 || i + 1 == len(folders) {
			fmt.printfln("%d / %d processed, %d files, %s so far", i + 1, len(folders), total.files_deleted, format_bytes(total.bytes_freed))
		}
	}

	verb := "to delete"
	fmt.println()
	fmt.printfln("plan: %d files (%s) %s, %d whole sets among them", plan.files, format_bytes(plan.bytes), verb, plan.sets)
	fmt.printfln("%d empty folders to remove", total.dirs_removed)
	if args.remove_duplicates {
		fmt.printfln("%d .osu files are exact copies of another one in the same folder", osu_copies)
	}
	if opts.remove_modes != {} || opts.stars.enabled {
		fmt.printfln("%d whole beatmap sets to remove (no difficulty left)", sets_removed)
	}
	fmt.printfln("%d beatmap folders skipped", skipped)
	if total.errors > 0 {
		fmt.printfln("%d errors (see log)", total.errors)
	}

	code := 0
	if !dry_run {
		code = execute(&plan, songs, args, &state)
	}
	elapsed := time.tick_since(start)
	secs := int(time.duration_seconds(elapsed))
	fmt.printfln("elapsed time: %dm %ds", secs / 60, secs % 60)

	if len(broken) > 0 {
		report_broken(songs, broken[:], args.redownload_broken, !opts.keep_video)
	}
	return code
}

// Carries out the plan. With --recycle the Recycle Bin of the Songs drive is
// checked first; nothing is deleted permanently or pushed out of the bin
// unless the matching --allow-* switch says so.
execute :: proc(plan: ^osuclean.Plan, songs: string, args: Args, state: ^Report_State) -> int {
	bin := osuclean.bin_info(songs)
	defer delete(bin.root)
	mode := osuclean.Bin_Mode.Permanent
	if args.recycle {
		mode = .Fit
		check, evicted := osuclean.check_bin(plan, bin)
		need := format_bytes(plan.bin_bytes)
		switch check {
		case .Fits:
			fmt.printfln("Recycle Bin %s: %s needed, %s of %s free", bin.root, need, format_bytes(bin.max - bin.used), format_bytes(bin.max))
		case .Unknown:
			fmt.printfln("Recycle Bin %s: size unknown, going on (Windows warns before deleting permanently)", bin.root)
		case .Evicts:
			fmt.printfln("Recycle Bin %s: %s needed, %s free: %s of older items would leave the bin", bin.root, need, format_bytes(bin.max - bin.used), format_bytes(evicted))
			switch {
			case args.allow_evict:     mode = .Evict
			case args.allow_permanent: mode = .Fit // what does not fit is asked about below
			case:
				fmt.eprintln("nothing deleted. Pass --allow-evict to go on anyway.")
				return 1
			}
		case .No_Bin, .Off, .Too_Big:
			if check == .No_Bin {
				fmt.printfln("drive %s has no Recycle Bin (removable or network drive): Windows would delete permanently", bin.root)
			} else if check == .Off {
				fmt.printfln("Recycle Bin %s is off for this drive: Windows would delete permanently", bin.root)
			} else {
				fmt.printfln("Recycle Bin %s holds at most %s, this clean needs %s", bin.root, format_bytes(bin.max), need)
			}
			if bin.policy {
				fmt.println("(the Recycle Bin settings come from an administrator policy)")
			}
			if !args.allow_permanent {
				fmt.eprintln("nothing deleted. Pass --allow-permanent to delete permanently, or make the bin bigger.")
				return 1
			}
			mode = .Permanent
		}
	}
	@(static) allow: [2]bool
	allow = {args.allow_evict, args.allow_permanent}
	ask := proc(_: rawptr, need, room: i64, can_evict: bool) -> osuclean.Bin_Answer {
		fmt.printfln("Recycle Bin full: the next step needs %s, %s left", format_bytes(need), format_bytes(room))
		switch {
		case can_evict && allow[0]: return .Evict
		case allow[1]:              return .Permanent
		}
		fmt.println("stopping here (see --allow-evict / --allow-permanent)")
		return .Stop
	}
	note := proc(user: rawptr, n: osuclean.Exec_Note) {
		state := (^Report_State)(user)
		tag: string
		#partial switch n.event {
		case .Changed: tag = "CHANGED"
		case .Failed:  tag = "FAIL   "
		case .File, .Set:
			if state.log != nil {
				fmt.fprintfln(state.log, "%s %s", n.recycled ? "RECYCLE" : "DELETE ", n.path, flush = false)
			}
			return
		case:
			return
		}
		if state.log != nil {
			fmt.fprintfln(state.log, "%s %s", tag, n.path, flush = false)
		}
		fmt.printfln("  %s %s", tag, n.path)
	}
	res := osuclean.execute_plan(plan, mode, bin, ask, note, state)
	fmt.println()
	fmt.printfln("done. %d files (%s) removed, %d sets, %d empty folders", res.files, format_bytes(res.recycled + res.deleted), res.sets, res.dirs)
	fmt.printfln("to the Recycle Bin: %s, deleted permanently: %s", format_bytes(res.recycled), format_bytes(res.deleted))
	if res.changed > 0 {
		fmt.printfln("%d entries changed while gathering and were left alone", res.changed)
	}
	if res.errors > 0 {
		fmt.printfln("%d could not be removed", res.errors)
	}
	if res.stopped {
		fmt.println("stopped before the end, the rest is still there")
		return 1
	}
	return res.errors > 0 ? 1 : 0
}

// Lists sets whose audio file is missing and optionally downloads them again.
report_broken :: proc(songs: string, broken: []string, redownload, no_video: bool) {
	fmt.println()
	fmt.printfln("%d broken beatmap sets (audio file missing), osu! can't play these:", len(broken))
	for folder in broken {
		if id, ok := osuclean.set_id_from_folder(folder); ok {
			fmt.printfln("  %s\n      %s", os.base(folder), mirror.set_download_url(id, no_video))
		} else {
			fmt.printfln("  %s\n      (no set id in the folder name, search it on the mirror by title)", os.base(folder))
		}
	}
	if !redownload {
		fmt.println("run with --redownload-broken to download them again")
		return
	}

	fmt.println()
	mirror.init()
	defer mirror.shutdown()

	ok_count := 0
	for folder in broken {
		id, has_id := osuclean.set_id_from_folder(folder)
		if !has_id {
			continue
		}
		dest := fmt.tprintf("%s\\%d.osz", songs, id)
		fmt.printf("downloading %d ...", id)
		err, status := mirror.download_set(id, dest, no_video, progress = print_progress)
		if err != .None {
			fmt.printfln("\rdownloading %d: failed, %s          ", id, mirror.error_text(err, status))
			continue
		}
		ok_count += 1
		info, _ := os.stat(dest, context.temp_allocator)
		moved := osuclean.recycle_paths({folder})
		fmt.printfln("\rdownloading %d: done (%s)%s          ", id, format_bytes(info.size), moved ? ", old folder moved to Recycle Bin" : ", could not move the old folder")
		free_all(context.temp_allocator)
	}
	fmt.printfln("%d of %d broken sets downloaded, start osu! or press F5 in song select to import them", ok_count, len(broken))
}

print_progress :: proc(user: rawptr, done, total: i64) -> bool {
	if total > 0 {
		fmt.printf("\rdownloading ... %s / %s   ", format_bytes(done), format_bytes(total))
	}
	return true
}

report :: proc(user: rawptr, action: osuclean.Action, path: string, size: i64) {
	state := (^Report_State)(user)
	tag: string
	switch action {
	case .Delete_File: tag = "DEL  "
	case .Remove_Dir:  tag = "RMDIR"
	case .Remove_Set:  tag = "RMSET"
	case .Osu_Copy:    tag = "COPY "
	case .Error:       tag = "FAIL "
	}
	if state.log != nil {
		fmt.fprintfln(state.log, "%s %s", tag, path, flush = false)
	}
	if state.verbose || action == .Error || action == .Osu_Copy {
		fmt.printfln("  %s %s", tag, path)
	}
}

status_text :: proc(s: osuclean.Folder_Status) -> string {
	switch s {
	case .Cleaned:               return "cleaned"
	case .Removed_Set:           return "removed"
	case .Skipped_Empty:         return "empty"
	case .Skipped_No_Osu:        return "no .osu file"
	case .Skipped_Unreadable:    return ".osu unreadable"
	case .Skipped_Audio_Missing: return "audio file not found"
	case .Error:                 return "could not read folder"
	}
	return "?"
}

format_bytes :: proc(n: i64) -> string {
	f := f64(n)
	switch {
	case f >= 1 << 30: return fmt.tprintf("%.2f GB", f / (1 << 30))
	case f >= 1 << 20: return fmt.tprintf("%.2f MB", f / (1 << 20))
	case f >= 1 << 10: return fmt.tprintf("%.2f KB", f / (1 << 10))
	}
	return fmt.tprintf("%d B", n)
}

parse_args :: proc() -> (args: Args, ok: bool) {
	argv := os.args[1:]
	for i := 0; i < len(argv); i += 1 {
		switch argv[i] {
		case "--songs", "--log", "--remove-modes", "--min-stars", "--max-stars", "--stars", "--osu-db", "--remove-grades", "--user":
			if i + 1 >= len(argv) {
				fmt.eprintfln("%s needs a value", argv[i])
				return
			}
			switch argv[i] {
			case "--songs": args.songs = argv[i + 1]
			case "--log":   args.log_path = argv[i + 1]
			case "--user":  args.user = argv[i + 1]
			case "--remove-grades":
				for part in strings.split(argv[i + 1], ",", context.temp_allocator) {
					switch strings.to_upper(strings.trim_space(part), context.temp_allocator) {
					case "SS": args.opts.grades.remove += {.SS}
					case "S":  args.opts.grades.remove += {.S}
					case "A":  args.opts.grades.remove += {.A}
					case "B":  args.opts.grades.remove += {.B}
					case "C":  args.opts.grades.remove += {.C}
					case "D":  args.opts.grades.remove += {.D}
					case:
						fmt.eprintfln("--remove-grades: unknown grade %q (use SS,S,A,B,C,D)", part)
						return
					}
				}
			case "--osu-db":
				args.osu_db = argv[i + 1]
			case "--min-stars", "--max-stars":
				v, v_ok := strconv.parse_f32(argv[i + 1])
				if !v_ok || v < 0 {
					fmt.eprintfln("%s needs a number like 4.5", argv[i])
					return
				}
				args.opts.stars.enabled = true
				for &r in args.opts.stars.ranges {
					if argv[i] == "--min-stars" {
						r.min_stars = v
					} else {
						r.max_stars = v
					}
				}
			case "--stars":
				mode, r, range_ok := parse_star_range(argv[i + 1])
				if !range_ok {
					fmt.eprintfln("--stars needs <mode>=<min>-<max>, like catch=0-4.1 or std=2-")
					return
				}
				args.opts.stars.enabled = true
				args.opts.stars.ranges[mode] = r
			case "--remove-modes":
				modes, modes_ok := parse_modes(argv[i + 1])
				if !modes_ok {
					return
				}
				args.opts.remove_modes = modes
			}
			i += 1
		case "--delete":          args.delete = true
		case "--redownload-broken": args.redownload_broken = true
		case "--recycle":         args.recycle = true
		case "--allow-evict":     args.allow_evict = true
		case "--allow-permanent": args.allow_permanent = true
		case "--keep-video":      args.opts.keep_video = true
		case "--keep-storyboard": args.opts.keep_storyboard = true
		case "--keep-hitsounds":  args.opts.keep_hitsounds = true
		case "--remove-unranked": args.remove_unranked = true
		case "--remove-duplicates": args.remove_duplicates = true
		case "--stars-skip-graded": args.opts.stars.skip_graded = true
		case "--keep-skin":       args.opts.keep_skin = true
		case "--delete-backgrounds": args.opts.delete_backgrounds = true
		case "--verbose":  args.verbose = true
		case "--no-pause": args.no_pause = true
		case "--help", "-h", "/?":
			fmt.print(HELP)
			os.exit(0)
		case:
			fmt.eprintfln("unknown option: %s\n", argv[i])
			fmt.eprint(HELP)
			return
		}
	}
	return args, true
}

parse_modes :: proc(list: string) -> (modes: osuclean.Game_Modes, ok: bool) {
	rest := list
	for part in strings.split_iterator(&rest, ",") {
		switch strings.to_lower(strings.trim_space(part), context.temp_allocator) {
		case "std", "standard", "osu": modes += {.Standard}
		case "taiko":                  modes += {.Taiko}
		case "catch", "ctb", "fruits": modes += {.Catch}
		case "mania":                  modes += {.Mania}
		case:
			fmt.eprintfln("unknown mode %q (use std, taiko, catch, mania)", part)
			return
		}
	}
	if modes == {.Standard, .Taiko, .Catch, .Mania} {
		fmt.eprintln("refusing to remove all four modes: that would delete every beatmap")
		return
	}
	return modes, true
}

// "catch=0-4.1", "std=2-" (no upper limit), "taiko=-5"
parse_star_range :: proc(text: string) -> (mode: osuclean.Game_Mode, r: osuclean.Star_Range, ok: bool) {
	eq := strings.index_byte(text, '=')
	dash := strings.last_index_byte(text, '-')
	if eq < 0 || dash < eq {
		return
	}
	switch strings.to_lower(strings.trim_space(text[:eq]), context.temp_allocator) {
	case "std", "standard", "osu": mode = .Standard
	case "taiko":                  mode = .Taiko
	case "catch", "ctb", "fruits": mode = .Catch
	case "mania":                  mode = .Mania
	case:
		return
	}
	lo, hi := strings.trim_space(text[eq + 1:dash]), strings.trim_space(text[dash + 1:])
	if lo != "" {
		r.min_stars = strconv.parse_f32(lo) or_return
	}
	if hi != "" {
		r.max_stars = strconv.parse_f32(hi) or_return
	}
	if r.min_stars < 0 || r.max_stars < 0 || (r.max_stars > 0 && r.max_stars < r.min_stars) {
		return
	}
	return mode, r, true
}

mode_name :: proc(m: osuclean.Game_Mode) -> string {
	switch m {
	case .Standard: return "osu!"
	case .Taiko:    return "Taiko"
	case .Catch:    return "Catch"
	case .Mania:    return "Mania"
	}
	return "?"
}
