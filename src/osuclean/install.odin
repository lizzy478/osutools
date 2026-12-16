package osuclean

import "core:os"
import "core:strings"

Install_Kind :: enum {
	Missing,     // the folder doesn't exist
	Stable,      // Songs folder of an osu!stable installation
	Stable_Root, // the osu!stable folder itself (Songs is inside)
	Lazer,       // osu!lazer data: not supported, never touch it
	Unknown,     // exists, but no sign of osu!stable around it
}

// Works out what kind of folder `songs` is. `install` is the osu!stable
// folder for .Stable (when known) and the Songs folder for .Stable_Root.
check_install :: proc(songs: string, allocator := context.allocator) -> (kind: Install_Kind, install: string) {
	if !os.is_directory(songs) {
		return .Missing, ""
	}
	abs, err := os.get_absolute_path(songs, context.temp_allocator)
	if err != nil {
		abs = songs
	}
	abs = strings.trim_right(abs, "\\/")

	// osu!lazer keeps a realm database next to its "files" store; look in
	// the folder and two levels up (someone may pick data\files\ab)
	dir := abs
	for _ in 0 ..< 3 {
		if os.exists(join2(dir, "client.realm")) {
			return .Lazer, strings.clone(dir, allocator)
		}
		parent := parent_dir(dir)
		if parent == dir || parent == "" {
			break
		}
		dir = parent
	}

	if os.exists(join2(abs, "osu!.exe")) && os.is_directory(join2(abs, "Songs")) {
		return .Stable_Root, strings.concatenate({abs, "\\Songs"}, allocator)
	}
	parent := parent_dir(abs)
	if os.exists(join2(parent, "osu!.exe")) {
		return .Stable, strings.clone(parent, allocator)
	}

	// Songs folder moved elsewhere: BeatmapDirectory in a stable config
	if root, found := stable_root_for(abs); found {
		return .Stable, strings.clone(root, allocator)
	}
	return .Unknown, ""
}

// Install folders whose osu!.<user>.cfg points BeatmapDirectory at `songs`.
@(private = "file")
stable_root_for :: proc(songs: string) -> (root: string, ok: bool) {
	local := os.get_env("LOCALAPPDATA", context.temp_allocator)
	if local == "" {
		return
	}
	osu_dir := join2(local, "osu!")
	infos, err := os.read_all_directory_by_path(osu_dir, context.temp_allocator)
	if err != nil {
		return
	}
	for info in infos {
		name := strings.to_lower(info.name, context.temp_allocator)
		if info.type != .Regular || !strings.has_prefix(name, "osu!.") || !strings.has_suffix(name, ".cfg") {
			continue
		}
		dir, found := read_cfg_value(info.fullpath, "BeatmapDirectory")
		if !found || dir == "" {
			continue
		}
		if !os.is_absolute_path(dir) {
			dir = join2(osu_dir, dir)
		}
		if strings.equal_fold(strings.trim_right(dir, "\\/"), songs) {
			return osu_dir, true
		}
	}
	return
}

@(private = "file")
parent_dir :: proc(path: string) -> string {
	i := strings.last_index_any(path, "\\/")
	if i <= 0 {
		return path
	}
	if i == 2 && path[1] == ':' {
		return path[:3] // "D:\"
	}
	return path[:i]
}

@(private = "file")
join2 :: proc(a, b: string) -> string {
	return strings.concatenate({a, "\\", b}, context.temp_allocator)
}

LAZER_TEXT :: "This is an osu!lazer folder. osutools works with osu!stable only: lazer keeps its beatmaps in a database under hashed file names, and changing them from outside would break your lazer installation. Pick the Songs folder of an osu!stable installation instead."
