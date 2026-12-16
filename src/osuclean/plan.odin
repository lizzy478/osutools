package osuclean

import "base:runtime"
import vmem "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// A clean happens in two steps. Gathering (process_beatmap_folder,
// plan_duplicate) only decides and writes every file, empty folder and whole
// set to delete into a Plan; nothing is touched. execute_plan then works
// through exactly that list, checks each entry is still what was gathered,
// and makes sure nothing ends up deleted permanently without the user's yes.
// A preview is a gathering whose plan can be kept and executed later.

Plan_Kind :: enum u8 {
	File, // one file
	Dir,  // a folder left empty by the files before it
	Set,  // a whole beatmap folder
}

Plan_Item :: struct {
	path:  string, // full path
	size:  i64,    // file size, or the folder total of a set
	files: int,    // set: number of files in it
	kind:  Plan_Kind,
}

Plan :: struct {
	arena:     vmem.Arena, // the paths
	items:     [dynamic]Plan_Item,
	files:     int, // files to delete, those of whole sets included
	sets:      int,
	dirs:      int,
	bytes:     i64,
	bin_bytes: i64, // what the Recycle Bin counts: every file rounded up to whole clusters
	cluster:   i64,
	broken:    [dynamic]string, // folders whose audio is missing (not touched), in the arena
}

// `songs` decides the cluster size the Recycle Bin counts in.
plan_init :: proc(plan: ^Plan, songs: string) -> bool {
	plan^ = {}
	if vmem.arena_init_growing(&plan.arena) != nil {
		return false
	}
	plan.broken.allocator = vmem.arena_allocator(&plan.arena)
	// gathering runs with context.allocator = temp allocator (freed per folder)
	plan.items.allocator = runtime.heap_allocator()
	info := bin_info(songs, context.temp_allocator)
	plan.cluster = max(info.cluster, 512)
	return true
}

plan_destroy :: proc(plan: ^Plan) {
	delete(plan.items)
	vmem.arena_destroy(&plan.arena)
	plan^ = {}
}

@(private)
plan_add :: proc(plan: ^Plan, kind: Plan_Kind, path: string, size: i64, files: int = 1, bin_size: i64 = -1) {
	if plan == nil {
		return
	}
	p := strings.clone(path, vmem.arena_allocator(&plan.arena))
	append(&plan.items, Plan_Item{path = p, size = size, files = files, kind = kind})
	switch kind {
	case .File:
		plan.files += 1
		plan.bytes += size
		plan.bin_bytes += round_up(size, plan.cluster)
	case .Set:
		plan.files += files
		plan.sets += 1
		plan.bytes += size
		plan.bin_bytes += bin_size >= 0 ? bin_size : round_up(size, plan.cluster)
	case .Dir:
		plan.dirs += 1
	}
}

plan_add_broken :: proc(plan: ^Plan, folder: string) {
	if plan != nil {
		append(&plan.broken, strings.clone(folder, vmem.arena_allocator(&plan.arena)))
	}
}

@(private)
round_up :: proc(n, unit: i64) -> i64 {
	if unit <= 0 {
		return n
	}
	return (n + unit - 1) / unit * unit
}

// What the Recycle Bin of the Songs drive says about a plan.
Bin_Check :: enum {
	Fits,    // fits into the free room of the bin
	No_Bin,  // the drive has no Recycle Bin (USB stick, network drive): Windows deletes permanently
	Off,     // the bin is off for this drive: Windows deletes permanently
	Too_Big, // more than the whole bin holds: Windows would delete permanently
	Evicts,  // fits only if Windows pushes older items out of the bin
	Unknown, // the bin's settings could not be read
}

// Room kept free in the bin: Windows' own accounting is not exactly ours.
bin_margin :: proc(bin: Bin_Info) -> i64 {
	return bin.max / 100
}

