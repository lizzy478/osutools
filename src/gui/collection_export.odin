package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"

import collectiondb "../collectiondb"
import config "../config"
import grades "../grades"
import osuclean "../osuclean"
import osudb "../osudb"
import safefile "../safefile"

// A list from the Grades tab as an osu! collection (beatmap ids; the MD5
// hashes osu! wants come from osu!.db when it is saved).
Export :: struct {
	name: string,
	ids:  [dynamic]int,
	md5s: [dynamic]string, // maps given by MD5 (also unsubmitted ones, without an id)
}

// Collections of this kind that osutools wrote before are removed first,
// so a fresh export replaces the old one (e.g. "OT: stable ").
SPLIT_PREFIX :: collectiondb.PREFIX + "stable "

// Short grade names for collection names (osu! allows 25 characters).
rank_short :: proc(r: grades.Rank) -> string {
	names := [grades.Rank]string{.XH = "SSH", .X = "SS", .SH = "SH", .S = "S", .A = "A", .B = "B", .C = "C", .D = "D"}
	return names[r]
}

// "OT: stable S / web A"
split_name :: proc(stable, web: grades.Rank) -> string {
	return fmt.tprintf("%sstable %s / web %s", collectiondb.PREFIX, rank_short(stable), rank_short(web))
}

// "OT: SS S A"
graded_name :: proc(wanted: grades.Ranks) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, collectiondb.PREFIX)
	first := true
	for r in grades.Rank {
		if r in wanted {
			if !first {
				strings.write_byte(&b, ' ')
			}
			strings.write_string(&b, rank_short(r))
			first = false
		}
	}
	return strings.to_string(b)
}

// Adds a beatmap to the export of that name (caller holds no lock).
export_add :: proc(s: ^Shared, name: string, id: int) {
	context.allocator = runtime.heap_allocator()
	sync.guard(&s.mutex)
	for &e in s.exports {
		if e.name == name {
			append(&e.ids, id)
			return
		}
	}
	e := Export{name = strings.clone(name)}
	append(&e.ids, id)
	append(&s.exports, e)
}

// Adds a beatmap by MD5 to the export of that name (caller holds no lock).
export_add_md5 :: proc(s: ^Shared, name: string, md5: string) {
	context.allocator = runtime.heap_allocator()
	sync.guard(&s.mutex)
	for &e in s.exports {
		if e.name == name {
			append(&e.md5s, strings.clone(md5))
			return
		}
	}
	e := Export{name = strings.clone(name)}
	append(&e.md5s, strings.clone(md5))
	append(&s.exports, e)
}

// Names the export of a list even when the list stays empty: saving it then
// removes the older collection of that name (caller holds no lock).
export_name :: proc(s: ^Shared, name: string) {
	context.allocator = runtime.heap_allocator()
	sync.guard(&s.mutex)
	for e in s.exports {
		if e.name == name {
			return
		}
	}
	append(&s.exports, Export{name = strings.clone(name)})
}

// Frees the stored exports (caller holds the mutex).
clear_exports :: proc(s: ^Shared) {
	for e in s.exports {
		delete(e.name)
		delete(e.ids)
		for m in e.md5s {
			delete(m)
		}
		delete(e.md5s)
	}
	clear(&s.exports)
	delete(s.export_prefix)
	s.export_prefix = ""
}

start_collection_export :: proc(app: ^App) {
	if app.install_kind != .Stable {
		set_message(app, T(.Col_No_Install))
		return
	}
	root := app.install_root
	if osuclean.osu_stable_running(root) {
		app.info_box = .Osu_Running_Collection
		return
	}
	tab := app.job_tab // the list belongs to the tab that filled it
	app.job_kind = .Collection_Export
	app.job_tab = tab
	app.noted_lines = 0
	app.list_scroll, app.list_active = 0, -1
	set_message(app, "")
	start_job({kind = .Collection_Export, shared = &app.shared, songs = songs_path(app), root = strings.clone(root)})
}

@(private = "file")
Verify_Data :: struct {
	want: ^collectiondb.DB,
}

