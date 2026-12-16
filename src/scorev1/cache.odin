package scorev1

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// Computed maxima by beatmap MD5 and mode, so only new or changed maps are
// read again. One line per entry:
//   <md5> <mode> <accuracy> <combo> <bonus> <max combo> <stars> <drain> <objects>
//   <md5> <mode> -        (the map cannot be simulated in that mode)
// A different CACHE_VERSION in the first line drops everything: bump it when
// the simulation changes. Version 1 files keep their osu! and catch entries:
// version 2 only changed taiko (converts, kiai at the edge).
CACHE_VERSION :: 2
CACHE_HEADER :: "osutools score v1 cache"

Entry :: struct {
	result: Result,
	ok:     bool,
}

Cache :: struct {
	entries: map[string]Entry, // key: md5 + mode digit
	added:   int,              // entries since the last save
}

cache_key :: proc(md5: string, mode: Mode, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s%d", md5, int(mode), allocator = allocator)
}

load_cache :: proc(path: string) -> (c: Cache) {
	c.entries = make(map[string]Entry)
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return
	}
	defer delete(data)
	text := string(data)
	first := true
	drop_taiko := false
	for line in strings.split_lines_iterator(&text) {
		if first {
			first = false
			switch line {
			case fmt.tprintf("%s %d", CACHE_HEADER, CACHE_VERSION):
			case fmt.tprintf("%s %d", CACHE_HEADER, 1):
				drop_taiko = true
				c.added = 1 // written again without them
			case:
				return // older calculation: start over
			}
			continue
		}
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 3 || len(f[0]) != 32 {
			continue
		}
		mode, m_ok := strconv.parse_int(f[1])
		if !m_ok || mode < 0 || mode > 3 || (drop_taiko && Mode(mode) == .Taiko) {
			continue
		}
		e: Entry
		if f[2] != "-" {
			if len(f) < 9 {
				continue
			}
			n: [7]i64
			all := true
			for i in 0 ..< 7 {
				v, ok := strconv.parse_i64(f[2 + i])
				n[i] = v
				all &&= ok
			}
			if !all {
				continue
			}
			e = Entry{ok = true, result = Result{
				accuracy = n[0], combo = n[1], bonus = n[2],
				max_combo = int(n[3]), stars = int(n[4]), drain = int(n[5]), objects = int(n[6]),
			}}
		}
		c.entries[cache_key(f[0], Mode(mode), context.allocator)] = e
	}
	free_all(context.temp_allocator)
	return
}

// Writes <path>.tmp and renames it over the old file.
save_cache :: proc(path: string, c: ^Cache) -> bool {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, "%s %d\n", CACHE_HEADER, CACHE_VERSION)
	for key, e in c.entries {
		md5, mode := key[:len(key) - 1], key[len(key) - 1:]
		if !e.ok {
			fmt.sbprintf(&b, "%s %s -\n", md5, mode)
			continue
		}
		r := e.result
		fmt.sbprintf(&b, "%s %s %d %d %d %d %d %d %d\n", md5, mode, r.accuracy, r.combo, r.bonus, r.max_combo, r.stars, r.drain, r.objects)
	}
	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, transmute([]byte)strings.to_string(b)) != nil {
		return false
	}
	_ = os.remove(path)
	ok := os.rename(tmp, path) == nil
	if ok {
		c.added = 0
	}
	return ok
}

destroy_cache :: proc(c: ^Cache) {
	for k in c.entries {
		delete(k)
	}
	delete(c.entries)
	c^ = {}
}

// Score with mods from a nomod result. Stable truncates the combo bonus per
// hit, so this can be a few points per hit above the real maximum (well
// under 0.01 %); nomod it is exact.
total_with_mods :: proc(r: Result, mode: Mode, mods: u32) -> i64 {
	if mods == 0 {
		return total(r)
	}
	m := mod_multiplier(mode, mods)
	if mode == .Taiko {
		// taiko truncates the mod-scaled combo step (see simulate_taiko)
		step := 300 / 35 * 2 * (r.stars + 1)
		m = f64(int(f64(step) * m)) / f64(step)
	}
	return r.accuracy + i64(f64(r.combo) * m) + r.bonus
}
