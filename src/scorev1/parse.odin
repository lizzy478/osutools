// Maximum score of a beatmap under osu!stable's scoring (score v1).
//
// A reimplementation of osu!lazer's legacy score simulators
// (OsuLegacyScoreSimulator, CatchLegacyScoreSimulator,
// TaikoLegacyScoreSimulator, ppy/osu, MIT licence), which match what stable
// gives a perfect play. Only what the score needs is read from the .osu file:
// difficulty, timing, breaks and hit objects; slider shapes only for their
// length, and only when the file does not state it.
package scorev1

import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

import osuclean "../osuclean"

Mode :: osuclean.Game_Mode

Object_Kind :: enum u8 {
	Circle,
	Slider,
	Spinner,
	Hold, // mania
}

Hit_Object :: struct {
	kind:     Object_Kind,
	time:     f64,
	end_time: f64,  // spinners
	spans:    int,  // sliders: 1 + repeats
	distance: f64,  // sliders: path length the game uses
	expected: f64,  // sliders: length written in the file, 0 = none
	finish:   bool, // finish hitsound: a big note in taiko
	// sliders: finish hitsound per node (head, repeats, tail) from the edge
	// sounds; nil = every node has the slider's own sound (taiko converts)
	node_finish: []bool,
}

Timing_Point :: struct {
	time, beat_length: f64,
}

Difficulty_Point :: struct {
	time:  f64,
	sv:    f64,  // slider velocity multiplier, 0.1 .. 10
	ticks: bool, // false when the line's beat length is NaN (no slider ticks)
}

Effect_Point :: struct {
	time: f64,
	kiai: bool,
}

Beatmap :: struct {
	version:           int,
	mode:              Mode,
	hp, cs, od:        f32,
	slider_multiplier: f64,
	tick_rate:         f64,
	timing:            [dynamic]Timing_Point,
	difficulty:        [dynamic]Difficulty_Point,
	effects:           [dynamic]Effect_Point,
	breaks:            [dynamic][2]f64,
	objects:           [dynamic]Hit_Object,
}

load :: proc(path: string, allocator := context.allocator) -> (bm: Beatmap, ok: bool) {
	data, err := os.read_entire_file(path, allocator)
	if err != nil {
		return
	}
	return parse(string(data), allocator)
}

// Everything is allocated with `allocator`; meant for an arena or the temp
// allocator. False when the text is no beatmap with hit objects.
parse :: proc(source: string, allocator := context.allocator) -> (bm: Beatmap, ok: bool) {
	context.allocator = allocator
	bm = Beatmap {
		version           = 14,
		hp                = 5,
		cs                = 5,
		od                = 5,
		slider_multiplier = 1.4,
		tick_rate         = 1,
	}
	text := strings.trim_prefix(source, "\xEF\xBB\xBF")
	section := ""
	first := true
	offset := 0.0
	cp: Pending

	for raw in strings.split_lines_iterator(&text) {
		line := strings.trim_space(raw)
		if first {
			first = false
			if v, found := strings.substring_from(line, len("osu file format v")); found && strings.has_prefix(line, "osu file format v") {
				if n, n_ok := strconv.parse_int(v); n_ok {
					bm.version = n
				}
			}
			// stable shifted very old maps by 24 ms
			offset = bm.version < 5 ? 24 : 0
			continue
		}
		if len(line) == 0 || strings.has_prefix(line, "//") {
			continue
		}
		if line[0] == '[' {
			section = line
			continue
		}
		switch section {
		case "[General]":
			if key, value, found := split_key_value(line); found && key == "Mode" {
				if n, n_ok := strconv.parse_int(value); n_ok && n >= 0 && n <= 3 {
					bm.mode = Mode(n)
				}
			}
		case "[Difficulty]":
			key, value, found := split_key_value(line)
			if !found {
				continue
			}
			f, f_ok := strconv.parse_f64(value)
			if !f_ok {
				continue
			}
			switch key {
			case "HPDrainRate":       bm.hp = f32(f)
			case "CircleSize":        bm.cs = f32(f)
			case "OverallDifficulty": bm.od = f32(f)
			case "SliderMultiplier":  bm.slider_multiplier = clamp(f, 0.4, 3.6)
			case "SliderTickRate":    bm.tick_rate = clamp(f, 0.5, 8)
			}
		case "[Events]":
			fields := strings.split(line, ",", context.temp_allocator)
			if len(fields) >= 3 && (strings.trim_space(fields[0]) == "2" || strings.trim_space(fields[0]) == "Break") {
				s, s_ok := strconv.parse_f64(strings.trim_space(fields[1]))
				e, e_ok := strconv.parse_f64(strings.trim_space(fields[2]))
				if s_ok && e_ok {
					append(&bm.breaks, [2]f64{s + offset, e + offset})
				}
			}
		case "[TimingPoints]":
			parse_timing_point(&bm, &cp, line, offset)
		case "[HitObjects]":
			parse_hit_object(&bm, line, offset)
		}
	}
	flush(&bm, &cp)

	// files edited by hand can be out of order (stable sort keeps equal times in file order)
	slice.stable_sort_by(bm.objects[:], proc(a, b: Hit_Object) -> bool {return a.time < b.time})
	slice.stable_sort_by(bm.timing[:], proc(a, b: Timing_Point) -> bool {return a.time < b.time})
	slice.stable_sort_by(bm.difficulty[:], proc(a, b: Difficulty_Point) -> bool {return a.time < b.time})
	slice.stable_sort_by(bm.effects[:], proc(a, b: Effect_Point) -> bool {return a.time < b.time})
	return bm, len(bm.objects) > 0
}

