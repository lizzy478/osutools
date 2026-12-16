package osuclean

import "core:crypto/legacy/md5"
import "core:os"
import "core:slice"
import "core:strings"

Options :: struct {
	plan:            ^Plan,      // what to delete is written here (see plan.odin); nil = only report
	remove_modes:    Game_Modes, // difficulties of these modes are deleted; a set left with none is removed entirely
	keep_video:      bool,
	keep_storyboard: bool,       // .osb files and every file a storyboard references
	keep_hitsounds:  bool,       // custom hitsound samples
	keep_skin:       bool,       // beatmap skin overrides (hitcircle.png, combobreak.wav, ...)
	delete_backgrounds: bool,    // also delete the background images (osu! then notes missing resources)
	stars:           Star_Filter,
	grades:          Grade_Filter,
	// difficulties of pending / WIP / graveyard sets, confirmed at the mirror
	// (see package unranked): "<folder>\<file.osu>" lowercase
	unranked:        ^map[string]bool,
	// the same .osu file twice in one folder under another name (e.g. "Myka's
	// Hard" and "Myka_s Hard"): osu! lists and counts both, one copy goes
	remove_osu_copies: bool,
}

// Deletes difficulties by the player's own grade on them, from a grade scan
// (see grades.held_grades). Difficulties without a known grade are kept.
Grade_Group :: enum {
	SS, // also silver SS
	S,  // also silver S
	A,
	B,
	C,
	D,
}

Grade_Groups :: bit_set[Grade_Group]

Grade_Filter :: struct {
	remove: Grade_Groups,
	held:   ^map[int]Grade_Groups, // beatmap id -> grades of the player's best scores (all scanned modes)
	ids:    ^map[string]int,       // "<folder>\\<file.osu>" lowercase -> beatmap id from osu!.db (preferred over the file's BeatmapID line)
}

// Deletes difficulties outside a star range. Ratings come from osu!.db
// (see osudb.star_map); difficulties without a rating are always kept.
Star_Range :: struct {
	min_stars: f32,
	max_stars: f32, // 0 = no upper limit; 0..0 = this mode isn't filtered
}

Star_Ratings :: [Game_Mode]f32

Star_Filter :: struct {
	enabled:      bool,
	ranges:       [Game_Mode]Star_Range, // by the difficulty's own mode
	convert_mode: Game_Mode,             // osu!standard maps are rated in this mode (converts)
	ratings:      ^map[string]Star_Ratings, // "<folder>\<file.osu>" lowercase -> stars per mode
	skip_graded:  bool, // difficulties the player has a grade on are not filtered by stars (needs grades.held)
}

Action :: enum {
	Delete_File,
	Remove_Dir,
	Remove_Set, // whole beatmap folder, `size` is the folder total
	Osu_Copy,   // a .osu file that is an exact copy of another one in the folder (reported before its Delete_File)
	Error,
}

// Called for every file or directory the cleaner deletes (or would delete in a
// dry run), and for every failure. `path` is the full path.
Report_Proc :: #type proc(user: rawptr, action: Action, path: string, size: i64)

Folder_Status :: enum {
	Cleaned,
	Removed_Set,           // no difficulty left after the mode/star filters
	Skipped_Empty,        // no files at all
	Skipped_No_Osu,        // no .osu file, so what is needed is unknown
	Skipped_Unreadable,    // a .osu file could not be read
	Skipped_Audio_Missing, // none of the referenced audio files exist: parsing is off, leave it alone
	Error,                 // the folder could not be listed
}

Folder_Result :: struct {
	status:        Folder_Status,
	files_deleted: int,
	bytes_freed:   i64,
	dirs_removed:  int,
	errors:        int,
	osu_copies:    int, // .osu files dropped as copies of another one in the same folder
}

@(private)
Beatmap_File :: struct {
	rel:  string, // relative to the beatmap folder, as on disk
	key:  string, // normalized for comparison
	full: string,
	size: i64,
}

