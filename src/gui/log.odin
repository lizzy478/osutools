package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

import config "../config"
import osuclean "../osuclean"
import safefile "../safefile"

// Optional log (Settings -> "Write a log"): every job with its options, every
// line of its result list and its summary go into logs\osutools-<date>.log in
// osutools' data folder, one file per day, so a list can be looked at later.

@(private = "file")
log_state: struct {
	mutex: sync.Mutex,
	on:    bool,
}

log_enable :: proc(on: bool) {
	sync.guard(&log_state.mutex)
	log_state.on = on
}

logs_dir :: proc(allocator := context.temp_allocator) -> string {
	data := config.data_dir(context.temp_allocator)
	return strings.concatenate({data, "\\logs"}, allocator)
}

// One line with the time in front. Safe from any thread.
log_line :: proc(text: string) {
	sync.guard(&log_state.mutex)
	if !log_state.on {
		return
	}
	stamp := safefile.now_stamp(context.temp_allocator) // "2026-12-16 09-41-07"
	if len(stamp) < 19 {
		return
	}
	dir := logs_dir()
	os.make_directory_all(dir)
	path := fmt.tprintf("%s\\osutools-%s.log", dir, stamp[:10])
	f, err := os.open(path, {.Write, .Create, .Append})
	if err != nil {
		return // a log must never stop the work
	}
	defer os.close(f)
	clock, _ := strings.replace_all(stamp[11:], "-", ":", context.temp_allocator)
	os.write_string(f, fmt.tprintf("%s  %s\r\n", clock, text))
}

// What a job was started with: its kind and the options that shape its list.
log_job :: proc(job: Job) {
	if !log_is_on() {
		return
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "=== %v", job.kind)
	if job.username != "" {
		fmt.sbprintf(&b, "  user=%s", job.username)
	}
	#partial switch job.kind {
	case .Mirror_Search:
		fmt.sbprintf(&b, "  query=\"%s\" status=%v mode=%v", job.query, job.statuses, job.modes)
	case .Score_Farm:
		fmt.sbprintf(&b, "  %v", job.farm)
	case .Grades_Scan, .Grades_Select, .Grades_List:
		fmt.sbprintf(&b, "  modes=%v ranks=%v stable=%v full=%v", job.filter, job.wanted, job.stable, job.full_scan)
	case .Grades_Download:
		fmt.sbprintf(&b, "  sets=%d refill=%v updating=%v no_video=%v", len(job.set_ids), job.refill, job.updating, job.no_video)
	case .Clean:
		fmt.sbprintf(&b, "  preview=%v recycle=%v unranked=%v duplicates=%v outdated=%v", job.dry_run, job.recycle,
			job.remove_unranked, job.remove_duplicates, job.remove_outdated)
	case .Db_Online_All:
		fmt.sbprintf(&b, "  recheck=%v", job.recheck)
	}
	log_line(strings.to_string(b))
}

@(private = "file")
log_is_on :: proc() -> bool {
	sync.guard(&log_state.mutex)
	return log_state.on
}

// The log files osutools wrote ("osutools-YYYY-MM-DD.log" in logs\), without
// today's while logging is on: a job may be writing to it.
log_files :: proc(allocator := context.temp_allocator) -> (paths: [dynamic]string, total: i64) {
	paths = make([dynamic]string, allocator)
	dir := logs_dir()
	entries, ok := osuclean.list_dir(dir, context.temp_allocator)
	if !ok {
		return
	}
	today := ""
	if log_is_on() {
		stamp := safefile.now_stamp(context.temp_allocator)
		today = fmt.tprintf("osutools-%s.log", stamp[:10])
	}
	for e in entries {
		if e.is_dir || len(e.name) != len("osutools-2026-12-16.log") ||
		   !strings.has_prefix(e.name, "osutools-") || !strings.has_suffix(e.name, ".log") || e.name == today {
			continue
		}
		append(&paths, strings.concatenate({dir, "\\", e.name}, allocator))
		total += e.size
	}
	return
}

// Moves the log files (see log_files) to the Recycle Bin.
delete_logs :: proc() -> (n: int, ok: bool) {
	paths, _ := log_files()
	if len(paths) == 0 {
		return 0, true
	}
	return len(paths), osuclean.recycle_paths(paths[:])
}
