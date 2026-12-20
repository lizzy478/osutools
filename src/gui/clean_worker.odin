package main

import "core:fmt"
import "core:os"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:time"

import config "../config"
import dbcheck "../dbcheck"
import grades "../grades"
import mirror "../mirror"
import osuclean "../osuclean"
import osudb "../osudb"
import unranked "../unranked"
import web "../web"

// Questions the clean job asks while it waits (drawn by draw_ask).
Ask_Kind :: enum {
	None,
	Bin_None,    // the drive has no Recycle Bin (USB stick, network drive)
	Bin_Off,     // the Recycle Bin is off for the drive
	Bin_Too_Big, // the plan is bigger than the whole bin
	Bin_Evicts,  // fits only by pushing older items out of the bin
	Bin_Unknown, // the bin's size could not be read
	Bin_Full,    // during the clean: the next step does not fit any more
}

Ask_Answer :: enum {
	Cancel, // stop (before anything happened: nothing is touched)
	Evict,  // go on, older bin items may be pushed out
	Permanent,
	Go_On,  // Bin_Unknown: continue
}

// A clean is gathered first (what to delete, nothing touched), then carried
// out. A preview keeps its plan; "Clean now" with the same settings and an
// unchanged Songs folder reuses it instead of gathering again.
// Downloaded sets osu! has not imported yet are no folders yet: the clean
// can't see them, so their videos etc. turn up after the import.
@(private = "file")
osz_note :: proc(job: ^Job) {
	if job.osz_waiting > 0 {
		add_line(job.shared, TN(.Osz_Waiting_Note, job.osz_waiting, job.osz_waiting))
	}
}

run_clean :: proc(job: ^Job) {
	s := job.shared
	key := clean_key(job)
	defer delete(key)

	plan: ^osuclean.Plan
	if !job.dry_run {
		sync.lock(&s.mutex)
		if s.plan != nil && s.plan_key == key {
			plan, s.plan = s.plan, nil // ours now
		} else if s.plan != nil { // gathered with other settings: of no use any more
			osuclean.plan_destroy(s.plan)
			free(s.plan)
			s.plan = nil
		}
		sync.unlock(&s.mutex)
		if plan != nil {
			add_line(s, T(.Plan_Reused))
		}
	}
	if plan == nil {
		plan = new(osuclean.Plan)
		if !osuclean.plan_init(plan, job.songs) || !gather_clean(job, plan) {
			osuclean.plan_destroy(plan)
			free(plan)
			return
		}
	}
	defer if plan != nil {
		osuclean.plan_destroy(plan)
		free(plan)
	}

	sync.lock(&s.mutex)
	for b in s.broken {
		delete(b)
	}
	clear(&s.broken)
	for b in plan.broken {
		append(&s.broken, strings.clone(b))
	}
	sync.unlock(&s.mutex)

	bin := osuclean.bin_info(job.songs)
	defer delete(bin.root)
	add_line(s, bin_line(job, plan, bin))

	if job.dry_run {
		osz_note(job) // a clean says it at its end
		sync.guard(&s.mutex)
		set_text(&s.summary, TF(.Summary_Preview, "", plan.files, format_bytes(plan.bytes), plan.sets, plan.dirs, len(plan.broken), ""))
		set_text(&s.current, "")
		// kept for "Clean now"
		if s.plan != nil {
			osuclean.plan_destroy(s.plan)
			free(s.plan)
		}
		s.plan, plan = plan, nil
		set_text(&s.plan_key, key)
		return
	}
	execute_clean(job, plan, bin)
}

