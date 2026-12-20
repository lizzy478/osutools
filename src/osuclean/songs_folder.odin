package osuclean

import "core:os"
import "core:strings"

// .\Songs next to the program, else the Songs folder of the first osu!stable
// install found (see stable_installs: the running osu!, the registry, the
// default place in %LOCALAPPDATA%, drive roots), using BeatmapDirectory from
// its osu!.<user>.cfg if set.
find_songs_folder :: proc() -> (path: string, ok: bool) {
	if os.is_directory("Songs") {
		return "Songs", true
	}
	for root in stable_installs() {
		songs := songs_of_install(root, context.temp_allocator)
		if os.is_directory(songs) {
			return strings.clone(songs), true
		}
	}
	return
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