// Control points at one time: a green line overrides what a red line at the
// same time sets (lazer's LegacyBeatmapDecoder inserts timing changes first).
@(private)
Pending :: struct {
	time:       f64,
	any:        bool,
	timing:     Maybe(Timing_Point),
	diff_red:   Maybe(Difficulty_Point),
	diff_green: Maybe(Difficulty_Point),
	fx_red:     Maybe(Effect_Point),
	fx_green:   Maybe(Effect_Point),
}

@(private)
flush :: proc(bm: ^Beatmap, p: ^Pending) {
	if !p.any {
		return
	}
	if t, ok := p.timing.?; ok {
		append(&bm.timing, t)
	}
	if d, ok := p.diff_green.?; ok {
		append(&bm.difficulty, d)
	} else if d2, ok2 := p.diff_red.?; ok2 {
		append(&bm.difficulty, d2)
	}
	if e, ok := p.fx_green.?; ok {
		append(&bm.effects, e)
	} else if e2, ok2 := p.fx_red.?; ok2 {
		append(&bm.effects, e2)
	}
	p^ = {}
}

@(private)
parse_timing_point :: proc(bm: ^Beatmap, p: ^Pending, line: string, offset: f64) {
	fields := strings.split(line, ",", context.temp_allocator)
	if len(fields) < 2 {
		return
	}
	time, t_ok := strconv.parse_f64(strings.trim_space(fields[0]))
	if !t_ok {
		return
	}
	time += offset
	beat_length, b_ok := strconv.parse_f64(strings.trim_space(fields[1]))
	if !b_ok {
		s := strings.trim_space(fields[1])
		if s != "NaN" && s != "nan" {
			return
		}
		beat_length = math.nan_f64()
	}
	// NaN compares false: speed 1
	speed := beat_length < 0 ? 100.0 / -beat_length : 1.0
	red := true
	if len(fields) >= 7 {
		f := strings.trim_space(fields[6])
		red = len(f) > 0 && f[0] == '1'
	}
	kiai := false
	if len(fields) >= 8 {
		if n, n_ok := strconv.parse_int(strings.trim_space(fields[7])); n_ok {
			kiai = n & 1 != 0
		}
	}

	if p.any && time != p.time {
		flush(bm, p)
	}
	p.any = true
	p.time = time
	diff := Difficulty_Point{time = time, sv = clamp(speed, 0.1, 10), ticks = !math.is_nan(beat_length)}
	fx := Effect_Point{time = time, kiai = kiai}
	if red {
		if math.is_nan(beat_length) {
			return // stable refuses the map; skip the line
		}
		if p.timing == nil { // the first red line at a time wins
			p.timing = Timing_Point{time, clamp(beat_length, 6, 60000)}
		}
		if p.diff_red == nil {
			p.diff_red = diff
		}
		if p.fx_red == nil {
			p.fx_red = fx
		}
	} else {
		p.diff_green = diff
		p.fx_green = fx
	}
}

@(private)
// lazer's parse limits (Parsing.cs): a hit object line with a coordinate
// beyond MAX_COORDINATE or another number beyond MAX_VALUE fails to parse, and
// the game skips the whole object. Maps that abuse huge numbers on purpose
// would otherwise make billions of ticks.
MAX_COORDINATE :: 131072.0
MAX_VALUE :: f64(max(i32))