@(private = "file")
execute_clean :: proc(job: ^Job, plan: ^osuclean.Plan, bin: osuclean.Bin_Info) {
	s := job.shared
	sync.lock(&s.mutex)
	set_text(&s.ask_drive, bin.root) // for questions during the clean
	s.ask_policy = bin.policy
	sync.unlock(&s.mutex)
	mode := osuclean.Bin_Mode.Permanent
	if job.recycle {
		mode = .Fit
		check, evicted := osuclean.check_bin(plan, bin)
		kind: Ask_Kind
		switch check {
		case .Fits:    kind = .None
		case .No_Bin:  kind = .Bin_None
		case .Off:     kind = .Bin_Off
		case .Too_Big: kind = .Bin_Too_Big
		case .Evicts:  kind = .Bin_Evicts
		case .Unknown: kind = .Bin_Unknown
		}
		if kind != .None {
			margin := osuclean.bin_margin(bin)
			answer := ask_user(s, kind, plan.bin_bytes, max(bin.max - bin.used - margin, 0), bin.max - margin, evicted, bin.root, false)
			switch answer {
			case .Cancel:
				add_line(s, T(.Clean_Not_Started))
				sync.guard(&s.mutex)
				set_text(&s.summary, T(.Clean_Not_Started))
				set_text(&s.current, "")
				return
			case .Permanent: mode = .Permanent
			case .Evict:     mode = .Evict
			case .Go_On:     mode = .Fit
			}
		}
	}

	// the counters now count what is really gone
	sync.atomic_store(&s.executing, true)
	sync.atomic_store(&s.total, len(plan.items))
	for c in ([]^int{&s.done, &s.files, &s.dirs, &s.sets_removed, &s.errors}) {
		sync.atomic_store(c, 0)
	}
	sync.atomic_store(&s.bytes, 0)
	sync.lock(&s.mutex)
	set_text(&s.current, T(.Status_Cleaning))
	sync.unlock(&s.mutex)

	res := osuclean.execute_plan(plan, mode, bin, bin_full, exec_note, s, &s.cancel)

	for b in plan.broken {
		add_line(s, TF(.Line_Broken, os.base(b)))
	}
	prefix := ""
	if res.cancelled {
		prefix = T(.Summary_Cancelled)
	} else if res.stopped {
		prefix = T(.Summary_Stopped)
	}
	extra := ""
	if res.changed > 0 {
		extra = TF(.Summary_Changed, res.changed)
	}
	if res.errors > 0 {
		extra = fmt.tprintf("%s%s", extra, TF(.Summary_Errors, res.errors))
	}
	summary := TF(.Summary_Cleaned, prefix, res.files, format_bytes(res.recycled + res.deleted), res.sets, res.dirs,
		format_bytes(res.recycled), format_bytes(res.deleted), extra)
	osz_note(job)
	add_line(s, summary)
	sync.guard(&s.mutex)
	set_text(&s.summary, summary)
	set_text(&s.current, "")
}

// Shows a question in the window and waits for the answer. Cancelling the
// job counts as .Cancel.
ask_user :: proc(s: ^Shared, kind: Ask_Kind, need, room, whole, evict: i64, drive: string, can_evict: bool) -> Ask_Answer {
	sync.lock(&s.mutex)
	s.ask_need, s.ask_room, s.ask_max, s.ask_evict, s.ask_can_evict = need, room, whole, evict, can_evict
	set_text(&s.ask_drive, drive)
	sync.unlock(&s.mutex)
	sync.atomic_store(&s.answer, Ask_Answer.Cancel)
	sync.atomic_store(&s.ask, kind)
	for sync.atomic_load(&s.ask) != .None {
		if sync.atomic_load(&s.cancel) {
			sync.atomic_store(&s.ask, Ask_Kind.None)
			return .Cancel
		}
		time.sleep(50 * time.Millisecond)
	}
	return sync.atomic_load(&s.answer)
}

// osuclean.Bin_Ask: the bin filled up during the clean.
@(private = "file")
bin_full :: proc(user: rawptr, need, room: i64, can_evict: bool) -> osuclean.Bin_Answer {
	s := (^Shared)(user)
	sync.lock(&s.mutex)
	drive := strings.clone(s.ask_drive, context.temp_allocator)
	sync.unlock(&s.mutex)
	switch ask_user(s, .Bin_Full, need, room, 0, 0, drive, can_evict) {
	case .Evict:            return .Evict
	case .Permanent:        return .Permanent
	case .Cancel, .Go_On:   return .Stop
	}
	return .Stop
}

