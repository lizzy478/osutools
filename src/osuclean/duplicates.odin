package osuclean

import "base:runtime"
import "core:crypto/legacy/md5"
import "core:os"
import "core:strings"

// A beatmap set that sits in more than one folder of Songs, for example
// "1001972" (imported from 1001972.osz) next to "1001972 Artist - Title".
// osu! lists both, and the second copy only takes space.
Duplicate_Group :: struct {
	set_id: int,
	keep:   string,          // the copy that stays
	remove: [dynamic]string, // copies whose difficulties are all in `keep` (same .osu content)
	differ: [dynamic]string, // copies with difficulties `keep` lacks: kept too, only listed
}

Duplicate_Progress :: #type proc(user: rawptr, done, total: int)

@(private = "file")
Copy :: struct {
	folder: string,
	osu:    map[[16]u8]bool, // md5 of every .osu file in the folder itself
	size:   i64,
	in_db:  bool, // osu!.db lists this folder: osu! uses it right now
	named:  bool, // "<id> Artist - Title", not only the id
}

// Groups `folders` (full paths) by set id and decides per set which copy stays:
// the one with the most different difficulties, then the one osu!.db knows,
// then a named folder over a bare "<id>" one, then the larger one. Another
// copy is only marked for removal when every .osu file in it is also in the
// kept copy, so no difficulty is lost.
// `known` maps folder names from osu!.db to their set id (may be nil); it also
// gives the set id of folders whose name has none. Paths in the result point
// into `folders`.
find_duplicates :: proc(
	folders: []string,
	known: ^map[string]int,
	cancel: ^bool = nil,
	progress: Duplicate_Progress = nil,
	user: rawptr = nil,
	allocator := context.allocator,
) -> (groups: [dynamic]Duplicate_Group, cancelled: bool) {
	groups = make([dynamic]Duplicate_Group, allocator)
	by_set := make(map[int][dynamic]string, 1024, context.temp_allocator)
	for f in folders {
		id, ok := set_id_from_folder(f)
		if !ok && known != nil {
			id = known[os.base(f)] or_else 0
			ok = id > 0
		}
		if !ok {
			continue
		}
		list := by_set[id] or_else make([dynamic]string, context.temp_allocator)
		append(&list, f)
		by_set[id] = list
	}

	total := 0
	for _, list in by_set {
		if len(list) > 1 {
			total += 1
		}
	}
	done := 0
	for id, list in by_set {
		if len(list) < 2 {
			continue
		}
		if cancel != nil && cancel^ {
			return groups, true
		}
		if progress != nil {
			progress(user, done, total)
		}
		done += 1
		if g, found := compare_copies(id, list[:], known, allocator); found {
			append(&groups, g)
		}
	}
	return groups, false
}

@(private = "file")
compare_copies :: proc(id: int, list: []string, known: ^map[string]int, allocator: runtime.Allocator) -> (g: Duplicate_Group, found: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = context.temp_allocator // collect_entries allocates its paths here
	copies := make([]Copy, len(list), context.temp_allocator)
	for f, i in list {
		c := &copies[i]
		c.folder = f
		c.osu = make(map[[16]u8]bool, 16, context.temp_allocator)
		name := os.base(f)
		c.in_db = known != nil && name in known
		c.named = strings.contains_rune(name, ' ')
		files: [dynamic]Beatmap_File
		dirs: [dynamic]string
		files.allocator = context.temp_allocator
		dirs.allocator = context.temp_allocator
		if !collect_entries(f, "", &files, &dirs) {
			return // unreadable: leave this set alone
		}
		for file in files {
			c.size += file.size
			if strings.contains_any(file.rel, "\\/") || !strings.has_suffix(file.key, ".osu") {
				continue
			}
			data, err := os.read_entire_file(file.full, context.temp_allocator)
			if err != nil {
				return
			}
			sum: [16]u8
			ctx: md5.Context
			md5.init(&ctx)
			md5.update(&ctx, data)
			md5.final(&ctx, sum[:])
			c.osu[sum] = true
		}
	}

	best := 0
	for c, i in copies[1:] {
		if better(c, copies[best]) {
			best = i + 1
		}
	}
	keep := &copies[best]
	if len(keep.osu) == 0 {
		return // no difficulty anywhere: not a beatmap set, not ours to judge
	}
	g = Duplicate_Group{set_id = id, keep = keep.folder}
	g.remove.allocator = allocator
	g.differ.allocator = allocator
	for c, i in copies {
		if i == best {
			continue
		}
		subset := true
		for sum in c.osu {
			if !(sum in keep.osu) {
				subset = false
				break
			}
		}
		append(subset ? &g.remove : &g.differ, c.folder)
	}
	return g, true
}

@(private = "file")
better :: proc(a, b: Copy) -> bool {
	if len(a.osu) != len(b.osu) {
		return len(a.osu) > len(b.osu)
	}
	if a.in_db != b.in_db {
		return a.in_db
	}
	if a.named != b.named {
		return a.named
	}
	return a.size > b.size
}

// Puts one duplicate copy into opts.plan as a whole set.
plan_duplicate :: proc(folder: string, opts: Options) -> (result: Folder_Result) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = context.temp_allocator
	files: [dynamic]Beatmap_File
	dirs: [dynamic]string
	files.allocator = context.temp_allocator
	dirs.allocator = context.temp_allocator
	if !collect_entries(folder, "", &files, &dirs) {
		return {status = .Error, errors = 1}
	}
	result = remove_whole_set(folder, files[:], opts, nil, nil)
	return
}