@(private)
in_limit :: proc(v, limit: f64) -> bool {
	return !math.is_nan(v) && v >= -limit && v <= limit
}

parse_hit_object :: proc(bm: ^Beatmap, line: string, offset: f64) {
	fields := strings.split(line, ",", context.temp_allocator)
	if len(fields) < 5 {
		return
	}
	x, _ := strconv.parse_f64(strings.trim_space(fields[0]))
	y, _ := strconv.parse_f64(strings.trim_space(fields[1]))
	time, t_ok := strconv.parse_f64(strings.trim_space(fields[2]))
	type, ty_ok := strconv.parse_int(strings.trim_space(fields[3]))
	if !t_ok || !ty_ok {
		return
	}
	if !in_limit(x, MAX_COORDINATE) || !in_limit(y, MAX_COORDINATE) || !in_limit(time, MAX_VALUE) {
		return
	}
	sound, _ := strconv.parse_int(strings.trim_space(fields[4]))
	o := Hit_Object {
		time   = time + offset,
		finish = sound & 4 != 0,
	}
	switch {
	case type & 1 != 0:
		o.kind = .Circle
	case type & 2 != 0:
		if len(fields) < 7 {
			return
		}
		o.kind = .Slider
		slides, _ := strconv.parse_int(strings.trim_space(fields[6]))
		if slides > 9000 {
			return
		}
		o.spans = max(1, slides)
		if len(fields) > 7 {
			l, l_ok := strconv.parse_f64(strings.trim_space(fields[7]))
			if l_ok && !in_limit(l, MAX_VALUE) {
				return
			}
			if l_ok && l > 0 {
				o.expected = l
			}
		}
		for part in strings.split(fields[5], "|", context.temp_allocator)[1:] {
			c := strings.index_byte(part, ':')
			if c < 0 {
				continue
			}
			px, _ := strconv.parse_f64(strings.trim_space(part[:c]))
			py, _ := strconv.parse_f64(strings.trim_space(part[c + 1:]))
			if !in_limit(px, MAX_COORDINATE) || !in_limit(py, MAX_COORDINATE) {
				return
			}
		}
		o.distance = slider_distance({x, y}, fields[5], o.expected)
		// edge sounds "a|b|c": one per node, missing ones keep the slider's sound
		if len(fields) > 8 && strings.trim_space(fields[8]) != "" {
			nodes := o.spans + 1
			o.node_finish = make([]bool, nodes) // context.allocator = the beatmap's (set in parse)
			edges := strings.split(strings.trim_space(fields[8]), "|", context.temp_allocator)
			for i in 0 ..< nodes {
				s := sound
				if i < len(edges) {
					s, _ = strconv.parse_int(strings.trim_space(edges[i]))
				}
				o.node_finish[i] = s & 4 != 0
			}
		}
	case type & 8 != 0:
		o.kind = .Spinner
		end := time
		if len(fields) > 5 {
			e_ok: bool
			end, e_ok = strconv.parse_f64(strings.trim_space(fields[5]))
			if e_ok && !in_limit(end, MAX_VALUE) {
				return
			}
		}
		o.end_time = max(o.time, end + offset)
	case type & 128 != 0:
		o.kind = .Hold
	case:
		return
	}
	append(&bm.objects, o)
}

@(private)
split_key_value :: proc(line: string) -> (key, value: string, ok: bool) {
	i := strings.index_byte(line, ':')
	if i < 0 {
		return
	}
	return strings.trim_space(line[:i]), strings.trim_space(line[i + 1:]), true
}

// The slider length the game plays: the length from the file, except when it
// is missing, or when the path ends in two equal points and the file asks for
// more than the path has (stable does not extend such a path).
@(private)
slider_distance :: proc(start: [2]f64, path: string, expected: f64) -> f64 {
	parts := strings.split(path, "|", context.temp_allocator)
	if len(parts) == 0 {
		return expected
	}
	curve := strings.trim_space(parts[0])
	pts := make([dynamic][2]f64, 0, len(parts), context.temp_allocator)
	append(&pts, start)
	for s in parts[1:] {
		c := strings.index_byte(s, ':')
		if c < 0 {
			continue
		}
		px, _ := strconv.parse_f64(strings.trim_space(s[:c]))
		py, _ := strconv.parse_f64(strings.trim_space(s[c + 1:]))
		append(&pts, [2]f64{px, py})
	}
	n := len(pts)
	if expected > 0 {
		if n >= 2 && pts[n - 1] == pts[n - 2] {
			calc := path_length(curve, pts[:])
			if expected > calc {
				return calc
			}
		}
		return expected
	}
	return path_length(curve, pts[:])
}