check_bin :: proc(plan: ^Plan, bin: Bin_Info) -> (result: Bin_Check, evicted: i64) {
	switch {
	case !bin.known:
		return .Unknown, 0
	case bin.no_bin:
		return .No_Bin, 0
	case bin.off:
		return .Off, 0
	case plan.bin_bytes > bin.max - bin_margin(bin):
		return .Too_Big, 0
	}
	room := bin.max - bin.used - bin_margin(bin)
	if plan.bin_bytes > room {
		return .Evicts, plan.bin_bytes - room
	}
	return .Fits, 0
}

// How execute_plan deletes.
Bin_Mode :: enum {
	Fit,       // Recycle Bin, only into its free room; asks when that runs out
	Evict,     // Recycle Bin, older items may be pushed out (the user agreed)
	Permanent, // delete permanently (the user agreed, or the recycle switch is off)
}

Bin_Answer :: enum {
	Evict,     // go on, older bin items may be pushed out
	Permanent, // delete the rest permanently
	Stop,      // stop here, the rest stays
}

// Asked before an entry that does not fit: `need` bytes, `room` left.
// `can_evict` is false when not even an empty bin would hold it.
Bin_Ask :: #type proc(user: rawptr, need, room: i64, can_evict: bool) -> Bin_Answer

Exec_Event :: enum {
	File,    // a file is gone
	Set,     // a whole set is gone (files = its file count)
	Dir,     // an empty folder is gone
	Changed, // not as gathered (gone, or another size): left alone
	Failed,  // could not be deleted
	Step,    // one plan entry is done (progress)
}

Exec_Note :: struct {
	event:    Exec_Event,
	path:     string,
	size:     i64,
	files:    int,
	recycled: bool, // went to the Recycle Bin (else deleted permanently)
}

Exec_Proc :: #type proc(user: rawptr, note: Exec_Note)

Exec_Result :: struct {
	files:     int,
	sets:      int,
	dirs:      int,
	changed:   int,
	errors:    int,
	recycled:  i64, // bytes moved to the Recycle Bin
	deleted:   i64, // bytes deleted permanently
	stopped:   bool, // the user chose to stop
	cancelled: bool,
}

@(private = "file")
Exec_State :: struct {
	plan:      ^Plan,
	mode:      Bin_Mode,
	bin:       Bin_Info,
	room:      i64,
	refreshed: time.Tick,
	ask:       Bin_Ask,
	note:      Exec_Proc,
	user:      rawptr,
	result:    Exec_Result,
}

// Deletes what the plan lists, in order. Every file is checked first: one
// that is gone or has another size than when the plan was made is left
// alone. A set is only removed when its folder still holds exactly as many
// bytes. Folders are only removed when empty.
//
// With .Fit, before each step the free room in the Recycle Bin is checked
// (and read again from Windows every few seconds); when the next step does
// not fit, `ask` decides. Nothing is deleted permanently unless the mode is
// .Permanent or `ask` said so.
execute_plan :: proc(plan: ^Plan, mode: Bin_Mode, bin: Bin_Info, ask: Bin_Ask, note: Exec_Proc, user: rawptr, cancel: ^bool = nil) -> Exec_Result {
	st := Exec_State{plan = plan, mode = mode, bin = bin, ask = ask, note = note, user = user}
	// the temp allocator is freed after every step: keep a copy
	st.bin.root = strings.clone(bin.root)
	defer delete(st.bin.root)
	st.room = bin.max - bin.used - bin_margin(bin)
	st.refreshed = time.tick_now()

	batch := make([dynamic]Plan_Item, 0, 256, context.temp_allocator)
	i := 0
	for i < len(plan.items) {
		if cancel != nil && sync.atomic_load(cancel) {
			st.result.cancelled = true
			break
		}
		item := plan.items[i]
		switch item.kind {
		case .Dir:
			i += 1
			// RemoveDirectory refuses folders that are not empty
			if os.remove(item.path) == nil {
				st.result.dirs += 1
				emit(&st, {event = .Dir, path = item.path})
			}
			emit(&st, {event = .Step})

		case .Set:
			i += 1
			total, need, ok := folder_total(item.path, plan.cluster)
			if !ok || total != item.size {
				st.result.changed += 1
				emit(&st, {event = .Changed, path = item.path, size = item.size})
			} else if !remove_step(&st, {item}, need) {
				st.result.stopped = true
			}
			emit(&st, {event = .Step})

		case .File:
			// the files of one folder go in one shell call: much faster
			clear(&batch)
			need: i64
			start := i
			for i < len(plan.items) && plan.items[i].kind == .File && i - start < 256 {
				f := plan.items[i]
				i += 1
				size, found := file_size(f.path)
				if !found || size != f.size {
					st.result.changed += 1
					emit(&st, {event = .Changed, path = f.path, size = f.size})
					continue
				}
				append(&batch, f)
				need += round_up(f.size, plan.cluster)
			}
			if len(batch) > 0 && !remove_step(&st, batch[:], need) {
				st.result.stopped = true
			}
			for _ in start ..< i {
				emit(&st, {event = .Step})
			}
		}
		if st.result.stopped {
			break
		}
		free_all(context.temp_allocator)
		batch = make([dynamic]Plan_Item, 0, 256, context.temp_allocator)
	}
	return st.result
}

