package osuclean

import "core:os"
import "core:strings"

// .\Songs next to the program, else the osu! install in %LOCALAPPDATA%,
// using BeatmapDirectory from its osu!.<user>.cfg if set.
find_songs_folder :: proc() -> (path: string, ok: bool) {
	if os.is_directory("Songs") {
		return "Songs", true
	}
	local := os.get_env("LOCALAPPDATA", context.allocator)
	if local == "" {
		return
	}
	osu_dir := strings.concatenate({local, "\\osu!"})
	if !os.is_directory(osu_dir) {
		return
	}

	songs := "Songs"
	if infos, err := os.read_all_directory_by_path(osu_dir, context.temp_allocator); err == nil {
		for info in infos {
			name := strings.to_lower(info.name, context.temp_allocator)
			if info.type != .Regular || !strings.has_prefix(name, "osu!.") || !strings.has_suffix(name, ".cfg") {
				continue
			}
			if dir, found := read_cfg_value(info.fullpath, "BeatmapDirectory"); found && dir != "" {
				songs = strings.clone(dir)
				break
			}
		}
	}

	if os.is_absolute_path(songs) {
		path = songs
	} else {
		path = strings.concatenate({osu_dir, "\\", songs})
	}
	return path, os.is_directory(path)
}

@(private)
read_cfg_value :: proc(cfg_path, key: string) -> (value: string, ok: bool) {
	data, err := os.read_entire_file(cfg_path, context.temp_allocator)
	if err != nil {
		return
	}
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		eq := strings.index_byte(line, '=')
		if eq < 0 {
			continue
		}
		if strings.trim_space(line[:eq]) == key {
			return strings.trim_space(line[eq + 1:]), true
		}
	}
	return
}
