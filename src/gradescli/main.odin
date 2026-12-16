package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import config "../config"
import grades "../grades"
import mirror "../mirror"
import osuapi "../osuapi"
import osuclean "../osuclean"
import osudb "../osudb"
import web "../web"

HELP :: `osugrades - download the beatmaps you hold certain grades on

Scans your played beatmaps through the osu! API (one request per beatmap,
paced to --rpm), caches the results next to the program, and lists or
downloads the sets with the chosen grades that are missing from Songs.
The first scan of a big profile takes hours; later runs only check new maps.
Ctrl+C is safe: progress is saved every few beatmaps.

Usage: osugrades --user <name> [options]

  --user <name>     osu! username or id
  --modes <list>    comma separated: std, taiko, catch, mania (default catch)
                    modes you have never played are skipped automatically
  --no-converts     only maps made for the mode, no osu!standard converts
  --grades <list>   comma separated: SS, S, A, B, C, D (default S,A)
                    SS includes silver SS, S includes silver S
  --songs <path>    Songs folder (default: detected like osuclean)
  --rpm <n>         API requests per minute (default 60)
  --full            check every played beatmap again (takes as long as the first
                    scan); normally only new and replayed beatmaps are checked
  --no-scan         only use the cache, no API requests
  --drift-history   list the stored profile-counter checks (one per finished scan)
  --splits          list beatmaps where osu!stable shows another grade than the
                    website counts (best classic score vs best standardised score)
  --stable          a grade also counts when osu!stable shows it (best classic
                    score), not only when the website counts it
  --maps <list>     list every scanned beatmap with these exact grades, e.g.
                    S,SH (XH = silver SS, X = SS, SH = silver S, S, A, B, C, D)
  --download        download the missing sets from the mirror into Songs
                    (one at a time)
  --no-video        download without video
  --list            print every missing set
  --limit <n>       check at most n beatmaps this run
  --max-downloads <n>  download at most n sets this run
`

Args :: struct {
	user:     string,
	filter:   grades.Mode_Filter,
	wanted:   grades.Ranks,
	songs:    string,
	rpm:      int,
	full:     bool,
	no_scan:  bool,
	drift_history: bool,
	splits:   bool,
	stable:   bool,
	maps:     grades.Ranks,
	download: bool,
	no_video: bool,
	list:     bool,
	limit:    int,
	max_downloads: int,
}

main :: proc() {
	args, ok := parse_args()
	if !ok {
		os.exit(2)
	}
	os.exit(run(args))
}

