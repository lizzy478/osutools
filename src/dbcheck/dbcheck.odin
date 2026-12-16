// Read-only health check of osu!stable's osu!.db against the Songs folder.
// This package never writes: it tells what it finds and what to do about it
// (mostly: press F5 in song select). The only change osutools makes to
// osu!.db, the played / unplayed mark and play date, is in gui/played.odin.
package dbcheck

import "base:runtime"
import "core:crypto/legacy/md5"
import "core:encoding/hex"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

import osuclean "../osuclean"
import osudb "../osudb"

Kind :: enum {
	Missing_Folder, // osu!.db lists the folder, it is gone from Songs
	Missing_File,   // osu!.db lists the .osu file, it is gone from its folder
	Unknown_Folder, // a folder with .osu files osu! does not know (yet)
	Unknown_File,   // a .osu file in a known folder osu! does not know (yet)
	Md5_Changed,    // the .osu file was changed or replaced since osu! read it
	Set_Folders,    // one beatmap set in more than one folder
	Same_File,      // the same .osu file (same MD5) more than once
	Versions,       // one beatmap id with different .osu files: one is probably outdated
	No_Id,          // a difficulty of a submitted set osu! knows no beatmap id for, or whose file names another one: often an old version
}

Finding :: struct {
	kind:   Kind,
	folder: string, // folder name in Songs
	file:   string, // .osu file name, if the finding is about one
	other:  string, // the other folder / file it is compared with, if any
	id:     int,    // set or beatmap id, or a count (see the GUI texts)
	id2:    int,
	set_id: int,    // the beatmap set, where known (> 0)
}

// A set that may hold an old version of a map: worth asking the mirror
// (see check_online).
Candidate :: struct {
	set_id:  int,
	folders: []string, // its folders in Songs (osu!.db's view)
}

Report :: struct {
	arena:       vmem.Arena, // all strings
	db_path:     string,
	db_error:    osudb.Error,
	db_version:  int,
	db_maps:     int,
	db_time:     i64, // last write (FILETIME ticks)
	disk_folders: int,
	disk_files:  int, // .osu files in Songs
	files_read:  int, // .osu files whose content was checked
	findings:    [dynamic]Finding,
	counts:      [Kind]int,
	candidates:  [dynamic]Candidate, // sets with changed files, other versions or no id, sorted
	cancelled:   bool,
}

Options :: struct {
	contents: bool, // read every .osu file (MD5, beatmap id line): as slow as a clean preview
}

Progress :: #type proc(user: rawptr, done, total: int)

destroy :: proc(r: ^Report) {
	delete(r.findings)
	delete(r.candidates)
	vmem.arena_destroy(&r.arena)
	r^ = {}
}

@(private)
Entry :: struct {
	bm:    ^osudb.Beatmap,
	found: bool, // the file exists
}

@(private)
Disk_Folder :: struct {
	name:  string,
	files: [dynamic]string, // .osu files directly in the folder
}

