package scorev1

import "core:math"
import "core:slice"

// A perfect play's score, split like lazer's LegacyScoreAttributes. Mods
// multiply the combo part of each hit (stable truncates per hit).
Result :: struct {
	accuracy:  i64, // hit values without combo bonus
	combo:     i64, // combo bonus, with the mods' multiplier
	bonus:     i64, // spinner spins, bananas, drum roll / swell ticks
	max_combo: int,
	stars:     int, // stable's old difficulty value ("peppy stars"), 0 .. ~7
	objects:   int,
	drain:     int, // seconds, without breaks
}

// Mod bits as osu!stable stores them.
NF :: 1 << 0
EZ :: 1 << 1
HD :: 1 << 3
HR :: 1 << 4
DT :: 1 << 6
RX :: 1 << 7
HT :: 1 << 8
NC :: 1 << 9
FL :: 1 << 10
SO :: 1 << 12
AP :: 1 << 13

// Score multiplier of the mods under score v1 (lazer's GetLegacyScoreMultiplier).
mod_multiplier :: proc(mode: Mode, mods: u32) -> f64 {
	m := 1.0
	if mods & (RX | AP) != 0 {
		return 0
	}
	if mods & NF != 0 {m *= 0.5}
	if mods & EZ != 0 {m *= 0.5}
	if mods & HT != 0 {m *= 0.3}
	#partial switch mode {
	case .Catch:
		if mods & HD != 0 {m *= 1.06}
		if mods & HR != 0 {m *= 1.12}
		if mods & (DT | NC) != 0 {m *= 1.06}
		if mods & FL != 0 {m *= 1.12}
	case:
		if mods & HD != 0 {m *= 1.06}
		if mods & HR != 0 {m *= 1.06}
		if mods & (DT | NC) != 0 {m *= 1.12}
		if mods & FL != 0 {m *= 1.12}
		if mode == .Standard && mods & SO != 0 {m *= 0.9}
	}
	return m
}

total :: proc(r: Result) -> i64 {
	return r.accuracy + r.combo + r.bonus
}

// Simulates a perfect play in `mode`: osu!standard maps in standard and catch,
// catch maps in catch, taiko maps in taiko. Taiko converts and mania are not
// supported (false).
simulate :: proc(bm: ^Beatmap, mode: Mode, mods: u32 = 0) -> (r: Result, ok: bool) {
	switch mode {
	case .Standard:
		if bm.mode != .Standard {
			return
		}
	case .Catch:
		if bm.mode != .Standard && bm.mode != .Catch {
			return
		}
	case .Taiko:
		if bm.mode != .Taiko && bm.mode != .Standard {
			return
		}
	case .Mania:
		return
	}
	if len(bm.objects) == 0 {
		return
	}
	r.objects = len(bm.objects)
	r.drain = drain_length(bm)
	cs := mode == .Taiko ? 2 : bm.cs
	r.stars = peppy_stars(bm.hp, cs, bm.od, r.objects, r.drain)
	mod := mod_multiplier(mode, mods)
	steps_left = MAX_STEPS
	switch mode {
	case .Standard: simulate_osu(bm, &r, mod)
	case .Catch:    simulate_catch(bm, &r, mod)
	case .Taiko:
		// unlike lazer, stable's HR does not speed the notes up before the
		// conversion (checked: a HR SS keeps the nomod combo)
		simulate_taiko(bm, &r, mod)
	case .Mania:
	}
	if steps_left < 0 {
		return {}, false // absurd map: counts as one that cannot be simulated
	}
	return r, true
}

// Emergency brake: a map whose objects would make more ticks, droplets or
// drum roll hits than this is given up instead of hanging the search. Real
// maps stay far below (a 30-minute marathon makes about 100,000).
MAX_STEPS :: 20_000_000

@(thread_local, private)
steps_left: int

@(private)
out_of_steps :: proc() -> bool {
	steps_left -= 1
	return steps_left < 0
}