@(private = "file")
emit :: proc(st: ^Exec_State, n: Exec_Note) {
	if st.note != nil {
		st.note(st.user, n)
	}
}

// Removes one step (a set, or a batch of files). False when the user chose
// to stop.
@(private = "file")
remove_step :: proc(st: ^Exec_State, items: []Plan_Item, need: i64) -> bool {
	if st.mode != .Permanent && st.bin.known {
		if time.duration_seconds(time.tick_since(st.refreshed)) >= 2 {
			// someone else may have filled or emptied the bin meanwhile
			if used, ok := bin_used(st.bin.root); ok {
				st.room = st.bin.max - used - bin_margin(st.bin)
			}
			st.refreshed = time.tick_now()
		}
		whole := st.bin.max - bin_margin(st.bin)
		limit := st.mode == .Fit ? st.room : whole
		if need > limit {
			answer := st.ask != nil ? st.ask(st.user, need, max(limit, 0), need <= whole) : Bin_Answer.Stop
			switch answer {
			case .Stop:
				return false
			case .Permanent:
				st.mode = .Permanent
			case .Evict:
				if need > whole {
					return false // can't be: the ask offered no eviction
				}
				st.mode = .Evict
			}
		}
	}

	if st.mode == .Permanent {
		for it in items {
			err := it.kind == .Set ? os.remove_all(it.path) : os.remove(it.path)
			if err != nil && os.exists(it.path) {
				st.result.errors += 1
				emit(st, {event = .Failed, path = it.path, size = it.size})
				continue
			}
			done(st, it, false)
		}
		return true
	}

	paths := make([]string, len(items), context.temp_allocator)
	for it, k in items {
		paths[k] = it.path
	}
	recycle_paths(paths)
	st.room -= need
	// the shell may have moved only some of them: count what is gone
	for it in items {
		if os.exists(it.path) {
			st.result.errors += 1
			emit(st, {event = .Failed, path = it.path, size = it.size})
			continue
		}
		done(st, it, true)
	}
	return true

	done :: proc(st: ^Exec_State, it: Plan_Item, recycled: bool) {
		if recycled {
			st.result.recycled += it.size
		} else {
			st.result.deleted += it.size
		}
		if it.kind == .Set {
			st.result.sets += 1
			st.result.files += it.files
			emit(st, {event = .Set, path = it.path, size = it.size, files = it.files, recycled = recycled})
		} else {
			st.result.files += 1
			emit(st, {event = .File, path = it.path, size = it.size, files = 1, recycled = recycled})
		}
	}
}

// Total bytes of a folder, and the same rounded to clusters.
@(private)
folder_total :: proc(folder: string, cluster: i64) -> (total, rounded: i64, ok: bool) {
	context.allocator = context.temp_allocator
	list: [dynamic]Beatmap_File
	dirs: [dynamic]string
	if !collect_entries(folder, "", &list, &dirs) {
		return
	}
	for f in list {
		total += f.size
		rounded += round_up(f.size, cluster)
	}
	return total, rounded, true
}
