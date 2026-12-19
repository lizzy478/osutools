package dbcheck

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

import osuclean "../osuclean"
import web "../web"

// Which copy of a set that sits in several folders is the current one: the
// mirror lists every difficulty of the set with its checksum. A copy whose
// files are all current can replace one whose files are older versions of
// the same difficulties. Read-only.

Copy_Verdict :: struct {
	folder:  string, // as given
	current: int,    // .osu files the online set has (also: differ only by the id lines added online)
	old:     int,    // older versions of an online difficulty
	unknown: int,    // difficulties the online set does not have (deleted, renamed, own edits)
	ids:     []int,  // online difficulties the copy holds, current or old (sorted)
}

Copies_State :: enum {
	Ok,
	Not_On_Mirror,
	No_Connection,
	Http_Error,
	Unreadable,
}

// One request for the set; `folders` are full paths. Strings and slices in
// the result use the temp allocator.
judge_copies :: proc(set_id: int, folders: []string) -> (verdicts: []Copy_Verdict, state: Copies_State) {
	resp, ok := web.request(.Get, fmt.tprintf("%s/api/beatmapsets/%d", MIRROR, set_id), allocator = context.temp_allocator)
	switch {
	case !ok, resp.status >= 500: // no connection, or the mirror itself failing
		return nil, .No_Connection
	case resp.status == 404:
		return nil, .Not_On_Mirror
	case resp.status != 200:
		return nil, .Http_Error
	}
	m: Mirror_Set
	if json.unmarshal(resp.body, &m, allocator = context.temp_allocator) != nil || len(m.beatmaps) == 0 {
		return nil, .Unreadable
	}

	verdicts = make([]Copy_Verdict, len(folders), context.temp_allocator)
	for folder, i in folders {
		v := &verdicts[i]
		v.folder = folder
		ids := make([dynamic]int, context.temp_allocator)
		entries, list_ok := osuclean.list_dir(folder, context.temp_allocator)
		if !list_ok {
			v.unknown += 1 // unreadable: never judged replaceable
			continue
		}
		for e in entries {
			if e.is_dir || !strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".osu") {
				continue
			}
			info, read_ok := read_osu(strings.concatenate({folder, "\\", e.name}, context.temp_allocator))
			if !read_ok {
				v.unknown += 1
				continue
			}
			match := -1
			current := false
			for b, j in m.beatmaps {
				if strings.equal_fold(b.checksum, info.md5) {
					current, match = true, j
					break
				}
				if info.has_id && info.id > 0 {
					if b.id == info.id {
						match = j
					}
				} else if match < 0 && info.version != "" && b.version == info.version {
					match = j
				}
			}
			if !current && match >= 0 && !info.has_id {
				current = strings.equal_fold(ids_added_md5(info.data, m.beatmaps[match].id, set_id), m.beatmaps[match].checksum)
			}
			switch {
			case current:
				v.current += 1
			case match >= 0:
				v.old += 1
			case:
				v.unknown += 1
			}
			if match >= 0 && !slice.contains(ids[:], m.beatmaps[match].id) {
				append(&ids, m.beatmaps[match].id)
			}
		}
		slice.sort(ids[:])
		v.ids = ids[:]
	}
	return verdicts, .Ok
}

// The copy to keep: the only one whose files are all current. -1 when no
// copy or more than one is (then nothing can be decided from the mirror).
current_copy :: proc(verdicts: []Copy_Verdict) -> int {
	found := -1
	for v, i in verdicts {
		if v.current > 0 && v.old == 0 && v.unknown == 0 {
			if found >= 0 {
				return -1
			}
			found = i
		}
	}
	return found
}

// Whether `other` can go when `keep` stays: nothing in it the online set
// lacks, and every online difficulty it holds (as an old or current
// version) is in `keep` too. So no difficulty is lost.
replaceable_by :: proc(other, keep: Copy_Verdict) -> bool {
	if other.unknown > 0 {
		return false
	}
	for id in other.ids {
		if _, found := slice.binary_search(keep.ids, id); !found {
			return false
		}
	}
	return true
}