// Decides what to clean in one beatmap folder. Keeps the .osu files of wanted
// modes plus the audio and background they reference, and optionally videos,
// storyboards and hitsounds. Everything else is put into opts.plan, then the
// directories left empty. A set whose difficulties are all filtered out is
// planned as a whole. Nothing is deleted here: see execute_plan.
//
// Everything is allocated with context.temp_allocator; the caller should
// free_all(context.temp_allocator) after each folder.
process_beatmap_folder :: proc(folder: string, opts: Options, report: Report_Proc = nil, user: rawptr = nil) -> (result: Folder_Result) {
	context.allocator = context.temp_allocator

	files: [dynamic]Beatmap_File
	dirs: [dynamic]string
	if !collect_entries(folder, "", &files, &dirs) {
		result.status = .Error
		return
	}
	if len(files) == 0 {
		result.status = .Skipped_Empty
		return
	}

	present := make(map[string]bool)
	for f in files {
		present[f.key] = true
	}

	copies := opts.remove_osu_copies ? find_osu_copies(files[:]) : nil

	keep := make(map[string]bool)
	add_keep :: proc(keep: ^map[string]bool, base_dir, path: string) {
		if path != "" {
			keep[make_key(join_rel(base_dir, path))] = true
		}
	}

	has_osu := false
	kept_diffs := 0
	audio_referenced := false
	audio_found := false

	for f in files {
		ext := os.ext(f.rel)
		if strings.equal_fold(ext, ".osb") {
			if opts.keep_storyboard {
				keep[f.key] = true
				info, ok := parse_osu_file(f.full)
				if !ok {
					result.status = .Skipped_Unreadable
					return
				}
				for p in info.storyboard_files {
					add_keep(&keep, parent_rel(f.rel), p)
				}
				// a storyboard may declare the video itself
				if opts.keep_video {
					for p in info.videos {
						add_keep(&keep, parent_rel(f.rel), p)
					}
				}
			}
			continue
		}
		if !strings.equal_fold(ext, ".osu") {
			if opts.keep_hitsounds && is_hitsound_name(f.rel) {
				keep[f.key] = true
			}
			if opts.keep_skin && is_skin_element(f.rel) {
				keep[f.key] = true
			}
			continue
		}

		has_osu = true
		if f.key in copies {
			result.osu_copies += 1
			if report != nil {
				report(user, .Osu_Copy, f.full, f.size)
			}
			continue // the identical file under the other name stays
		}
		info, ok := parse_osu_file(f.full)
		if !ok {
			result.status = .Skipped_Unreadable
			return
		}
		// The id osu! stored in osu!.db comes first: old .osu files have no
		// BeatmapID line, and in re-uploaded sets the line can be out of date.
		beatmap_id := info.beatmap_id
		if opts.grades.ids != nil {
			key := strings.to_lower(strings.concatenate({os.base(folder), "\\", f.rel}, context.temp_allocator), context.temp_allocator)
			if id, found := opts.grades.ids[key]; found {
				beatmap_id = id
			}
		}
		stars_pass := (opts.stars.skip_graded && has_grade(opts.grades, beatmap_id)) || stars_ok(opts.stars, folder, f.rel, info.mode)
		if info.mode in opts.remove_modes || !stars_pass || !grade_ok(opts.grades, beatmap_id) || is_unranked(opts.unranked, folder, f.rel) {
			continue // not kept: the .osu gets deleted with the rest
		}
		kept_diffs += 1
		keep[f.key] = true

		// paths inside a .osu are relative to the .osu file's own folder
		osu_dir := parent_rel(f.rel)
		if info.audio != "" {
			audio_referenced = true
			k := make_key(join_rel(osu_dir, info.audio))
			keep[k] = true
			if present[k] {
				audio_found = true
			}
		}
		if !opts.delete_backgrounds {
			add_keep(&keep, osu_dir, info.background)
		}
		if opts.keep_video {
			for p in info.videos {
				add_keep(&keep, osu_dir, p)
			}
		}
		if opts.keep_storyboard {
			for p in info.storyboard_files {
				add_keep(&keep, osu_dir, p)
			}
		}
		if opts.keep_hitsounds {
			for p in info.hitsound_files {
				add_keep(&keep, osu_dir, p)
			}
		}
	}

	if !has_osu {
		result.status = .Skipped_No_Osu
		return
	}
	if kept_diffs == 0 {
		return remove_whole_set(folder, files[:], opts, report, user)
	}
	if !audio_referenced || !audio_found {
		result.status = .Skipped_Audio_Missing
		plan_add_broken(opts.plan, folder)
		return
	}

	// directories that still hold something after cleaning must stay
	occupied := make(map[string]bool)
	for f in files {
		if keep[f.key] {
			mark_parents(&occupied, f.rel)
			continue
		}
		plan_add(opts.plan, .File, f.full, f.size)
		result.files_deleted += 1
		result.bytes_freed += f.size
		if report != nil {
			report(user, .Delete_File, f.full, f.size)
		}
	}

	// deepest first: a child path is always longer than its parent, so the
	// plan empties a folder before it removes the folder
	slice.sort_by(dirs[:], proc(a, b: string) -> bool {return len(a) > len(b)})
	for d in dirs {
		if occupied[make_key(d)] {
			continue
		}
		full := join_full(folder, d)
		plan_add(opts.plan, .Dir, full, 0)
		result.dirs_removed += 1
		if report != nil {
			report(user, .Remove_Dir, full, 0)
		}
	}

	result.status = .Cleaned
	return
}