@(private = "file")
exec_note :: proc(user: rawptr, n: osuclean.Exec_Note) {
	s := (^Shared)(user)
	switch n.event {
	case .File:
		sync.atomic_add(&s.files, 1)
		sync.atomic_add(&s.bytes, n.size)
	case .Set:
		sync.atomic_add(&s.files, n.files)
		sync.atomic_add(&s.bytes, n.size)
		sync.atomic_add(&s.sets_removed, 1)
		sync.lock(&s.mutex)
		set_text(&s.current, os.base(n.path))
		sync.unlock(&s.mutex)
	case .Dir:
		sync.atomic_add(&s.dirs, 1)
	case .Changed:
		add_line(s, TF(.Line_Changed, n.path))
	case .Failed:
		sync.atomic_add(&s.errors, 1)
		add_line(s, TF(.Line_Failed, n.path))
	case .Step:
		sync.atomic_add(&s.done, 1)
	}
}

// One line about the Recycle Bin of the Songs drive and this plan.
@(private = "file")
bin_line :: proc(job: ^Job, plan: ^osuclean.Plan, bin: osuclean.Bin_Info) -> string {
	if !job.recycle {
		return T(.Bin_Line_Permanent)
	}
	check, evicted := osuclean.check_bin(plan, bin)
	need := format_bytes(plan.bin_bytes)
	margin := osuclean.bin_margin(bin)
	note := bin.policy ? T(.Bin_Policy_Note) : ""
	switch check {
	case .No_Bin:  return TF(.Bin_Line_None, bin.root)
	case .Fits:    return fmt.tprintf("%s%s", TF(.Bin_Line_Fits, bin.root, need, format_bytes(bin.max - bin.used - margin), format_bytes(bin.max)), note)
	case .Evicts:  return fmt.tprintf("%s%s", TF(.Bin_Line_Evicts, bin.root, need, format_bytes(max(bin.max - bin.used - margin, 0)), format_bytes(bin.max), format_bytes(evicted)), note)
	case .Too_Big: return fmt.tprintf("%s%s", TF(.Bin_Line_Too_Big, bin.root, need, format_bytes(bin.max - margin)), note)
	case .Off:     return fmt.tprintf("%s%s", TF(.Bin_Line_Off, bin.root), note)
	case .Unknown: return TF(.Bin_Line_Unknown, bin.root)
	}
	return ""
}

// Everything a plan depends on: the settings, the Songs folder (its time
// changes when a set folder is added, removed or renamed), osu!.db and the
// grade scan. A preview's plan is reused only for the same key.
@(private = "file")
clean_key :: proc(job: ^Job) -> string {
	o := job.opts
	db_path, _ := osudb.find_database(job.songs, context.temp_allocator)
	newest_cache: i64
	exe_dir := config.data_dir(context.temp_allocator)
	if entries, ok := osuclean.list_dir(exe_dir); ok {
		for e in entries {
			if strings.has_prefix(e.name, "grades_") && strings.has_suffix(e.name, ".json") {
				newest_cache = max(newest_cache, osuclean.last_write(fmt.tprintf("%s\\%s", exe_dir, e.name)))
			}
		}
	}
	return fmt.aprintf("%s|%v|%v%v%v%v%v|%v|%v|%v|%v|%s|%v%v%v%v|%d|%d|%d",
		job.songs, o.remove_modes, o.keep_video, o.keep_storyboard, o.keep_hitsounds, o.keep_skin, o.delete_backgrounds,
		o.stars.enabled, o.stars.ranges, o.stars.skip_graded, o.grades.remove, job.username,
		job.remove_unranked, job.remove_duplicates, job.remove_outdated, job.recycle,
		osuclean.last_write(job.songs), osuclean.last_write(db_path), newest_cache)
}