run :: proc(args: Args) -> int {
	exe_dir := config.data_dir()

	songs := args.songs
	if songs == "" {
		found: bool
		if songs, found = osuclean.find_songs_folder(); !found {
			fmt.eprintln("could not find the Songs folder, pass it with --songs <path>")
			return 1
		}
	}

	switch kind, root := osuclean.check_install(songs); kind {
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

	web.init()
	defer web.shutdown()

	client_id, secret, cred_ok := config.load_credentials()
	if !cred_ok {
		fmt.eprintln("no osu! API access set up yet: open osutools.exe once, click \"API access...\" and enter your Client ID and Secret")
		return 1
	}
	client := osuapi.Client{client_id = client_id, client_secret = secret, requests_per_minute = args.rpm}
	defer osuapi.destroy(&client)

	if err := osuapi.authenticate(&client); err != .None {
		fmt.eprintfln("osu! API login failed: %v (HTTP %d). Check the Client-ID and Secret.", err, client.last_status)
		return 1
	}
	user, uerr := osuapi.get_user(&client, args.user)
	if uerr != .None {
		fmt.eprintfln("user %q not found (%v)", args.user, uerr)
		return 1
	}
	filter := args.filter
	fmt.printfln("user: %s (id %d)", user.username, user.id)
	if !args.no_scan {
		played, perr := grades.played_modes(&client, user.id, filter)
		if perr != .None {
			fmt.eprintfln("could not read the profile: %v", perr)
			return 1
		}
		if skipped := filter.modes - played; skipped != {} {
			fmt.printfln("skipping modes without any plays: %s", modes_text(skipped))
		}
		filter.modes = played
		if filter.modes == {} {
			fmt.println("no plays in the selected modes, nothing to do")
			return 0
		}
	}
	fmt.printfln("modes: %s%s", modes_text(filter.modes), filter.converts ? " (with converts)" : "")

	cache_file := grades.cache_path(exe_dir, user.id)
	cache, loaded := grades.load_cache(cache_file)
	if !loaded || cache.user_id != user.id {
		cache = grades.Cache{user_id = user.id, username = strings.clone(user.username)}
	}
	fmt.printfln("cache: %s (%d lookups so far)", cache_file, len(cache.checked))

	if !args.no_scan {
		start := time.tick_now()
		err := grades.scan(&client, &cache, cache_file, {filter = filter, full = args.full, limit = args.limit}, print_progress)
		fmt.println()
		if err != .None {
			fmt.eprintfln("scan stopped: %v (HTTP %d). Progress is saved, run again to continue.", err, client.last_status)
			return 1
		}
		fmt.printfln("scan done in %v", time.tick_since(start))
		if args.limit == 0 {
			if derr := grades.measure_drift(&client, &cache, cache_file, filter.modes, filter.converts); derr != .None {
				fmt.eprintfln("could not read the profile's grade counters: %v", derr)
			} else {
				for m in filter.modes {
					print_drift(&cache, m)
				}
			}
		}
	}
	if args.drift_history {
		print_drift_history(&cache)
	}
	if args.splits {
		splits, unknown := grades.find_splits(&cache, filter)
		defer delete(splits)
		fmt.printfln("%d beatmaps where osu!stable shows another grade than the website counts:", len(splits))
		for sp in splits {
			fmt.printfln("  stable %-2s  web %-2s  %8d  %s - %s [%s]", sp.stable, sp.web, sp.beatmap_id, sp.artist, sp.title, sp.version)
		}
		if unknown > 0 {
			fmt.printfln("  %d scores were looked up before stable grades were stored: run once with --full to include them", unknown)
		}
	}

	if args.maps != {} {
		maps, unknown := grades.find_graded(&cache, args.maps, filter, args.stable)
		defer delete(maps)
		fmt.printfln("%d beatmaps with %s:", len(maps), ranks_text(args.maps))
		for m in maps {
			stable := m.stable != "" && m.stable != "-" && m.stable != m.web ? fmt.tprintf("  (stable %s)", m.stable) : ""
			fmt.printfln("  %-2s  %8d  %s - %s [%s]%s", m.web, m.beatmap_id, m.artist, m.title, m.version, stable)
		}
		if unknown > 0 {
			fmt.printfln("  %d scores were looked up before stable grades were stored: run once with --full to include them", unknown)
		}
	}

	// what's already here
	db: osudb.Database
	if db_path, found := osudb.find_database(songs); found {
		db, _ = osudb.load(db_path)
	}
	defer osudb.destroy(&db)
	local := grades.local_set_ids(songs, &db)
	defer delete(local)

	sel := grades.select_missing(&cache, args.wanted, filter, &local, stable = args.stable)
	defer delete(sel.missing)
	fmt.println()
	fmt.printfln("grades %s: %d difficulties in %d sets", ranks_text(args.wanted), sel.matching_maps, sel.matching_sets)
	fmt.printfln("  %d sets already in Songs, %d missing", sel.already_local, len(sel.missing))
	if sel.unchecked > 0 {
		fmt.printfln("  %d lookups not done yet (run without --no-scan)", sel.unchecked)
	}
	if args.list {
		for m in sel.missing {
			fmt.printfln("  %8d  %s - %s  (%s in %s)", m.set_id, m.artist, m.title, ranks_text(m.ranks), modes_text(m.modes))
		}
	}

	if args.download && len(sel.missing) > 0 {
		fmt.println()
		ok_count := 0
		todo := sel.missing[:]
		if args.max_downloads > 0 && len(todo) > args.max_downloads {
			todo = todo[:args.max_downloads]
		}
		for m, i in todo {
			dest := fmt.tprintf("%s\\%d.osz", songs, m.set_id)
			fmt.printf("[%d/%d] %d %s - %s ...", i + 1, len(todo), m.set_id, m.artist, m.title)
			err, status := mirror.download_set(m.set_id, dest, args.no_video)
			if err != .None {
				fmt.printfln(" failed: %s", mirror.error_text(err, status))
			} else {
				ok_count += 1
				fmt.println(" ok")
			}
			free_all(context.temp_allocator)
		}
		fmt.printfln("%d of %d sets downloaded. Start osu! or press F5 in song select to import them.", ok_count, len(todo))
	} else if len(sel.missing) > 0 {
		fmt.println("run with --download to fetch them from the mirror")
	}
	return 0
}

print_progress :: proc(user: rawptr, phase: grades.Phase, done, total: int) {
	switch phase {
	case .Played_List:
		fmt.printf("\rfetching played beatmaps: %d", done)
	case .Scores:
		if done == 0 {
			fmt.println()
			if total > 0 {
				mins := total / 60
				fmt.printfln("%d score lookups to do, about %dh %dm at 60 requests/minute", total, mins / 60, mins % 60)
			}
		}
		fmt.printf("\rchecking scores: %d / %d   ", done, total)
	}
}

parse_args :: proc() -> (args: Args, ok: bool) {
	args.filter = {modes = {.Catch}, converts = true}
	args.wanted = {.SH, .S, .A}
	args.rpm = 60
	argv := os.args[1:]
	for i := 0; i < len(argv); i += 1 {
		arg := argv[i]
		switch arg {
		case "--user", "--modes", "--grades", "--maps", "--songs", "--rpm", "--limit", "--max-downloads":
			if i + 1 >= len(argv) {
				fmt.eprintfln("%s needs a value", arg)
				return
			}
			v := argv[i + 1]
			i += 1
			switch arg {
			case "--user":  args.user = v
			case "--songs": args.songs = v
			case "--limit", "--max-downloads":
				n, n_ok := strconv.parse_int(v)
				if !n_ok || n < 1 {
					fmt.eprintfln("%s needs a positive number", arg)
					return
				}
				if arg == "--limit" {
					args.limit = n
				} else {
					args.max_downloads = n
				}
			case "--rpm":
				n, n_ok := strconv.parse_int(v)
				if !n_ok || n < 1 || n > 600 {
					fmt.eprintln("--rpm must be between 1 and 600")
					return
				}
				args.rpm = n
			case "--modes":
				args.filter.modes = {}
				rest := v
				for part in strings.split_iterator(&rest, ",") {
					switch strings.to_lower(strings.trim_space(part), context.temp_allocator) {
					case "std", "osu", "standard": args.filter.modes += {.Standard}
					case "taiko":                  args.filter.modes += {.Taiko}
					case "catch", "ctb", "fruits": args.filter.modes += {.Catch}
					case "mania":                  args.filter.modes += {.Mania}
					case:
						fmt.eprintfln("unknown mode %q", part)
						return
					}
				}
			case "--maps":
				rest := v
				for part in strings.split_iterator(&rest, ",") {
					name := strings.to_upper(strings.trim_space(part), context.temp_allocator)
					r, rok := grades.parse_rank(name == "SS" ? "X" : name)
					if !rok {
						fmt.eprintfln("unknown grade %q", part)
						return
					}
					args.maps += {r}
				}
			case "--grades":
				args.wanted = {}
				rest := v
				for part in strings.split_iterator(&rest, ",") {
					switch strings.to_upper(strings.trim_space(part), context.temp_allocator) {
					case "SS", "X", "XH": args.wanted += {.X, .XH}
					case "S", "SH":       args.wanted += {.S, .SH}
					case "A":             args.wanted += {.A}
					case "B":             args.wanted += {.B}
					case "C":             args.wanted += {.C}
					case "D":             args.wanted += {.D}
					case:
						fmt.eprintfln("unknown grade %q", part)
						return
					}
				}
			}
		case "--full":     args.full = true
		case "--no-converts": args.filter.converts = false
		case "--no-scan":  args.no_scan = true
		case "--drift-history": args.drift_history = true
		case "--splits":   args.splits = true
		case "--stable":   args.stable = true
		case "--download": args.download = true
		case "--no-video": args.no_video = true
		case "--list":     args.list = true
		case "--help", "-h", "/?":
			fmt.print(HELP)
			os.exit(0)
		case:
			fmt.eprintfln("unknown option: %s\n", arg)
			fmt.eprint(HELP)
			return
		}
	}
	if args.user == "" {
		fmt.eprintln("--user is required\n")
		fmt.eprint(HELP)
		return
	}
	return args, true
}

ranks_text :: proc(r: grades.Ranks) -> string {
	names := [grades.Rank]string{.XH = "SS (silver)", .X = "SS", .SH = "S (silver)", .S = "S", .A = "A", .B = "B", .C = "C", .D = "D"}
	b := strings.builder_make(context.temp_allocator)
	for rank in grades.Rank {
		if rank in r {
			if strings.builder_len(b) > 0 {
				strings.write_string(&b, ", ")
			}
			strings.write_string(&b, names[rank])
		}
	}
	return strings.to_string(b)
}

modes_text :: proc(m: osuclean.Game_Modes) -> string {
	names := [osuclean.Game_Mode]string{.Standard = "osu!", .Taiko = "taiko", .Catch = "catch", .Mania = "mania"}
	b := strings.builder_make(context.temp_allocator)
	for mode in osuclean.Game_Mode {
		if mode in m {
			if strings.builder_len(b) > 0 {
				strings.write_string(&b, ", ")
			}
			strings.write_string(&b, names[mode])
		}
	}
	return strings.to_string(b)
}

// Profile counters against the recount from the newest scan of a mode.
print_drift :: proc(cache: ^grades.Cache, m: osuclean.Game_Mode) {
	last, prev := grades.last_snapshots(cache, m)
	if last == nil {
		return
	}
	name := modes_text({m})
	if last.partial {
		fmt.printfln("%s: no counter check without converts (--converts)", name)
		return
	}
	d := grades.drift_of(last^)
	p := last.profile
	if d == {} {
		fmt.printfln("%s: profile counters match the best scores (SSH %d, SS %d, SH %d, S %d, A %d)", name, p.ssh, p.ss, p.sh, p.s, p.a)
	} else {
		fmt.printfln("%s: profile counters differ from the best scores (profile minus scores): SSH %+d, SS %+d, SH %+d, S %+d, A %+d", name, d.ssh, d.ss, d.sh, d.s, d.a)
	}
	if prev == nil || prev.partial || grades.drift_of(prev^) == d {
		return
	}
	fmt.printfln("the difference changed since the scan of %s UTC; beatmaps played in between:", prev.at)
	if last.checked == 0 {
		fmt.println("  none: no beatmap was played again, the profile counters changed on their own")
		return
	}
	if len(last.rechecked) == 0 {
		fmt.printfln("  (too many to list: %d beatmaps were checked)", last.checked)
		return
	}
	for b in grades.played_between(cache, last, context.temp_allocator) {
		fmt.printfln("  %8d  %s - %s [%s]", b.beatmap_id, b.artist, b.title, b.version)
	}
}

// Every stored snapshot, oldest first.
print_drift_history :: proc(cache: ^grades.Cache) {
	fmt.println("counter snapshots (UTC, mode, profile SSH/SS/SH/S/A, difference profile minus scores):")
	for s in cache.drift {
		p := s.profile
		d := grades.drift_of(s)
		note := s.partial ? "  (without converts, not comparable)" : ""
		fmt.printfln("  %s  %-6s  %d/%d/%d/%d/%d  %+d/%+d/%+d/%+d/%+d  %d checked%s", s.at, s.mode, p.ssh, p.ss, p.sh, p.s, p.a, d.ssh, d.ss, d.sh, d.s, d.a, s.checked, note)
	}
}