@(private)
path_length :: proc(curve: string, pts: [][2]f64) -> f64 {
	if len(pts) < 2 {
		return 0
	}
	switch curve {
	case "L":
		return polyline(pts)
	case "P":
		if len(pts) == 3 {
			if l, ok := arc_length(pts[0], pts[1], pts[2]); ok {
				return l
			}
		}
	case "C":
		return catmull_length(pts)
	}
	// Bezier: two equal points in a row split it into segments
	total := 0.0
	seg_start := 0
	for i in 0 ..< len(pts) - 1 {
		if pts[i] == pts[i + 1] {
			total += bezier_length(pts[seg_start:i + 1])
			seg_start = i + 1 // the repeated point starts the next segment
		}
	}
	return total + bezier_length(pts[seg_start:])
}

@(private)
polyline :: proc(pts: [][2]f64) -> f64 {
	l := 0.0
	for i in 1 ..< len(pts) {
		l += distance(pts[i - 1], pts[i])
	}
	return l
}

@(private)
distance :: proc(a, b: [2]f64) -> f64 {
	d := b - a
	return math.sqrt(d.x * d.x + d.y * d.y)
}

@(private)
arc_length :: proc(a, b, c: [2]f64) -> (f64, bool) {
	sq :: proc(v: [2]f64) -> f64 {return v.x * v.x + v.y * v.y}
	a_sq := sq(b - c)
	b_sq := sq(a - c)
	c_sq := sq(a - b)
	s := a_sq * (b_sq + c_sq - a_sq)
	t := b_sq * (a_sq + c_sq - b_sq)
	u := c_sq * (a_sq + b_sq - c_sq)
	sum := s + t + u
	if abs(sum) < 1e-3 {
		return 0, false // in a line: drawn as a Bezier curve
	}
	centre := (s * a + t * b + u * c) / sum
	da := a - centre
	dc := c - centre
	r := math.sqrt(sq(da))
	theta_start := math.atan2(da.y, da.x)
	theta_end := math.atan2(dc.y, dc.x)
	for theta_end < theta_start {
		theta_end += 2 * math.PI
	}
	theta_range := theta_end - theta_start
	ortho := [2]f64{c.y - a.y, -(c.x - a.x)}
	ab := b - a
	if ortho.x * ab.x + ortho.y * ab.y < 0 {
		theta_range = 2 * math.PI - theta_range
	}
	return r * theta_range, true
}

@(private)
bezier_length :: proc(pts: [][2]f64) -> f64 {
	if len(pts) < 2 {
		return 0
	}
	if len(pts) == 2 {
		return distance(pts[0], pts[1])
	}
	STEPS :: 200
	work := make([][2]f64, len(pts), context.temp_allocator)
	prev := pts[0]
	l := 0.0
	for i in 1 ..= STEPS {
		t := f64(i) / STEPS
		copy(work, pts)
		for n := len(work) - 1; n > 0; n -= 1 {
			for k in 0 ..< n {
				work[k] = work[k] * (1 - t) + work[k + 1] * t
			}
		}
		l += distance(prev, work[0])
		prev = work[0]
	}
	return l
}

@(private)
catmull_length :: proc(pts: [][2]f64) -> f64 {
	DETAIL :: 50
	n := len(pts)
	l := 0.0
	prev := pts[0]
	for i in 0 ..< n - 1 {
		v1 := i > 0 ? pts[i - 1] : pts[i]
		v2 := pts[i]
		v3 := i < n - 1 ? pts[i + 1] : v2 * 2 - v1
		v4 := i < n - 2 ? pts[i + 2] : v3 * 2 - v2
		for c in 1 ..= DETAIL {
			t := f64(c) / DETAIL
			t2 := t * t
			t3 := t2 * t
			p := 0.5 * (2 * v2 + (-v1 + v3) * t + (2 * v1 - 5 * v2 + 4 * v3 - v4) * t2 + (-v1 + 3 * v2 - 3 * v3 + v4) * t3)
			l += distance(prev, p)
			prev = p
		}
	}
	return l
}