// Decides what to delete: fills `plan`, lists what it finds. False when it
// could not finish (the reason is in the list).
@(private = "file")
gather_clean :: proc(job: ^Job, plan: ^osuclean.Plan) -> bool {
	s := job.shared
	job.opts.plan = plan
	defer job.opts.plan = nil
	folders, ok := osuclean.list_beatmap_folders(job.songs)
	if !ok {
		add_line(s, TF(.Cannot_Read, job.songs))
		return false
	}
	defer {
		for f in folders {
			delete(f)
		}
		delete(folders)
	}
	sync.atomic_store(&s.total, len(folders))

	// star filter: ratings come from osu!.db next to the Songs folder
	db: osudb.Database
	ratings: map[string]osuclean.Star_Ratings
	ids: map[string]int
	defer {
		job.opts.stars.ratings = nil
		job.opts.grades.ids = nil
		delete(ratings)
		delete(ids)
		osudb.destroy(&db)
	}
	doomed: unranked.Result
	defer {
		job.opts.unranked = nil
		unranked.destroy(&doomed)
	}
	uses_grades := job.opts.grades.remove != {} || (job.opts.stars.enabled && job.opts.stars.skip_graded)
	needs_db := job.opts.stars.enabled || job.remove_unranked || job.remove_duplicates
	db_path, db_found := osudb.find_database(job.songs, context.temp_allocator)
	if needs_db && !db_found {
		add_line(s, T(.Db_Missing))
		return false
	}
	// the grade filter also reads it: old .osu files have no beatmap id of their own
	if db_found && (needs_db || uses_grades) {
		sync.lock(&s.mutex)
		set_text(&s.current, T(.Db_Loading))
		sync.unlock(&s.mutex)
		err: osudb.Error
		db, err = osudb.load(db_path)
		if err != .None {
			add_line(s, TF(.Db_Error, db_path, err))
			return false
		}
		note_db_out_of_date(s, job.songs, &db) // cleaning needs osu! closed: no running note
		if uses_grades {
			ids = osudb.id_table(&db)
			job.opts.grades.ids = &ids
		}
		if job.remove_unranked {
			web.init()
			defer web.shutdown()
			doomed = unranked.find(&db, &s.cancel, unranked_progress, s)
			if doomed.cancelled {
				add_line(s, T(.Summary_Cancelled))
				return false
			}
			add_line(s, TF(.Unranked_Info, doomed.candidates, doomed.sets, doomed.confirmed))
			for k in doomed.kept {
				why: string
				switch k.why {
				case .Other_Status:  why = TF(.Why_Status, k.status)
				case .Changed:       why = T(.Why_Changed)
				case .Not_In_Set:    why = T(.Why_Not_In_Set)
				case .No_Connection: why = T(.Why_No_Connection)
				case .Not_On_Mirror: why = T(.Why_Not_On_Mirror)
				case .Http_Error:    why = TF(.Why_Http, k.status)
				case .Unreadable:    why = T(.Why_Unreadable)
				}
				id := k.beatmap_id > 0 ? fmt.tprintf("%d / %d", k.set_id, k.beatmap_id) : fmt.tprintf("%d", k.set_id)
				add_line(s, TF(.Unranked_Kept, id, why))
			}
			if doomed.offline {
				add_line(s, TF(.Unranked_Offline, doomed.asked, doomed.sets))
			}
			job.opts.unranked = &doomed.doomed
		}
		if job.opts.stars.enabled {
			job.opts.stars.convert_mode = osudb.rated_mode(&db)
			ratings = osudb.star_table(&db)
			job.opts.stars.ratings = &ratings
			add_line(s, TF(.Db_Info, len(ratings), job.opts.stars.convert_mode))
		}
	}

	// grade filter: the player's grades come from the scan in the Grades tab
	grade_arena: vmem.Arena
	held: map[int]osuclean.Grade_Groups
	defer {
		job.opts.grades.held = nil
		delete(held)
		vmem.arena_destroy(&grade_arena)
	}
	if uses_grades {
		if vmem.arena_init_growing(&grade_arena) != nil {
			return false
		}
		cache, cache_ok := grades.find_cache(config.data_dir(context.temp_allocator), job.username, vmem.arena_allocator(&grade_arena))
		if !cache_ok {
			add_line(s, T(.Grades_No_Cache))
			return false
		}
		held = grades.held_grades(&cache)
		job.opts.grades.held = &held
		if job.opts.grades.remove != {} {
			add_line(s, TF(.Grades_Info, len(held), cache.username, grade_groups_text(job.opts.grades.remove)))
		}
		if job.opts.stars.enabled && job.opts.stars.skip_graded {
			add_line(s, TF(.Stars_Skip_Info, len(held), cache.username))
		}
	}

	// duplicate sets: one copy stays, copies whose difficulties it all has go
	skip: map[string]bool
	defer delete(skip)
	if job.remove_duplicates {
		known := make(map[string]int, len(db.beatmaps))
		defer delete(known)
		for bm in db.beatmaps {
			known[bm.folder] = bm.set_id
		}
		web.init() // the mirror judges copies with different difficulties
		defer web.shutdown()
		groups, dup_cancelled := osuclean.find_duplicates(folders, &known, &s.cancel, duplicate_progress, s)
		defer {
			for &g in groups {
				delete(g.remove)
				delete(g.differ)
			}
			delete(groups)
		}
		if dup_cancelled {
			add_line(s, T(.Summary_Cancelled))
			return false
		}
		removed, differ, unreachable_in_row, unjudged := 0, 0, 0, 0
		for g in groups {
			for f in g.remove {
				r := osuclean.plan_duplicate(f, job.opts)
				if r.status == .Error {
					sync.atomic_add(&s.errors, 1)
					add_line(s, TF(.Line_Failed, f))
					continue
				}
				removed += 1
				skip[f] = true
				sync.atomic_add(&s.files, r.files_deleted)
				sync.atomic_add(&s.bytes, r.bytes_freed)
				sync.atomic_add(&s.sets_removed, 1)
				add_line(s, TF(.Line_Dup_Removed, os.base(f), format_bytes(r.bytes_freed), os.base(g.keep)))
			}
			if len(g.differ) > 0 {
				removed += judge_differing(job, g, &skip, &differ, &unreachable_in_row, &unjudged)
			}
		}
		add_line(s, TF(.Dup_Info, len(groups), removed, differ))
		if unjudged > 0 {
			add_line(s, TF(.Dup_Offline, unjudged))
		}
	}

	job.opts.remove_osu_copies = job.remove_duplicates
	osu_copies := 0
	for folder in folders {
		if sync.atomic_load(&s.cancel) {
			add_line(s, T(.Summary_Cancelled))
			sync.guard(&s.mutex)
			set_text(&s.summary, T(.Summary_Cancelled))
			set_text(&s.current, "")
			return false
		}
		if folder in skip {
			sync.atomic_add(&s.done, 1)
			continue
		}
		sync.lock(&s.mutex)
		set_text(&s.current, os.base(folder))
		sync.unlock(&s.mutex)

		r := osuclean.process_beatmap_folder(folder, job.opts, report_action, s)
		free_all(context.temp_allocator)

		sync.atomic_add(&s.files, r.files_deleted)
		sync.atomic_add(&s.bytes, r.bytes_freed)
		sync.atomic_add(&s.dirs, r.dirs_removed)
		sync.atomic_add(&s.errors, r.errors)
		osu_copies += r.osu_copies

		#partial switch r.status {
		case .Cleaned, .Removed_Set:
		case .Skipped_Audio_Missing:
			add_line(s, TF(.Line_Broken, os.base(folder)))
		case:
			add_line(s, TF(.Line_Skipped, os.base(folder), status_text(r.status)))
		}
		if r.status == .Removed_Set {
			sync.atomic_add(&s.sets_removed, 1)
		}
		sync.atomic_add(&s.done, 1)
	}
	if job.remove_duplicates {
		add_line(s, TF(.Osu_Copy_Info, osu_copies))
	}
	return true
}

