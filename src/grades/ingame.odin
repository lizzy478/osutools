package grades

import "core:slice"
import "core:strings"

import osuclean "../osuclean"
import osudb "../osudb"

// What osu!stable shows in song select ("Group by Rank Achieved") comes from
// the grade bytes in osu!.db. They are compared here with the scan: the
// grade of the best classic score (what stable should show) and the one the
// website counts.
Ingame_Kind :: enum {
	Differs,     // osu! shows another grade than the scan's classic best
	Not_Shown,   // the scan has a score, osu! shows no grade (re-added map, or never opened since)
	Only_Local,  // osu! shows a grade the scan has no online score for (unranked map, offline play, not scanned yet)
}

Ingame_Diff :: struct {
	kind:       Ingame_Kind,
	beatmap_id: int,
	mode:       osuclean.Game_Mode,
	ingame:     Rank, // valid unless Not_Shown
	stable:     Rank, // valid unless Only_Local
	web:        Rank,
	artist:     string,
	title:      string,
	version:    string,
}

Ingame_Report :: struct {
	diffs:   [dynamic]Ingame_Diff, // strings point into the cache or the database
	counts:  [Ingame_Kind]int,
	same:    int, // maps where osu! shows the scan's grade
	unknown: int, // scanned before classic grades were stored: a full rescan fills them in
}

rank_of_grade :: proc(g: osudb.Grade) -> (r: Rank, ok: bool) {
	#partial switch g {
	case .SSH: return .XH, true
	case .SS:  return .X, true
	case .SH:  return .SH, true
	case .S:   return .S, true
	case .A:   return .A, true
	case .B:   return .B, true
	case .C:   return .C, true
	case .D:   return .D, true
	}
	return
}

// Compares osu!.db's grades with the scan for the filter's modes.
compare_ingame :: proc(cache: ^Cache, db: ^osudb.Database, filter: Mode_Filter, allocator := context.allocator) -> (r: Ingame_Report) {
	r.diffs = make([dynamic]Ingame_Diff, allocator)

	// best grade osu! shows per beatmap and mode (a map in two folders has two entries)
	Key :: struct {
		id:   int,
		mode: osuclean.Game_Mode,
	}
	Shown :: struct {
		rank: Rank,
		bm:   ^osudb.Beatmap,
	}
	shown := make(map[Key]Shown, 1 << 14, context.temp_allocator)
	in_songs := make(map[int]bool, len(db.beatmaps), context.temp_allocator)
	for &bm in db.beatmaps {
		if bm.beatmap_id <= 0 {
			continue
		}
		in_songs[bm.beatmap_id] = true
		for m in filter.modes {
			rank, ok := rank_of_grade(bm.grades[m])
			if !ok {
				continue
			}
			k := Key{bm.beatmap_id, m}
			if old, found := shown[k]; !found || rank < old.rank {
				shown[k] = {rank, &bm}
			}
		}
	}

	played := make(map[int]^Played, len(cache.played), context.temp_allocator)
	for &p in cache.played {
		played[p.beatmap_id] = &p
	}
	scanned := make(map[Key]bool, len(cache.checked), context.temp_allocator)
	for c in cache.checked {
		m, ok := mode_from_api(c.mode)
		if !ok || !(m in filter.modes) || c.rank == "" {
			continue
		}
		k := Key{c.beatmap_id, m}
		scanned[k] = true
		p := played[c.beatmap_id]
		web, _ := parse_rank(c.rank)
		if c.classic_rank == "" {
			r.unknown += 1
			continue
		}
		stable, has_stable := parse_rank(c.classic_rank) // "-": no classic score at all
		d := Ingame_Diff{beatmap_id = c.beatmap_id, mode = m, stable = stable, web = web}
		if p != nil {
			d.artist, d.title, d.version = p.artist, p.title, p.version
		}
		s, in_db := shown[k]
		switch {
		case !in_db:
			if !has_stable {
				continue // nothing for stable to show either
			}
			if !in_songs[c.beatmap_id] {
				continue // not in Songs: nothing to show it on
			}
			d.kind = .Not_Shown
		case !has_stable || s.rank != stable:
			d.kind = .Differs
			d.ingame = s.rank
		case:
			r.same += 1
			continue
		}
		append(&r.diffs, d)
		r.counts[d.kind] += 1
	}

	for k, s in shown {
		if k in scanned {
			continue
		}
		append(&r.diffs, Ingame_Diff{kind = .Only_Local, beatmap_id = k.id, mode = k.mode, ingame = s.rank, artist = s.bm.artist, title = s.bm.title, version = s.bm.version})
		r.counts[.Only_Local] += 1
	}

	slice.sort_by(r.diffs[:], proc(a, b: Ingame_Diff) -> bool {
		if a.kind != b.kind {
			return a.kind < b.kind
		}
		if x := strings.compare(strings.to_lower(a.artist, context.temp_allocator), strings.to_lower(b.artist, context.temp_allocator)); x != 0 {
			return x < 0
		}
		if a.title != b.title {
			return a.title < b.title
		}
		return a.version < b.version
	})
	return
}

// Lookups whose stored answer was "no score" while osu! shows a grade for the
// map in that mode: the score was not online yet when the scan asked (or the
// play count the scan goes by did not rise). The next scan asks them again.
// Keys as lookup_key(); maps the player never played online are left out.
stale_empty :: proc(cache: ^Cache, db: ^osudb.Database, filter: Mode_Filter, allocator := context.allocator) -> (again: map[string]bool) {
	again = make(map[string]bool, 16, allocator)
	empty := make(map[string]bool, 1024, context.temp_allocator)
	for c in cache.checked {
		if c.detail && len(c.scores) == 0 {
			empty[lookup_key(c.beatmap_id, c.mode)] = true
		}
	}
	if len(empty) == 0 {
		return
	}
	for &bm in db.beatmaps {
		if bm.beatmap_id <= 0 {
			continue
		}
		for m in filter.modes {
			if _, ok := rank_of_grade(bm.grades[m]); !ok {
				continue
			}
			k := lookup_key(bm.beatmap_id, api_mode_name(m))
			if k in empty && !(k in again) {
				again[strings.clone(k, allocator)] = true
			}
		}
	}
	return
}