// Compares osu!.db with the Songs folder. `progress` counts folders.
check :: proc(songs, db_path: string, opts: Options, cancel: ^bool = nil, progress: Progress = nil, user: rawptr = nil) -> (r: Report) {
	if vmem.arena_init_growing(&r.arena) != nil {
		r.db_error = .Open_Failed
		return
	}
	ra := vmem.arena_allocator(&r.arena)
	r.findings.allocator = runtime.heap_allocator()
	r.candidates.allocator = runtime.heap_allocator()
	r.db_path = strings.clone(db_path, ra)
	r.db_time = osuclean.last_write(db_path)

	// the database and every helper table live in a scratch arena
	scratch: vmem.Arena
	if vmem.arena_init_growing(&scratch) != nil {
		r.db_error = .Open_Failed
		return
	}
	defer vmem.arena_destroy(&scratch)
	context.allocator = vmem.arena_allocator(&scratch)

	db, err := osudb.load(db_path)
	r.db_error = err
	if err != .None {
		return
	}
	r.db_version = db.version
	r.db_maps = len(db.beatmaps)

	// --- osu!.db by location ---
	by_folder := make(map[string][dynamic]Entry, 1 << 15) // lowercase folder name
	for &bm in db.beatmaps {
		key := strings.to_lower(bm.folder)
		list := by_folder[key] or_else make([dynamic]Entry)
		append(&list, Entry{bm = &bm})
		by_folder[key] = list
	}

	// --- Songs on disk ---
	songs_dir, _ := strings.replace_all(songs, "/", "\\")
	top, list_ok := osuclean.list_dir(songs_dir, context.allocator)
	if !list_ok {
		r.db_error = .Open_Failed
		return
	}
	disk := make([dynamic]Disk_Folder, 0, len(top))
	for e in top {
		if e.is_dir {
			append(&disk, Disk_Folder{name = e.name})
		}
	}
	slice.sort_by(disk[:], proc(a, b: Disk_Folder) -> bool {return a.name < b.name})
	r.disk_folders = len(disk)

	for &d, i in disk {
		if cancel != nil && sync.atomic_load(cancel) {
			r.cancelled = true
			return
		}
		if progress != nil {
			progress(user, i, len(disk))
		}
		path := strings.concatenate({songs_dir, "\\", d.name})
		entries, ok := osuclean.list_dir(path, context.allocator)
		if !ok {
			continue
		}
		for e in entries {
			if !e.is_dir && strings.has_suffix(strings.to_lower(e.name), ".osu") {
				append(&d.files, e.name)
			}
		}
		r.disk_files += len(d.files)
		if len(d.files) == 0 {
			continue // osu! ignores folders without .osu files too
		}

		known, in_db := &by_folder[strings.to_lower(d.name)]
		if !in_db {
			add(&r, {kind = .Unknown_Folder, folder = d.name, id = len(d.files)})
			continue
		}
		for f in d.files {
			entry: ^Entry
			for &k in known^ {
				if strings.equal_fold(k.bm.osu_file, f) {
					entry = &k
					break
				}
			}
			if entry == nil {
				add(&r, {kind = .Unknown_File, folder = d.name, file = f})
				continue
			}
			entry.found = true
			if !opts.contents {
				continue
			}
			info, read_ok := read_osu(strings.concatenate({path, "\\", f}))
			if !read_ok {
				continue
			}
			sum, line_id, has_line := info.md5, info.id, info.has_id
			r.files_read += 1
			if !strings.equal_fold(sum, entry.bm.md5) {
				add(&r, {kind = .Md5_Changed, folder = d.name, file = f, set_id = entry.bm.set_id})
			}
			// old .osu files have no BeatmapID line, osu! then knows the id
			// anyway. A difficulty of a submitted set that osu! could not
			// match to an id, or whose file names another one, is usually an
			// old version from before the map was updated.
			if entry.bm.set_id > 0 && entry.bm.beatmap_id <= 0 && (!has_line || line_id <= 0) {
				add(&r, {kind = .No_Id, folder = d.name, file = f, id = entry.bm.beatmap_id, set_id = entry.bm.set_id})
			} else if has_line && line_id > 0 && entry.bm.beatmap_id > 0 && line_id != entry.bm.beatmap_id {
				add(&r, {kind = .No_Id, folder = d.name, file = f, id = entry.bm.beatmap_id, id2 = line_id, set_id = entry.bm.set_id})
			}
		}
		free_all(context.temp_allocator)
	}
	if progress != nil {
		progress(user, len(disk), len(disk))
	}

	// --- what osu!.db knows but Songs lacks ---
	on_disk := make(map[string]bool, len(disk))
	for d in disk {
		if len(d.files) > 0 {
			on_disk[strings.to_lower(d.name)] = true
		}
	}
	folder_keys := make([dynamic]string, 0, len(by_folder))
	for k in by_folder {
		append(&folder_keys, k)
	}
	slice.sort(folder_keys[:])
	for k in folder_keys {
		list := by_folder[k]
		if !on_disk[k] {
			add(&r, {kind = .Missing_Folder, folder = list[0].bm.folder, id = len(list)})
			continue
		}
		for e in list {
			if !e.found {
				add(&r, {kind = .Missing_File, folder = e.bm.folder, file = e.bm.osu_file})
			}
		}
	}

	// --- the same thing in more than one place (osu!.db's view) ---
	set_folders := make(map[int][dynamic]string)
	by_md5 := make(map[string][dynamic]^osudb.Beatmap)
	by_id := make(map[int][dynamic]^osudb.Beatmap)
	for &bm in db.beatmaps {
		if bm.set_id > 0 {
			l := set_folders[bm.set_id] or_else make([dynamic]string)
			if !slice.contains(l[:], bm.folder) {
				append(&l, bm.folder)
			}
			set_folders[bm.set_id] = l
		}
		if bm.md5 != "" {
			l := by_md5[bm.md5] or_else make([dynamic]^osudb.Beatmap)
			append(&l, &bm)
			by_md5[bm.md5] = l
		}
		if bm.beatmap_id > 0 {
			l := by_id[bm.beatmap_id] or_else make([dynamic]^osudb.Beatmap)
			append(&l, &bm)
			by_id[bm.beatmap_id] = l
		}
	}
	sets := sorted_keys(set_folders)
	for id in sets {
		l := set_folders[id]
		if len(l) > 1 {
			slice.sort(l[:])
			for f in l[1:] {
				add(&r, {kind = .Set_Folders, folder = l[0], other = f, id = id})
			}
		}
	}
	md5s := make([dynamic]string, 0, len(by_md5))
	for k, l in by_md5 {
		if len(l) > 1 {
			append(&md5s, k)
		}
	}
	slice.sort(md5s[:])
	for k in md5s {
		l := by_md5[k]
		for b in l[1:] {
			add(&r, {kind = .Same_File, folder = l[0].folder, file = l[0].osu_file, other = strings.concatenate({b.folder, "\\", b.osu_file}), id = l[0].beatmap_id})
		}
	}
	ids := sorted_keys(by_id)
	for id in ids {
		l := by_id[id]
		if len(l) < 2 {
			continue
		}
		for b in l[1:] {
			if b.md5 != l[0].md5 {
				add(&r, {kind = .Versions, folder = l[0].folder, file = l[0].osu_file, other = strings.concatenate({b.folder, "\\", b.osu_file}), id = id, set_id = l[0].set_id, id2 = b.set_id})
			}
		}
	}

	// --- sets worth asking the mirror about ---
	want := make(map[int]bool)
	for f in r.findings {
		#partial switch f.kind {
		case .Md5_Changed, .No_Id:
			want[f.set_id] = true
		case .Versions:
			want[f.set_id] = true
			want[f.id2] = true
		}
	}
	ra2 := vmem.arena_allocator(&r.arena)
	for id in sorted_keys(want) {
		folders, found := set_folders[id]
		if id <= 0 || !found {
			continue
		}
		c := Candidate{set_id = id, folders = make([]string, len(folders), ra2)}
		for f, i in folders {
			c.folders[i] = strings.clone(f, ra2)
		}
		append(&r.candidates, c)
	}
	return

	sorted_keys :: proc(m: map[int]$V) -> []int {
		keys := make([dynamic]int, 0, len(m))
		for k in m {
			append(&keys, k)
		}
		slice.sort(keys[:])
		return keys[:]
	}
}