@(private = "file")
report_action :: proc(user: rawptr, action: osuclean.Action, path: string, size: i64) {
	s := (^Shared)(user)
	#partial switch action {
	case .Error:
		add_line(s, TF(.Line_Failed, path))
	case .Remove_Set:
		add_line(s, TF(.Line_Removed, os.base(path), format_bytes(size)))
	case .Osu_Copy:
		add_line(s, TF(.Line_Osu_Copy, os.base(os.dir(path)), os.base(path)))
	}
}

@(private = "file")
duplicate_progress :: proc(user: rawptr, done, total: int) {
	s := (^Shared)(user)
	sync.guard(&s.mutex)
	set_text(&s.current, TF(.Dup_Status, done, total))
}

// Copies of a set with different difficulties: the mirror tells which copy is
// current. A copy that holds only older versions of what the current copy
// has goes when "outdated copies" is ticked, else it is only listed; a copy
// with anything the online set lacks always stays. Returns the copies planned
// for removal, counts the ones that stay in `differ`.
@(private = "file")
// After OFFLINE_AFTER unreachable answers in a row the mirror is not asked
// again: the remaining groups keep all copies and count in `unjudged`.
judge_differing :: proc(job: ^Job, g: osuclean.Duplicate_Group, skip: ^map[string]bool, differ, unreachable_in_row, unjudged: ^int) -> (removed: int) {
	s := job.shared
	folders := make([dynamic]string, 0, len(g.differ) + 1, context.temp_allocator)
	append(&folders, g.keep)
	append(&folders, ..g.differ[:])
	keep_all :: proc(s: ^Shared, g: osuclean.Duplicate_Group, differ: ^int) {
		for f in g.differ {
			differ^ += 1
			add_line(s, TF(.Line_Dup_Differs, os.base(f), os.base(g.keep)))
		}
	}
	if unreachable_in_row^ >= mirror.OFFLINE_AFTER {
		keep_all(s, g, differ)
		unjudged^ += 1
		return
	}
	sync.lock(&s.mutex)
	set_text(&s.current, TF(.Dup_Asking, g.set_id))
	sync.unlock(&s.mutex)
	verdicts, state := dbcheck.judge_copies(g.set_id, folders[:])
	unreachable_in_row^ = state == .No_Connection ? unreachable_in_row^ + 1 : 0
	if state == .No_Connection {
		unjudged^ += 1
	}
	if state != .Ok {
		keep_all(s, g, differ)
		add_line(s, TF(.Line_Dup_No_Verdict, g.set_id, copies_state_text(state)))
		return
	}
	cur := dbcheck.current_copy(verdicts)
	if cur < 0 {
		keep_all(s, g, differ)
		add_line(s, TF(.Line_Dup_No_Current, g.set_id))
		return
	}
	current := os.base(folders[cur])
	for v, i in verdicts {
		if i == cur || v.folder in skip {
			continue
		}
		f := os.base(v.folder)
		switch {
		case !dbcheck.replaceable_by(v, verdicts[cur]):
			differ^ += 1
			add_line(s, TF(.Line_Dup_Gone_Online, f, current))
		case !job.remove_outdated:
			differ^ += 1
			add_line(s, TF(.Line_Dup_Outdated_Kept, f, current))
		case:
			r := osuclean.plan_duplicate(v.folder, job.opts)
			if r.status == .Error {
				sync.atomic_add(&s.errors, 1)
				add_line(s, TF(.Line_Failed, f))
				continue
			}
			removed += 1
			skip[v.folder] = true
			sync.atomic_add(&s.files, r.files_deleted)
			sync.atomic_add(&s.bytes, r.bytes_freed)
			sync.atomic_add(&s.sets_removed, 1)
			add_line(s, TF(.Line_Dup_Outdated_Removed, f, format_bytes(r.bytes_freed), current))
		}
	}
	return
}

@(private = "file")
copies_state_text :: proc(state: dbcheck.Copies_State) -> string {
	switch state {
	case .Ok:            return ""
	case .Not_On_Mirror: return T(.Dup_Why_Not_On_Mirror)
	case .No_Connection: return T(.Dup_Why_No_Connection)
	case .Http_Error, .Unreadable: return T(.Dup_Why_Error)
	}
	return ""
}