@(private)
// A difficulty goes only when every grade the player holds on it (one per
// scanned mode) is one to remove: an SS in catch but an A in taiko keeps it.
is_unranked :: proc(doomed: ^map[string]bool, folder, rel: string) -> bool {
	if doomed == nil || len(doomed) == 0 {
		return false
	}
	return doomed[strings.to_lower(strings.concatenate({os.base(folder), "\\", rel}))]
}

// True when the scan knows a grade of the player on this difficulty.
has_grade :: proc(filter: Grade_Filter, beatmap_id: int) -> bool {
	if filter.held == nil || beatmap_id <= 0 {
		return false
	}
	return filter.held[beatmap_id] != {}
}

grade_ok :: proc(filter: Grade_Filter, beatmap_id: int) -> bool {
	if filter.remove == {} || filter.held == nil || beatmap_id <= 0 {
		return true
	}
	held, found := filter.held[beatmap_id]
	if !found || held == {} {
		return true
	}
	return !(held <= filter.remove)
}

stars_ok :: proc(filter: Star_Filter, folder, rel: string, mode: Game_Mode) -> bool {
	if !filter.enabled || filter.ratings == nil {
		return true
	}
	r := filter.ranges[mode]
	if r.min_stars <= 0 && r.max_stars <= 0 {
		return true // no range for this mode
	}
	key := strings.to_lower(strings.concatenate({os.base(folder), "\\", rel}))
	table, found := filter.ratings[key]
	if !found {
		return true
	}
	// standard maps count as converts in the played mode; native maps in
	// their own mode. Fall back to any rating that exists.
	stars := mode == .Standard ? table[filter.convert_mode] : table[mode]
	if stars <= 0 {
		stars = table[mode]
	}
	if stars <= 0 {
		for v in table {
			if v > 0 {
				stars = v
				break
			}
		}
	}
	if stars <= 0 {
		return true // unrated: keep
	}
	return stars >= r.min_stars && (r.max_stars <= 0 || stars <= r.max_stars)
}

@(private)
remove_whole_set :: proc(folder: string, files: []Beatmap_File, opts: Options, report: Report_Proc, user: rawptr) -> (result: Folder_Result) {
	total, rounded: i64
	cluster := opts.plan != nil ? opts.plan.cluster : 4096
	for f in files {
		total += f.size
		rounded += round_up(f.size, cluster)
	}
	plan_add(opts.plan, .Set, folder, total, len(files), rounded)
	result.status = .Removed_Set
	result.files_deleted = len(files)
	result.bytes_freed = total
	if report != nil {
		report(user, .Remove_Set, folder, total)
	}
	return
}

// Beatmap folders imported from an .osz are named "<set id> Artist - Title".
// Returns the set id, or false for folders without one (very old or manual).
set_id_from_folder :: proc(folder: string) -> (id: int, ok: bool) {
	name := os.base(folder)
	digits := 0
	for digits < len(name) && name[digits] >= '0' && name[digits] <= '9' {
		digits += 1
	}
	if digits == 0 || digits > 9 || (digits < len(name) && name[digits] != ' ') {
		return
	}
	for ch in name[:digits] {
		id = id * 10 + int(ch - '0')
	}
	return id, id > 0
}