// Copies the strings into the report's own arena.
@(private)
add :: proc(r: ^Report, f: Finding) {
	a := vmem.arena_allocator(&r.arena)
	g := f
	g.folder = strings.clone(f.folder, a)
	g.file = strings.clone(f.file, a)
	g.other = strings.clone(f.other, a)
	append(&r.findings, g)
	r.counts[f.kind] += 1
}

Osu_Info :: struct {
	md5:     string, // lowercase hex, as osu!.db stores it
	id:      int,    // BeatmapID line
	has_id:  bool,
	version: string, // difficulty name
	data:    []u8,   // the whole file (temp allocator)
}

// MD5 of a .osu file and its BeatmapID and Version lines (temp allocator).
@(private)
read_osu :: proc(path: string) -> (info: Osu_Info, ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return
	}
	digest: [16]u8
	ctx: md5.Context
	md5.init(&ctx)
	md5.update(&ctx, data)
	md5.final(&ctx, digest[:])
	info.md5 = string(hex.encode(digest[:], context.temp_allocator))
	info.data = data

	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if strings.has_prefix(l, "[HitObjects]") || strings.has_prefix(l, "[TimingPoints]") {
			break // the metadata comes before these
		}
		if strings.has_prefix(l, "BeatmapID:") {
			info.id, _ = strconv.parse_int(strings.trim_space(l[len("BeatmapID:"):]))
			info.has_id = true
		} else if strings.has_prefix(l, "Version:") {
			info.version = strings.trim_space(l[len("Version:"):])
		}
	}
	return info, true
}