run_collection_export :: proc(job: ^Job) {
	s := job.shared

	// what to write: a copy, the list in Shared may change meanwhile
	sync.lock(&s.mutex)
	exports := make([]Export, len(s.exports))
	for e, i in s.exports {
		exports[i] = {name = strings.clone(e.name), ids = slice.clone_to_dynamic(e.ids[:])}
		for m in e.md5s {
			append(&exports[i].md5s, strings.clone(m))
		}
	}
	prefix := strings.clone(s.export_prefix)
	sync.unlock(&s.mutex)
	defer {
		for e in exports {
			delete(e.name)
			delete(e.ids)
			for m in e.md5s {
				delete(m)
			}
			delete(e.md5s)
		}
		delete(exports)
		delete(prefix)
	}
	if len(exports) == 0 && prefix == "" {
		col_finish(s, T(.Col_Nothing))
		return
	}

	// beatmap id -> MD5 from osu!.db (only maps in Songs can go into a collection)
	col_status(s, T(.Db_Loading))
	db_path, found := osudb.find_database(job.songs)
	defer delete(db_path)
	if !found {
		col_finish(s, T(.Col_No_Db))
		return
	}
	db, derr := osudb.load(db_path)
	defer osudb.destroy(&db)
	if derr != .None {
		col_finish(s, TF(.Col_Db_Error, db_path, derr))
		return
	}
	md5_of := make(map[int][dynamic]string, len(db.beatmaps))
	defer {
		for _, l in md5_of {
			delete(l)
		}
		delete(md5_of)
	}
	for bm in db.beatmaps {
		if bm.beatmap_id > 0 && bm.md5 != "" {
			l := md5_of[bm.beatmap_id] or_else make([dynamic]string)
			append(&l, bm.md5) // a map in two places can have two versions: both go in
			md5_of[bm.beatmap_id] = l
		}
	}

	// the current collection.db (a new one if there is none yet)
	col_path := fmt.aprintf("%s\\collection.db", os.dir(db_path))
	defer delete(col_path)
	before := safefile.stamp(col_path)
	cols: collectiondb.DB
	defer collectiondb.destroy(&cols)
	if before.exists {
		if e := collectiondb.load(col_path, &cols); e != .None {
			col_finish(s, TF(.Col_Read_Error, col_path, e))
			return
		}
	} else {
		collectiondb.init(&cols, db.version)
	}
	kept := len(cols.collections)
	removed := 0
	if prefix != "" {
		removed = collectiondb.remove_prefixed(&cols, prefix)
		kept -= removed
	}

	not_local, total, saved, emptied := 0, 0, 0, 0
	for e in exports {
		md5s := make([dynamic]string, context.temp_allocator)
		missing := 0
		for id in e.ids {
			l, ok := md5_of[id]
			if !ok {
				missing += 1
				continue
			}
			append(&md5s, ..l[:])
		}
		append(&md5s, ..e.md5s[:])
		not_local += missing
		if len(md5s) == 0 {
			// an empty list: its older collection would only hold stale maps
			gone := collectiondb.remove(&cols, e.name)
			if gone {
				emptied += 1
				kept -= 1
			}
			switch {
			case missing > 0: add_line(s, TF(.Col_Line_Empty, e.name, missing))
			case gone:        add_line(s, TF(.Col_Line_Removed, e.name))
			case:             add_line(s, TF(.Col_Line_None, e.name))
			}
			continue
		}
		if collectiondb.find(&cols, e.name) >= 0 {
			kept -= 1 // replaced, not kept as it was
		}
		collectiondb.put(&cols, e.name, md5s[:])
		saved += 1
		total += len(md5s)
		add_line(s, missing > 0 ? TF(.Col_Line_Missing, e.name, len(md5s), missing) : TF(.Col_Line, e.name, len(md5s)))
	}

	if saved == 0 && emptied == 0 && removed == 0 {
		col_finish(s, T(.Col_No_Change)) // nothing to write
		return
	}
	data := collectiondb.encode(&cols)
	defer delete(data)
	data_dir := config.data_dir()
	defer delete(data_dir)
	backup_dir := fmt.tprintf("%s\\backups", data_dir)
	verify :: proc(back: []byte, user: rawptr) -> bool {
		want := (^collectiondb.DB)(user)
		got: collectiondb.DB
		defer collectiondb.destroy(&got)
		return collectiondb.parse(back, &got) == .None && collectiondb.equal(&got, want)
	}
	col_status(s, T(.Col_Saving))
	backup, err := safefile.replace(col_path, data, before, data_dir, backup_dir, job.root, verify, &cols)
	defer delete(backup)
	if err != .None {
		msg := safe_error_text(err, "collection.db")
		add_line(s, "")
		add_line(s, msg)
		if backup != "" {
			add_line(s, TF(.Col_Backup, backup))
		}
		col_finish(s, msg)
		return
	}
	add_line(s, "")
	if removed > 0 {
		add_line(s, TF(.Col_Removed_Old, removed))
	}
	add_line(s, TF(.Col_Kept, kept))
	if backup != "" {
		add_line(s, TF(.Col_Backup, backup))
	}
	if not_local > 0 {
		add_line(s, TF(.Col_Not_Local_Note, not_local))
	}
	if saved == 0 {
		col_finish(s, TN(.Col_Done_Removed, removed + emptied, removed + emptied))
	} else {
		col_finish(s, TN(.Col_Done, saved, saved, total))
	}
}

@(private = "file")
col_status :: proc(s: ^Shared, text: string) {
	sync.guard(&s.mutex)
	set_text(&s.current, text)
}

@(private = "file")
col_finish :: proc(s: ^Shared, summary: string) {
	sync.guard(&s.mutex)
	set_text(&s.summary, summary)
	set_text(&s.current, "")
}

// What went wrong while replacing one of osu!'s files (safefile.replace).
safe_error_text :: proc(err: safefile.Error, name: string) -> string {
	texts := [safefile.Error]Text{
		.None              = .Col_Saved,
		.Osu_Running       = .Col_E_Running,
		.Changed_Meanwhile = .Col_E_Changed,
		.Write_Failed      = .Col_E_Write,
		.Verify_Failed     = .Col_E_Verify,
		.Backup_Failed     = .Col_E_Backup,
		.Replace_Failed    = .Col_E_Replace,
	}
	if err == .None {
		return T(.Col_Saved)
	}
	return TF(texts[err], name)
}
