package mirror

import "core:encoding/json"
import "core:fmt"
import "core:strings"

import web "../web"

// Lookups for collection.db files, which name their maps only by the MD5 of
// the .osu file: the MD5 gives the set, the set gives the MD5s of all its
// difficulties (so the other difficulties of a set need no lookup of their own).

Lookup_Error :: enum {
	None,
	Not_Found, // the mirror doesn't know this MD5 (an old version, or never uploaded)
	Network,
	Http,
	Unreadable,
}

// The set a difficulty with this MD5 belongs to.
lookup_md5 :: proc(md5: string, base := DEFAULT_BASE) -> (set_id: int, err: Lookup_Error, http_status: int) {
	resp, ok := web.request(.Get, fmt.tprintf("%s/api/beatmaps/lookup?checksum=%s", base, md5), allocator = context.temp_allocator)
	if !ok {
		return 0, .Network, 0
	}
	switch resp.status {
	case 200:
	case 400, 404:
		return 0, .Not_Found, resp.status
	case:
		return 0, .Http, resp.status
	}
	r: struct {
		beatmapset_id: int,
	}
	if json.unmarshal(resp.body, &r, allocator = context.temp_allocator) != nil || r.beatmapset_id <= 0 {
		return 0, .Unreadable, resp.status
	}
	return r.beatmapset_id, .None, resp.status
}

Set_Info :: struct {
	using found: Found_Set,
	md5s:        []string, // every difficulty of the set
}

get_set :: proc(set_id: int, base := DEFAULT_BASE, allocator := context.allocator) -> (info: Set_Info, err: Lookup_Error, http_status: int) {
	resp, ok := web.request(.Get, fmt.tprintf("%s/api/beatmapsets/%d", base, set_id), allocator = context.temp_allocator)
	if !ok {
		return {}, .Network, 0
	}
	switch resp.status {
	case 200:
	case 404:
		return {}, .Not_Found, resp.status
	case:
		return {}, .Http, resp.status
	}
	r: struct {
		id:       int,
		artist:   string,
		title:    string,
		creator:  string,
		status:   string,
		video:    bool,
		mirror:   struct {
			file_size: i64,
		},
		beatmaps: []struct {
			checksum: string,
		},
	}
	if json.unmarshal(resp.body, &r, allocator = context.temp_allocator) != nil {
		return {}, .Unreadable, resp.status
	}
	info.id = set_id
	info.artist = strings.clone(r.artist, allocator)
	info.title = strings.clone(r.title, allocator)
	info.creator = strings.clone(r.creator, allocator)
	info.status = strings.clone(r.status, allocator)
	info.video = r.video
	info.size = r.mirror.file_size
	info.md5s = make([]string, len(r.beatmaps), allocator)
	for b, i in r.beatmaps {
		info.md5s[i] = strings.to_lower(b.checksum, allocator)
	}
	return info, .None, resp.status
}