// Lists the beatmap folders (direct subdirectories) of a Songs folder.
// Allocates with `allocator`.
list_beatmap_folders :: proc(songs_dir: string, allocator := context.allocator) -> (folders: []string, ok: bool) {
	// backslashes only: the Recycle Bin (SHFileOperation) does not accept "/"
	dir, _ := strings.replace_all(songs_dir, "/", "\\", context.temp_allocator)
	entries, list_ok := list_dir(dir)
	if !list_ok {
		return
	}
	out := make([dynamic]string, 0, len(entries), allocator)
	for e in entries {
		if e.is_dir {
			append(&out, join_full(dir, e.name, allocator))
		}
	}
	slice.sort_by(out[:], proc(a, b: string) -> bool {return a < b})
	return out[:], true
}

// Recursively collects regular files and subdirectories (relative paths).
// Symlinks and other special entries are neither followed nor deleted.
@(private)
collect_entries :: proc(root, rel: string, files: ^[dynamic]Beatmap_File, dirs: ^[dynamic]string) -> bool {
	dir := join_full(root, rel)
	entries, ok := list_dir(dir)
	if !ok {
		return false
	}
	for e in entries {
		child := join_rel(rel, e.name)
		if e.is_dir {
			append(dirs, child)
			if !collect_entries(root, child, files, dirs) {
				return false
			}
		} else {
			append(files, Beatmap_File{rel = child, key = make_key(child), full = join_full(dir, e.name), size = e.size})
		}
	}
	return true
}

// Normalized form used to compare paths: lowercase, backslashes, no "./" prefix.
// .osu files may use either slash direction.
@(private)
make_key :: proc(rel: string) -> string {
	k, _ := strings.replace_all(rel, "/", "\\")
	k = strings.trim_space(k)
	for strings.has_prefix(k, ".\\") {
		k = k[2:]
	}
	return strings.to_lower(k)
}

@(private)
join_rel :: proc(dir, name: string) -> string {
	if dir == "" {
		return name
	}
	return strings.concatenate({dir, "\\", name})
}

@(private)
join_full :: proc(root, rel: string, allocator := context.allocator) -> string {
	if rel == "" {
		return strings.clone(root, allocator)
	}
	return strings.concatenate({root, "\\", rel}, allocator)
}

@(private)
parent_rel :: proc(rel: string) -> string {
	i := strings.last_index_any(rel, "\\/")
	if i < 0 {
		return ""
	}
	return rel[:i]
}

@(private)
mark_parents :: proc(set: ^map[string]bool, rel: string) {
	for p := parent_rel(rel); p != ""; p = parent_rel(p) {
		set[make_key(p)] = true
	}
}

// .osu files with exactly the same content as another one in the same
// directory, by key. Of each such group the file with the fewest underscores
// in its name stays (tools that rename files turn ' and other characters into
// _), then the shorter name, then the first in sort order.
@(private)
find_osu_copies :: proc(files: []Beatmap_File) -> (copies: map[string]bool) {
	Osu :: struct {
		file: ^Beatmap_File,
		dir:  string,
		sum:  [16]u8,
	}
	list: [dynamic]Osu
	for &f in files {
		if !strings.has_suffix(f.key, ".osu") {
			continue
		}
		data, err := os.read_entire_file(f.full, context.allocator)
		if err != nil {
			continue // unreadable: the normal pass reports it
		}
		o := Osu{file = &f, dir = parent_rel(f.key)}
		ctx: md5.Context
		md5.init(&ctx)
		md5.update(&ctx, data)
		md5.final(&ctx, o.sum[:])
		append(&list, o)
	}
	keeper := make(map[string]int) // dir + md5 -> index into list
	for &o, i in list {
		group := strings.concatenate({o.dir, "|", string(o.sum[:])})
		best, seen := keeper[group]
		if !seen {
			keeper[group] = i
			continue
		}
		if preferred(o.file.rel, list[best].file.rel) {
			copies[list[best].file.key] = true
			keeper[group] = i
		} else {
			copies[o.file.key] = true
		}
	}
	return

	preferred :: proc(a, b: string) -> bool {
		ua, ub := strings.count(os.base(a), "_"), strings.count(os.base(b), "_")
		if ua != ub {
			return ua < ub
		}
		if len(a) != len(b) {
			return len(a) < len(b)
		}
		return a < b
	}
}
