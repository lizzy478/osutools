package osuclean

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

Game_Mode :: enum u8 {
	Standard = 0,
	Taiko    = 1,
	Catch    = 2,
	Mania    = 3,
}

Game_Modes :: bit_set[Game_Mode]

// The parts of a .osu (or .osb) file the cleaner cares about. All paths are
// as written in the file, relative to the file's own folder.
Osu_File_Info :: struct {
	mode:              Game_Mode,
	beatmap_id:        int,              // BeatmapID from [Metadata]; 0 in old or unsubmitted maps
	audio:             string,           // AudioFilename from [General]
	background:        string,           // first background event
	videos:            [dynamic]string,  // Video events
	storyboard_files:  [dynamic]string,  // Sprite / Animation frames / storyboard Sample
	hitsound_files:    [dynamic]string,  // custom sample filenames set on hit objects
}

// Reads a .osu or .osb file. Everything is allocated with context.allocator.
parse_osu_file :: proc(path: string) -> (info: Osu_File_Info, ok: bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return
	}
	return parse_osu_text(string(data)), true
}

parse_osu_text :: proc(source: string) -> (info: Osu_File_Info) {
	text := strings.trim_prefix(source, "\xEF\xBB\xBF")
	section := ""
	variables: [dynamic][2]string // storyboard $name=value, longest names first

	for raw in strings.split_lines_iterator(&text) {
		line := strings.trim_space(raw)
		if len(line) == 0 || strings.has_prefix(line, "//") {
			continue
		}
		if line[0] == '[' {
			section = line
			continue
		}

		switch section {
		case "[General]":
			key, value, found := split_key_value(line)
			if !found {
				continue
			}
			switch key {
			case "AudioFilename":
				info.audio = value
			case "Mode":
				if n, n_ok := strconv.parse_int(value); n_ok && n >= 0 && n <= 3 {
					info.mode = Game_Mode(n)
				}
			}
		case "[Metadata]":
			if key, value, found := split_key_value(line); found && key == "BeatmapID" {
				info.beatmap_id, _ = strconv.parse_int(value)
			}
		case "[Variables]":
			if eq := strings.index_byte(line, '='); eq > 0 && line[0] == '$' {
				append(&variables, [2]string{line[:eq], line[eq + 1:]})
			}
		case "[Events]":
			ev := line
			if len(variables) > 0 && strings.index_byte(ev, '$') >= 0 {
				ev = substitute_variables(ev, variables[:])
			}
			parse_event(ev, &info)
		case "[HitObjects]":
			if f := hit_object_sample_file(line); f != "" {
				append(&info.hitsound_files, f)
			}
		}
	}
	return
}

@(private)
parse_event :: proc(line: string, info: ^Osu_File_Info) {
	// commands of storyboard objects are indented (" F,..." or "_F,...");
	// after trimming their first field is never one of the types below
	fields := split_event_fields(line)
	if len(fields) < 3 {
		return
	}
	switch fields[0] {
	case "0", "Background":
		if info.background == "" {
			info.background = fields[2]
		}
	case "1", "Video":
		append(&info.videos, fields[2])
	case "4", "Sprite":
		if len(fields) > 3 {
			append(&info.storyboard_files, fields[3])
		}
	case "5", "Sample":
		if len(fields) > 3 {
			append(&info.storyboard_files, fields[3])
		}
	case "6", "Animation":
		if len(fields) > 6 {
			// "sb/anim.png" with 3 frames -> sb/anim0.png, sb/anim1.png, sb/anim2.png
			path := fields[3]
			count, _ := strconv.parse_int(fields[6])
			count = clamp(count, 1, 10000)
			ext := os.ext(path)
			stem := path[:len(path) - len(ext)]
			for i in 0 ..< count {
				append(&info.storyboard_files, fmt.aprintf("%s%d%s", stem, i, ext))
			}
		}
	}
}

// Hit objects end in a hitSample field `normalSet:additionSet:index:volume:filename`
// (hold notes have `endTime:` in front). A non-empty filename overrides the
// normal sample lookup.
@(private)
hit_object_sample_file :: proc(line: string) -> string {
	last := line
	if i := strings.last_index_byte(line, ','); i >= 0 {
		last = line[i + 1:]
	}
	if strings.count(last, ":") < 4 {
		return ""
	}
	return strings.trim_space(last[strings.last_index_byte(last, ':') + 1:])
}

// Splits on commas, honouring double quotes (which are removed).
@(private)
split_event_fields :: proc(line: string) -> []string {
	fields: [dynamic]string
	rest := line
	for {
		rest = strings.trim_left_space(rest)
		if strings.has_prefix(rest, "\"") {
			end := strings.index_byte(rest[1:], '"')
			if end < 0 {
				append(&fields, rest[1:])
				break
			}
			append(&fields, rest[1:1 + end])
			rest = rest[2 + end:]
			comma := strings.index_byte(rest, ',')
			if comma < 0 {
				break
			}
			rest = rest[comma + 1:]
		} else {
			comma := strings.index_byte(rest, ',')
			if comma < 0 {
				append(&fields, strings.trim_space(rest))
				break
			}
			append(&fields, strings.trim_space(rest[:comma]))
			rest = rest[comma + 1:]
		}
	}
	return fields[:]
}

@(private)
substitute_variables :: proc(line: string, vars: [][2]string) -> string {
	out := line
	// longest names first so $ab is not replaced by $a
	for {
		best := -1
		for v, i in vars {
			if strings.contains(out, v[0]) && (best < 0 || len(v[0]) > len(vars[best][0])) {
				best = i
			}
		}
		if best < 0 {
			return out
		}
		out, _ = strings.replace_all(out, vars[best][0], vars[best][1])
	}
}

@(private)
split_key_value :: proc(line: string) -> (key, value: string, ok: bool) {
	i := strings.index_byte(line, ':')
	if i < 0 {
		return
	}
	return strings.trim_space(line[:i]), strings.trim_space(line[i + 1:]), true
}

// True for beatmap hitsound files like `soft-hitclap2.wav`,
// `drum-sliderslide.ogg` or `taiko-normal-hitwhistle.wav`.
is_hitsound_name :: proc(filename: string) -> bool {
	name := strings.to_lower(os.base(filename), context.temp_allocator)
	ext := os.ext(name)
	if ext != ".wav" && ext != ".ogg" && ext != ".mp3" {
		return false
	}
	name = name[:len(name) - len(ext)]
	name = strings.trim_prefix(name, "taiko-")

	dash := strings.index_byte(name, '-')
	if dash < 0 {
		return false
	}
	switch name[:dash] {
	case "normal", "soft", "drum":
	case:
		return false
	}
	name = strings.trim_right(name[dash + 1:], "0123456789")
	switch name {
	case "hitnormal", "hitclap", "hitwhistle", "hitfinish", "slidertick", "sliderslide", "sliderwhistle":
		return true
	}
	return false
}
