package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"

import mirror "../mirror"
import dbcheck "../dbcheck"
import grades "../grades"
import osuclean "../osuclean"

Job_Kind :: enum {
	Clean,
	Redownload,
	Grades_Scan,     // refresh played list + look up scores, then list missing sets
	Grades_Select,   // list missing sets from the cache only
	Grades_Download, // download the listed missing sets
	Grades_Split,    // list maps where osu!stable shows another grade than the website counts (cache only)
	Grades_List,     // list the maps with chosen grades (cache only)
	Grades_Only_Mods, // list the maps passed only with EZ / HT / NF (cache only)
	Grades_No_FC,    // list the maps without a full combo (cache only)
	Grades_FC_No_SS, // list the maps with a full combo but no SS (cache only)
	Grades_History,  // list the stored profile counter checks (cache only)
	Db_Check,        // compare osu!.db with the Songs folder (read-only)
	Db_Online,       // ask the mirror whether the candidate sets hold old versions (read-only)
	Db_Online_All,   // ask the mirror about every set, resumable (read-only)
	Collection_Export, // write the Grades tab's list into osu!'s collection.db
	Db_Grades,       // compare the grades osu! shows (osu!.db) with the scan (read-only)
	Db_Played,       // played / unplayed by grade: check, or write osu!.db (dry_run = false)
	Mirror_Search,   // search the mirror, list the sets not in Songs (download tab)
	Score_Farm,      // maps with the highest possible score v1 score (reads .osu files, cached)
	Import_Check,    // someone else's collection.db: find the sets missing from Songs (asks the mirror)
	Import_Save,     // take its collections over into osu!'s collection.db (the maps that are there)
}

// State shared between the UI thread and the worker. Counters are atomics;
// the slices and strings are guarded by `mutex`.
Shared :: struct {
	mutex:        sync.Mutex,
	worker:       ^thread.Thread, // UI thread only
	running:      bool, // atomic
	cancel:       bool, // atomic
	executing:    bool, // atomic, clean: the plan is being carried out (not gathered)

	// the worker waits for the user's answer (see ask_user)
	ask:          Ask_Kind,   // atomic, .None = no question open
	answer:       Ask_Answer, // atomic, set by the UI before it clears `ask`
	ask_need:     i64,        // guarded by mutex
	ask_room:     i64,
	ask_max:      i64,
	ask_evict:    i64,
	ask_drive:    string,
	ask_can_evict: bool,
	ask_policy:   bool, // an administrator's group policy sets the bin

	// progress of the current job
	total:        int, // atomic, folders (clean) or sets (redownload)
	done:         int, // atomic
	files:        int, // atomic
	bytes:        i64, // atomic
	dirs:         int, // atomic
	sets_removed: int, // atomic
	errors:       int, // atomic
	dl_now:       i64, // atomic, bytes of the running download
	dl_total:     i64, // atomic

	// guarded by mutex, heap allocated
	current:      string,
	lines:        [dynamic]cstring, // results list shown in the UI
	line_maps:    map[int]int,      // line -> beatmap id, for lines that show one map (click: its scores)
	broken:       [dynamic]string,  // folders with a missing audio file
	missing:      [dynamic]int,     // set ids found by the last grade scan/select or mirror search
	missing_kind: Job_Kind,         // the job that filled `missing`
	missing_bytes: i64,             // atomic, Mirror_Search: size of the missing sets at the mirror
	missing_video: int,             // atomic, Mirror_Search: missing sets with a video
	summary:      string,
	plan:         ^osuclean.Plan,   // the last preview's plan, kept for "Clean now"
	plan_key:     string,           // what it was gathered with (clean_key)
	db_cands:     [dynamic]dbcheck.Candidate, // sets the last osu!.db check found worth asking the mirror about
	outdated:     [dynamic]int,     // sets the last online check found outdated
	played_n:     int, // atomic, changes the last played check found
	exports:      [dynamic]Export,  // the Grades tab's last list as collections
	export_prefix: string,          // osutools' older collections of that kind, replaced on export
	imp_set_of:   map[string]int,   // MD5 -> set, from the mirror (collection import), kept for taking over
}