// Seconds from the first to the last object's start, without breaks.
drain_length :: proc(bm: ^Beatmap) -> int {
	if len(bm.objects) == 0 {
		return 0
	}
	breaks := 0
	for b in bm.breaks {
		breaks += round_even(b[1]) - round_even(b[0])
	}
	return (round_even(bm.objects[len(bm.objects) - 1].time) - round_even(bm.objects[0].time) - breaks) / 1000
}

// Stable's old star rating, the difficulty factor of score v1. Casts and
// order as in lazer's CalculateDifficultyPeppyStars.
peppy_stars :: proc(hp, cs, od: f32, objects, drain: int) -> int {
	ratio: f32 = 16
	if drain != 0 {
		ratio = clamp(f32(f64(objects) / f64(drain) * 8), 0, 16)
	}
	return round_even(((f64(hp) + f64(od)) + f64(cs) + f64(ratio)) / 38 * 5)
}

// .NET's Math.Round: halves go to the even neighbour.
round_even :: proc(x: f64) -> int {
	f := math.floor(x)
	d := x - f
	n := int(f)
	if d > 0.5 || (d == 0.5 && n % 2 != 0) {
		n += 1
	}
	return n
}

// Index of the last point at or before t (-1 = none), points sorted by time.
@(private)
point_at :: proc(n: int, t: f64, time_of: proc(i: int, data: rawptr) -> f64, data: rawptr) -> int {
	lo, hi := 0, n // first index with time > t
	for lo < hi {
		mid := (lo + hi) / 2
		if time_of(mid, data) <= t {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo - 1
}

@(private)
timing_at :: proc(bm: ^Beatmap, t: f64) -> f64 {
	if len(bm.timing) == 0 {
		return 1000
	}
	i := point_at(len(bm.timing), t, proc(i: int, d: rawptr) -> f64 {return (^Beatmap)(d).timing[i].time}, bm)
	return bm.timing[max(i, 0)].beat_length // before the first: the first
}

@(private)
difficulty_at :: proc(bm: ^Beatmap, t: f64) -> Difficulty_Point {
	i := point_at(len(bm.difficulty), t, proc(i: int, d: rawptr) -> f64 {return (^Beatmap)(d).difficulty[i].time}, bm)
	return i < 0 ? Difficulty_Point{sv = 1, ticks = true} : bm.difficulty[i]
}

@(private)
kiai_at :: proc(bm: ^Beatmap, t: f64) -> bool {
	i := point_at(len(bm.effects), t, proc(i: int, d: rawptr) -> f64 {return (^Beatmap)(d).effects[i].time}, bm)
	return i >= 0 && bm.effects[i].kiai
}

// Timing of a slider (osu! Slider / catch JuiceStream ApplyDefaultsToSelf).
@(private)
Slider_Info :: struct {
	velocity:      f64,
	span_duration: f64,
	length:        f64, // for ticks, at most 100000
	tick_distance: f64,
	min_from_end:  f64,
}

@(private)
slider_info :: proc(bm: ^Beatmap, o: Hit_Object) -> (s: Slider_Info) {
	beat := timing_at(bm, o.time)
	dp := difficulty_at(bm, o.time)
	// GetPrecisionAdjustedBeatLength for osu and fruits
	bpm_multiplier := f64(clamp(f32(100 / dp.sv), 10, 1000)) / 100.0
	s.velocity = 100 * bm.slider_multiplier / (beat * bpm_multiplier)
	scoring := s.velocity * beat
	// before v8 the speed did not change how many ticks a slider gets
	tdm := bm.version < 8 ? 1.0 / dp.sv : 1.0
	s.tick_distance = dp.ticks ? scoring / bm.tick_rate * tdm : math.INF_F64
	end := o.time + f64(o.spans) * o.distance / s.velocity
	s.span_duration = (end - o.time) / f64(o.spans)
	s.length = min(100000, o.distance)
	s.tick_distance = clamp(s.tick_distance, 0, s.length)
	s.min_from_end = s.velocity * 10
	return
}

// Path positions (0..length) of the ticks in one span, from the path's start.
@(private)
tick_count :: proc(s: Slider_Info) -> int {
	if s.tick_distance == 0 {
		return 0
	}
	n := 0
	for d := s.tick_distance; d <= s.length; d += s.tick_distance {
		if out_of_steps() {
			break
		}
		if d >= s.length - s.min_from_end {
			break
		}
		n += 1
	}
	return n
}

@(private)
Sim :: struct {
	r:     ^Result,
	combo: int,
	mult:  f64,
}

// Combo bonus of a 300 (osu!, catch): integer division first, as stable.
@(private)
add_combo_300 :: proc(s: ^Sim) {
	s.r.combo += i64(int(f64(max(0, s.combo - 1)) * (f64(300 / 25) * s.mult)))
}

@(private)
simulate_osu :: proc(bm: ^Beatmap, r: ^Result, mod: f64) {
	s := Sim{r = r, mult = f64(r.stars) * mod}
	for o in bm.objects {
		switch o.kind {
		case .Circle:
			r.accuracy += 300
			add_combo_300(&s)
			s.combo += 1
		case .Slider:
			info := slider_info(bm, o)
			ticks := tick_count(info) * o.spans
			ends := 1 + (o.spans - 1) + 1 // head, repeats, tail
			r.accuracy += i64(30 * ends + 10 * ticks)
			s.combo += ends + ticks
			r.accuracy += 300
			add_combo_300(&s)
		case .Spinner:
			MAX_ROTATIONS_PER_SECOND :: 477.0 / 60
			seconds := (o.end_time - o.time) / 1000
			half_spins := int(seconds * MAX_ROTATIONS_PER_SECOND * 2)
			before_bonus := int(seconds * 3) + 3
			for i in 0 ..= half_spins {
				if i > before_bonus && (i - before_bonus) % 2 == 0 {
					r.bonus += 1100
				} else if i > 1 && i % 2 == 0 {
					r.bonus += 100
				}
			}
			r.accuracy += 300
			add_combo_300(&s)
			s.combo += 1
		case .Hold:
		}
	}
	r.max_combo = s.combo
}

@(private)
simulate_catch :: proc(bm: ^Beatmap, r: ^Result, mod: f64) {
	s := Sim{r = r, mult = f64(r.stars) * mod}
	fruit :: proc(s: ^Sim) {
		s.r.accuracy += 300
		add_combo_300(s)
		s.combo += 1
	}
	for o in bm.objects {
		switch o.kind {
		case .Circle:
			fruit(&s)
		case .Slider:
			juice_stream(bm, o, &s)
		case .Spinner:
			// bananas: (int) start and end, float spacing halved down to 100 ms
			start := int(o.time)
			end := int(o.end_time)
			spacing := f32(o.end_time - o.time)
			for spacing > 100 {
				spacing /= 2
			}
			if spacing <= 0 {
				continue
			}
			for t := f32(start); t <= f32(end); t += spacing {
				if out_of_steps() {
					break
				}
				r.bonus += 1100
			}
		case .Hold:
		}
	}
	r.max_combo = s.combo
}

@(private)
Event_Kind :: enum u8 {
	Head,
	Tick,
	Repeat,
	Last_Tick, // stable's old tail check; only spaces the tiny droplets
	Tail,
}

// Catch: fruit on head, repeats and tail, droplets on ticks, tiny droplets
// between all of them (JuiceStream.CreateNestedHitObjects).
@(private)
juice_stream :: proc(bm: ^Beatmap, o: Hit_Object, s: ^Sim) {
	info := slider_info(bm, o)
	last_time := 0.0
	have_last := false

	emit :: proc(kind: Event_Kind, time: f64, last_time: ^f64, have_last: ^bool, s: ^Sim) {
		if have_last^ {
			since := f64(int(time) - int(last_time^))
			if since > 80 {
				tiny := since
				for tiny > 100 {
					tiny /= 2
				}
				for t := tiny; t < since; t += tiny {
					if out_of_steps() {
						break
					}
					s.r.accuracy += 10
				}
			}
		}
		last_time^ = time
		have_last^ = true
		switch kind {
		case .Tick:
			s.r.accuracy += 100
			s.combo += 1
		case .Head, .Repeat, .Tail:
			s.r.accuracy += 300
			add_combo_300(s)
			s.combo += 1
		case .Last_Tick:
		}
	}

	emit(.Head, o.time, &last_time, &have_last, s)
	ticks := make([dynamic]f64, 0, 16, context.temp_allocator)
	for span in 0 ..< o.spans {
		span_start := o.time + f64(span) * info.span_duration
		reversed := span % 2 == 1
		clear(&ticks)
		if info.tick_distance != 0 {
			for d := info.tick_distance; d <= info.length; d += info.tick_distance {
				if out_of_steps() {
					break
				}
				if d >= info.length - info.min_from_end {
					break
				}
				progress := d / info.length
				tp := reversed ? 1 - progress : progress
				append(&ticks, span_start + tp * info.span_duration)
			}
		}
		if reversed {
			for i := len(ticks) - 1; i >= 0; i -= 1 {
				emit(.Tick, ticks[i], &last_time, &have_last, s)
			}
		} else {
			for t in ticks {
				emit(.Tick, t, &last_time, &have_last, s)
			}
		}
		if span < o.spans - 1 {
			emit(.Repeat, span_start + info.span_duration, &last_time, &have_last, s)
		}
	}
	total_duration := f64(o.spans) * info.span_duration
	final_start := o.time + f64(o.spans - 1) * info.span_duration
	last_tick := max(o.time + total_duration / 2, (final_start + info.span_duration) - 36)
	emit(.Last_Tick, last_tick, &last_time, &have_last, s)
	emit(.Tail, o.time + total_duration, &last_time, &have_last, s)
}

// One taiko object after conversion (TaikoBeatmapConverter).
@(private)
Taiko_Object :: struct {
	kind:   Object_Kind, // Circle = note, Slider = drum roll, Spinner = swell
	time:   f64,
	end:    f64, // drum roll / swell end
	strong: bool,
}

// Taiko maps and osu! maps as converts, the way TaikoBeatmapConverter turns
// them into notes, drum rolls and swells: a convert's short slider becomes
// notes on its ticks (big where that node has a finish sound).
@(private)
taiko_objects :: proc(bm: ^Beatmap) -> [dynamic]Taiko_Object {
	VELOCITY :: f64(f32(1.4))
	convert := bm.mode != .Taiko
	list := make([dynamic]Taiko_Object, 0, len(bm.objects), context.temp_allocator)
	for o in bm.objects {
		switch o.kind {
		case .Circle:
			append(&list, Taiko_Object{kind = .Circle, time = o.time, strong = o.finish})
		case .Slider:
			// shouldConvertSliderToHits: keep every step, the rounding matters
			distance := o.expected
			distance *= VELOCITY
			distance *= f64(o.spans)
			timing := timing_at(bm, o.time)
			dp := difficulty_at(bm, o.time)
			beat := timing * (f64(clamp(f32(100 / dp.sv), 10, 10000)) / 100.0)
			point_distance := 100 * (bm.slider_multiplier * VELOCITY) / bm.tick_rate
			velocity := point_distance * bm.tick_rate
			duration := int(distance / velocity * beat)
			if convert {
				osu_velocity := velocity * (f64(f32(1000)) / beat)
				if bm.version >= 8 {
					beat = timing
				}
				spacing := min(beat / bm.tick_rate, f64(duration) / f64(o.spans))
				if spacing > 0 && distance / osu_velocity * 1000 < 2 * beat {
					nodes := o.spans + 1
					i := 0
					for t := o.time; t <= o.time + f64(duration) + spacing / 8; t += spacing {
						if out_of_steps() {
							break
						}
						strong := o.finish
						if o.node_finish != nil {
							strong = o.node_finish[i]
						}
						append(&list, Taiko_Object{kind = .Circle, time = t, strong = strong})
						i = (i + 1) % nodes
						if abs(spacing) < 1e-7 {
							break
						}
					}
					continue
				}
			}
			append(&list, Taiko_Object{kind = .Slider, time = o.time, end = o.time + f64(duration), strong = o.finish})
		case .Spinner:
			append(&list, Taiko_Object{kind = .Spinner, time = o.time, end = o.end_time, strong = o.finish})
		case .Hold:
		}
	}
	// the converter orders by start time (stable)
	slice.stable_sort_by(list[:], proc(a, b: Taiko_Object) -> bool {return a.time < b.time})
	return list
}

// TaikoLegacyScoreSimulator over the converted objects.
@(private)
simulate_taiko :: proc(bm: ^Beatmap, r: ^Result, mod: f64) {
	combo := 0
	stars := r.stars
	objects := taiko_objects(bm)

	min_hit_delay :: proc(bm: ^Beatmap, o: Taiko_Object) -> f64 {
		beat := timing_at(bm, o.time)
		rate := beat / 8
		if bm.version >= 8 {
			tr := bm.tick_rate
			if tr == 3 || tr == 6 || tr == 1.5 {
				rate = beat / 6
			}
		}
		for rate < 60 {
			rate *= 2
		}
		for rate > 120 {
			rate /= 2
		}
		return rate
	}
	kiai_bonus :: proc(score: int) -> int {
		return int(f32(score) * f32(1.2))
	}
	// stable applies the mods to the per-ten-combo step and truncates it:
	// int(300 / 35 * 2 * (stars + 1) * mods) * (combo / 10). Checked against
	// leaderboard SS with HR, FL, FL+HR and HD+HR+DT on two maps.
	combo_part :: proc(score, stars, combo: int, mod: f64) -> int {
		step := int(f64(score / 35 * 2 * (stars + 1)) * mod)
		return step * (min(100, combo) / 10)
	}
	// stable counts a note as kiai only if kiai is still on just after it: a
	// convert note 1 ms before kiai ends scores without (Lia - Bravely You
	// [Normal]). A float32 drum roll duration in the conversion would explain
	// it just as well; both match every score checked so far.
	TAIKO_KIAI_DELAY :: 1.0
	for o, i in objects {
		switch o.kind {
		case .Circle:
			score := 300
			old := score
			score += combo_part(score, stars, combo, mod)
			if kiai_at(bm, o.time + TAIKO_KIAI_DELAY) {
				score = kiai_bonus(score)
			}
			combo_inc := score - old
			if o.strong {
				score *= 2
				combo_inc *= 2
			}
			r.combo += i64(combo_inc)
			r.accuracy += i64(score - combo_inc)
			combo += 1
		case .Slider:
			delay := min_hit_delay(bm, o)
			end := o.end
			next_hittable: Maybe(f64)
			if i + 1 < len(objects) {
				n := objects[i + 1]
				if n.kind == .Slider {
					next_hittable = n.time - min_hit_delay(bm, n)
				} else {
					next_hittable = n.time
				}
			}
			hittable_end := end
			if nh, has := next_hittable.?; !has || nh - (end + f64(int(delay))) > f64(int(delay)) {
				hittable_end = end + f64(int(delay))
			}
			tick := 300
			if kiai_at(bm, o.time + TAIKO_KIAI_DELAY) {
				tick = kiai_bonus(tick)
			}
			if o.strong {
				tick += tick / 5
			}
			for t := o.time; t < hittable_end; t += delay {
				if out_of_steps() {
					break
				}
				r.bonus += i64(tick)
			}
		case .Spinner:
			duration := o.end - o.time
			half := int(duration / 1000 * 7.5)
			half = int(max(f32(1), f32(half) * f32(1.65)))
			half = max(1, int(f32(half) * f32(1.5)))
			r.bonus += i64(300 * (half + 1))
			score := 300
			old := score
			score += combo_part(score, stars, combo, mod)
			if kiai_at(bm, o.end + TAIKO_KIAI_DELAY) {
				score = kiai_bonus(score)
			}
			combo_inc := score - old
			score *= 2
			combo_inc *= 2
			r.combo += i64(combo_inc)
			r.bonus += i64(score - combo_inc)
		case .Hold:
		}
	}
	r.max_combo = combo
}
