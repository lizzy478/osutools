package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

import osuclean "../osuclean"
import osudb "../osudb"
import safefile "../safefile"
import version "../version"

// The map backup: a list of every set in the Songs folder, so a lost Songs
// folder can be downloaded again from the mirror (Download beatmaps,
// source "Collection"). Sets are kept by their id: downloading by id brings
// the current version, also of maps that are outdated here. Maps without a
// set id (very old or never uploaded) are kept by their MD5, which the
// mirror may still know.
//
// A text file in the backups folder, "all maps <date> <time>.txt":
//   osutools map backup 1
//   date<TAB>2026-12-20 09:15
//   set<TAB><set id><TAB><artist - title>
//   md5<TAB><md5><TAB><artist - title [difficulty]>
// Lines of another kind are skipped, so later versions can add some.

MAP_BACKUP :: "all maps"
MAP_BACKUP_EXT :: ".txt"
MAP_BACKUP_KIND :: MAP_BACKUP + MAP_BACKUP_EXT // its kind in the backups list
MAP_BACKUP_HEADER :: "osutools map backup 1"

Map_Backup :: struct {
	date: string,
	sets: [dynamic]int,
	md5s: [dynamic]string, // lower case
}

map_backup_destroy :: proc(b: ^Map_Backup) {
	delete(b.date)
	delete(b.sets)
	for m in b.md5s {
		delete(m)
	}
	delete(b.md5s)
	b^ = {}
}

// Reads a map backup. ok is false for any other file.
map_backup_load :: proc(path: string) -> (b: Map_Backup, ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return
	}
	text := string(data)
	text = strings.trim_prefix(text, "\xef\xbb\xbf") // an editor may add a BOM
	if !strings.has_prefix(text, MAP_BACKUP_HEADER) {
		return
	}
	seen := make(map[int]bool, context.temp_allocator)
	seen_md5 := make(map[string]bool, context.temp_allocator)
	for line in strings.split_lines_iterator(&text) {
		parts := strings.split(strings.trim_right(line, "\r"), "\t", context.temp_allocator)
		if len(parts) < 2 {
			continue
		}
		switch parts[0] {
		case "date":
			if b.date == "" {
				b.date = strings.clone(parts[1])
			}
		case "set":
			if id, iok := strconv.parse_int(parts[1], 10); iok && id > 0 && !seen[id] {
				seen[id] = true
				append(&b.sets, id)
			}
		case "md5":
			m := strings.to_lower(parts[1], context.temp_allocator)
			if is_md5(m) && !seen_md5[m] {
				seen_md5[m] = true
				append(&b.md5s, strings.clone(m))
			}
		}
	}
	return b, true
}

// Writes the map backup of this Songs folder into the backups folder.
// The sets come from osu!.db and from the folder and .osz names in Songs.
make_map_backup :: proc(app: ^App) -> (path: string, sets, md5s: int, ok: bool) {
	songs := songs_path(app)
	if !os.is_directory(songs) {
		return
	}
	db: osudb.Database
	defer osudb.destroy(&db)
	if db_path, found := osudb.find_database(songs, context.temp_allocator); found {
		db, _ = osudb.load(db_path)
	}

	names := make(map[int]string, context.temp_allocator) // set id -> artist - title
	no_id := make(map[string]string, context.temp_allocator) // md5 -> artist - title [difficulty]
	for bm in db.beatmaps {
		id := bm.set_id
		if id <= 0 {
			id, _ = osuclean.set_id_from_folder(bm.folder) // an id in the folder name counts too
		}
		if id > 0 {
			if id not_in names {
				names[id] = fmt.tprintf("%s - %s", bm.artist, bm.title)
			}
		} else if bm.md5 != "" {
			no_id[strings.to_lower(bm.md5, context.temp_allocator)] = fmt.tprintf("%s - %s [%s]", bm.artist, bm.title, bm.version)
		}
	}
	// folders osu! does not know yet, and downloads waiting as .osz
	if entries, lok := osuclean.list_dir(songs, context.temp_allocator); lok {
		for e in entries {
			name := e.name
			if !e.is_dir {
				if !strings.has_suffix(strings.to_lower(name, context.temp_allocator), ".osz") {
					continue
				}
				name = name[:len(name) - 4]
			}
			if id, iok := osuclean.set_id_from_folder(name); iok && id > 0 && id not_in names {
				names[id] = strings.trim_space(strings.trim_left(name, "0123456789"))
			}
		}
	}
	if len(names) == 0 && len(no_id) == 0 {
		return
	}

	ids := make([dynamic]int, 0, len(names), context.temp_allocator)
	for id in names {
		append(&ids, id)
	}
	slice.sort(ids[:])
	keys := make([dynamic]string, 0, len(no_id), context.temp_allocator)
	for m in no_id {
		append(&keys, m)
	}
	slice.sort(keys[:])

	stamp := safefile.now_stamp()
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintln(&b, MAP_BACKUP_HEADER)
	fmt.sbprintfln(&b, "date\t%s %s:%s", stamp[:10], stamp[11:13], stamp[14:16])
	fmt.sbprintfln(&b, "made by\tosutools %s", version.VERSION)
	for id in ids {
		fmt.sbprintfln(&b, "set\t%d\t%s", id, one_line(names[id]))
	}
	for m in keys {
		fmt.sbprintfln(&b, "md5\t%s\t%s", m, one_line(no_id[m]))
	}

	dir := backups_dir()
	if os.make_directory_all(dir) != nil && !os.is_directory(dir) {
		return
	}
	path = fmt.tprintf("%s\\%s %s%s", dir, MAP_BACKUP, stamp, MAP_BACKUP_EXT)
	if os.write_entire_file(path, transmute([]byte)strings.to_string(b)) != nil {
		return path, 0, 0, false
	}
	return path, len(ids), len(keys), true
}

// a title as one field: no tabs or line breaks
@(private = "file")
one_line :: proc(s: string) -> string {
	out, _ := strings.replace_all(s, "\t", " ", context.temp_allocator)
	out, _ = strings.replace_all(out, "\r", " ", context.temp_allocator)
	out, _ = strings.replace_all(out, "\n", " ", context.temp_allocator)
	return out
}