Job :: struct {
	kind:     Job_Kind,
	shared:   ^Shared,
	songs:    string,
	opts:     osuclean.Options,
	dry_run:  bool, // Clean: preview only, keep the plan
	no_video: bool,
	broken:   []string, // for Redownload

	// grade jobs
	username: string, // owned by the job
	filter:   grades.Mode_Filter,
	wanted:   grades.Ranks,
	stable:   bool, // grades: the grade osu!stable shows counts too
	less_mods: Less_Mods, // Grades_Only_Mods: the mods that make a map easier
	less_mods_all: bool,  // Grades_Only_Mods: every score with all of them
	set_ids:  []int, // for Grades_Download, owned by the job
	limit:    int,   // max lookups (testing)

	recycle:         bool, // Clean: to the Recycle Bin (else permanently)
	db_contents:     bool, // Db_Check: read every .osu file
	recheck:         bool, // Db_Online_All: ask about sets the cache has an answer for too
	remove_unranked: bool, // Clean: confirm pending sets at the mirror, then delete them
	remove_duplicates: bool, // Clean: delete copies of sets that are in more than one folder
	remove_outdated: bool, // Clean: also copies the mirror shows to be older versions of another copy
	full_scan:       bool, // Grades_Scan: check every played beatmap again
	updating:        bool, // Grades_Download from the Database tab: replaces outdated sets
	refill:          bool,
	mark_played:     bool, // Db_Played
	mark_unplayed:   bool,
	mark_dates:      bool, // Db_Played: graded maps without a date get the newest score's
	query:           string,   // Mirror_Search: search text, owned by the job
	statuses:        []string, // Mirror_Search: status filter (static strings, the slice is owned)
	modes:           []string, // Mirror_Search: mode filter, empty = every mode
	farm:            Farm_Options, // Score_Farm
	osz_waiting:     int,        // Clean: downloaded sets waiting in Songs as .osz (not imported yet)
	imp_md5s:        []string,   // Import_Check: the MD5s of the ticked collections (map backup: of maps without a set id), owned
	imp_backup:      bool,       // Import_Check: a map backup, its sets in set_ids
	imp_names:       []string,   // Import_Save: collection names, owned
	imp_lists:       [][]string, // Import_Save: their MD5s, owned
	root:            string, // Collection_Export: the osu! folder, owned by the job // Grades_*: sets that lack graded difficulties count as missing; the old folder is recycled after the download
}

start_job :: proc(job: Job) {
	s := job.shared
	sync.atomic_store(&s.running, true)
	sync.atomic_store(&s.cancel, false)
	for name in ([]^int{&s.total, &s.done, &s.files, &s.dirs, &s.sets_removed, &s.errors}) {
		sync.atomic_store(name, 0)
	}
	sync.atomic_store(&s.bytes, 0)
	sync.atomic_store(&s.dl_now, 0)
	sync.atomic_store(&s.dl_total, 0)

	sync.guard(&s.mutex)
	for l in s.lines {
		delete(l)
	}
	clear(&s.lines)
	clear(&s.line_maps)
	if job.kind == .Clean {
		for b in s.broken {
			delete(b)
		}
		clear(&s.broken)
	}
	sync.atomic_store(&s.executing, false)
	sync.atomic_store(&s.ask, Ask_Kind.None)
	if job.kind == .Grades_Scan || job.kind == .Grades_Select || job.kind == .Mirror_Search || job.kind == .Import_Check {
		clear(&s.missing)
		s.missing_kind = job.kind
		sync.atomic_store(&s.missing_bytes, 0)
		sync.atomic_store(&s.missing_video, 0)
	}
	if job.kind == .Db_Check {
		clear_cands(s)
	}
	#partial switch job.kind {
	case .Grades_Scan, .Grades_Select, .Grades_Split, .Grades_List, .Grades_Only_Mods, .Grades_No_FC, .Grades_FC_No_SS, .Grades_History, .Db_Grades, .Db_Check, .Db_Online, .Db_Online_All, .Score_Farm:
		clear_exports(s)
	}
	if job.kind == .Db_Check || job.kind == .Db_Online || job.kind == .Db_Online_All {
		clear(&s.outdated)
	}
	set_text(&s.summary, "")
	log_job(job)

	job_ptr := new_clone(job)
	// songs_path() hands out a string it frees on its next call: the job keeps its own
	job_ptr.songs = strings.clone(job.songs)
	t := thread.create(worker_proc)
	t.data = job_ptr
	t.init_context = context
	s.worker = t
	thread.start(t)
}

// Joins a finished (or, on exit, cancelled) worker thread. UI thread only.
join_worker :: proc(s: ^Shared) {
	if s.worker != nil {
		thread.join(s.worker)
		thread.destroy(s.worker)
		s.worker = nil
	}
}

unranked_progress :: proc(user: rawptr, done, total, set_id: int) {
	s := (^Shared)(user)
	sync.lock(&s.mutex)
	set_text(&s.current, TF(.Unranked_Checking, set_id, done + 1, total))
	sync.unlock(&s.mutex)
}

@(private = "file")
worker_proc :: proc(t: ^thread.Thread) {
	job := (^Job)(t.data)
	shared := job.shared
	defer {
		if job.kind == .Redownload {
			delete(job.broken)
		}
		delete(job.username)
		delete(job.songs)
		delete(job.root)
		delete(job.set_ids)
		delete(job.query)
		delete(job.statuses)
		delete(job.modes)
		for m in job.imp_md5s {
			delete(m)
		}
		delete(job.imp_md5s)
		for n, i in job.imp_names {
			delete(n)
			for m in job.imp_lists[i] {
				delete(m)
			}
			delete(job.imp_lists[i])
		}
		delete(job.imp_names)
		delete(job.imp_lists)
		free(job)
		sync.mutex_lock(&shared.mutex)
		summary := strings.clone(shared.summary, context.temp_allocator)
		sync.mutex_unlock(&shared.mutex)
		if summary != "" {
			log_line(fmt.tprintf("--- %s", summary))
		}
		free_all(context.temp_allocator)
		sync.atomic_store(&shared.running, false)
	}
	switch job.kind {
	case .Clean:      run_clean(job)
	case .Redownload: run_redownload(job)
	case .Grades_Scan, .Grades_Select:
		run_grades(job)
	case .Grades_Download:
		run_grades_download(job)
	case .Grades_Split:
		run_splits(job)
	case .Grades_List:
		run_graded(job)
	case .Grades_Only_Mods, .Grades_No_FC, .Grades_FC_No_SS:
		run_score_list(job)
	case .Grades_History:
		run_history(job)
	case .Db_Check:
		run_db_check(job)
	case .Db_Online:
		run_db_online(job)
	case .Db_Online_All:
		run_db_online_all(job)
	case .Collection_Export:
		run_collection_export(job)
	case .Db_Grades:
		run_db_grades(job)
	case .Db_Played:
		run_db_played(job)
	case .Mirror_Search:
		run_mirror_search(job)
	case .Score_Farm:
		run_farm(job)
	case .Import_Check:
		run_import_check(job)
	case .Import_Save:
		run_import_save(job)
	}
}

@(private = "file")
run_redownload :: proc(job: ^Job) {
	s := job.shared
	mirror.init()
	defer mirror.shutdown()
	sync.atomic_store(&s.total, len(job.broken))

	ok_count, unreachable_in_row := 0, 0
	for folder, i in job.broken {
		if sync.atomic_load(&s.cancel) {
			break
		}
		if unreachable_in_row >= mirror.OFFLINE_AFTER {
			offline := TF(.Mirror_Offline_Stop, i, len(job.broken))
			add_line(s, "")
			add_line(s, offline)
			sync.guard(&s.mutex)
			set_text(&s.summary, offline)
			set_text(&s.current, "")
			return
		}
		defer sync.atomic_add(&s.done, 1)
		defer free_all(context.temp_allocator)

		name := os.base(folder)
		id, has_id := osuclean.set_id_from_folder(folder)
		if !has_id {
			add_line(s, TF(.Line_No_Set_Id, name))
			continue
		}
		sync.lock(&s.mutex)
		set_text(&s.current, name)
		sync.unlock(&s.mutex)
		sync.atomic_store(&s.dl_now, 0)
		sync.atomic_store(&s.dl_total, 0)

		dest := fmt.tprintf("%s\\%d.osz", job.songs, id)
		err, status := mirror.download_set(id, dest, job.no_video, progress = download_progress, user = s)
		unreachable_in_row = mirror.unreachable(err, status) ? unreachable_in_row + 1 : 0
		if err != .None {
			add_line(s, TF(.Line_Failed_Download, name, mirror_error(err, status)))
			continue
		}
		ok_count += 1
		moved := osuclean.recycle_paths({folder})
		add_line(s, TF(.Line_Downloaded, name, moved ? "" : T(.Line_Not_Moved)))
	}

	sync.guard(&s.mutex)
	set_text(&s.summary, TF(.Redownload_Done, ok_count, len(job.broken)))
	set_text(&s.current, "")
}

@(private = "file")
download_progress :: proc(user: rawptr, done, total: i64) -> bool {
	s := (^Shared)(user)
	sync.atomic_store(&s.dl_now, done)
	sync.atomic_store(&s.dl_total, total)
	return !sync.atomic_load(&s.cancel)
}

// Callbacks from the cleaner run with context.allocator = temp allocator, which
// is freed after every folder, so everything owned by Shared uses the heap.
add_line :: proc(s: ^Shared, text: string) {
	context.allocator = runtime.heap_allocator()
	log_line(text)
	sync.guard(&s.mutex)
	append(&s.lines, strings.clone_to_cstring(text, context.allocator))
}

// replaces a heap string owned by Shared (caller holds the mutex)
set_text :: proc(dst: ^string, text: string) {
	context.allocator = runtime.heap_allocator()
	delete(dst^)
	dst^ = strings.clone(text)
}

status_text :: proc(st: osuclean.Folder_Status) -> string {
	switch st {
	case .Cleaned:               return T(.Status_Cleaned)
	case .Removed_Set:           return T(.Status_Removed)
	case .Skipped_Empty:         return T(.Status_Empty)
	case .Skipped_No_Osu:        return T(.Status_No_Osu)
	case .Skipped_Unreadable:    return T(.Status_Unreadable)
	case .Skipped_Audio_Missing: return T(.Status_Audio_Missing)
	case .Error:                 return T(.Status_Error)
	}
	return "?"
}

format_bytes :: proc(n: i64) -> string {
	f := f64(n)
	switch {
	case f >= 1 << 30: return decimal(fmt.tprintf("%.2f GB", f / (1 << 30)))
	case f >= 1 << 20: return decimal(fmt.tprintf("%.2f MB", f / (1 << 20)))
	case f >= 1 << 10: return decimal(fmt.tprintf("%.1f KB", f / (1 << 10)))
	}
	return fmt.tprintf("%d B", n)
}
