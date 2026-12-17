package mirror

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"

import web "../web"

// The mirror's set search (/api/beatmapsets/search): 100 sets per page and
// no total, so callers ask page after page until one comes back short.
// One page with all its difficulties is several MB: ask one at a time.

SEARCH_PAGE_SIZE :: 100

Search_Query :: struct {
	text:     string,   // free text, may hold filters like stars>=6 ranked>=2015
	statuses: []string, // ranked, approved, loved, qualified, pending, wip, graveyard
	modes:    []string, // osu, taiko, fruits, mania
}

Found_Set :: struct {
	id:      int,
	artist:  string,
	title:   string,
	creator: string,
	status:  string,
	video:   bool,
	size:    i64, // the mirror's .osz (with video, if the set has one)
}

Search_Error :: enum {
	None,
	Network,
	Http,
	Unreadable,
}

@(private = "file")
Search_Response :: struct {
	beatmapsets: []struct {
		id:      int,
		artist:  string,
		title:   string,
		creator: string,
		status:  string,
		video:   bool,
		mirror:  struct {
			file_size: i64,
		},
	},
}

search_url :: proc(q: Search_Query, page: int, base := DEFAULT_BASE, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "%s/api/beatmapsets/search?sort=id&order=asc&page=%d", base, page)
	// the mirror splits filters at spaces only: "cs=10;stars<3" would
	// silently drop stars<3, so a semicolon counts as a space here
	text, _ := strings.replace_all(q.text, ";", " ", context.temp_allocator)
	if t := strings.trim_space(text); t != "" {
		if needs_rated_stars(t) {
			t = strings.concatenate({t, " stars>0"}, context.temp_allocator)
		}
		strings.write_string(&b, "&q=")
		web.url_escape(&b, t)
	}
	list :: proc(b: ^strings.Builder, key: string, values: []string) {
		if len(values) == 0 {
			return
		}
		fmt.sbprintf(b, "&%s=", key)
		for v, i in values {
			if i > 0 {
				strings.write_string(b, "%2C")
			}
			web.url_escape(b, v)
		}
	}
	list(&b, "status", q.statuses)
	list(&b, "mode", q.modes)
	return strings.to_string(b)
}

// The mirror rates some difficulties 0 stars (not computed yet), and 0
// passes an upper bound like stars<=3: whole sets of 5-star maps then match
// through one unrated difficulty. With an upper bound above 0 and no lower
// bound, search_url adds stars>0 (the mirror checks both on the same
// difficulty). stars<=0 or stars=0 still finds the unrated ones.
needs_rated_stars :: proc(text: string) -> bool {
	upper := false
	rest := text
	for word in strings.fields_iterator(&rest) {
		w := strings.to_lower(word, context.temp_allocator)
		if !strings.has_prefix(w, "stars") {
			continue
		}
		op := w[len("stars"):]
		switch {
		case strings.has_prefix(op, ">"), strings.has_prefix(op, "="):
			return false // a lower bound (or exact value) of its own
		case strings.has_prefix(op, "<"):
			v := strings.trim_left(op[1:], "=")
			if n, ok := strconv.parse_f64(v); ok && n > 0 {
				upper = true
			} else {
				return false // stars<=0 or unreadable: leave it to the mirror
			}
		}
	}
	return upper
}

// One page of results (1-based). `bytes` is the size of the answer.
// Strings live in `allocator`.
search_page :: proc(q: Search_Query, page: int, base := DEFAULT_BASE, allocator := context.allocator) -> (sets: []Found_Set, err: Search_Error, http_status: int, bytes: int) {
	resp, ok := web.request(.Get, search_url(q, page, base), allocator = context.temp_allocator)
	if !ok {
		return nil, .Network, 0, 0
	}
	http_status, bytes = resp.status, len(resp.body)
	if resp.status != 200 {
		return nil, .Http, http_status, bytes
	}
	r: Search_Response
	if json.unmarshal(resp.body, &r, allocator = context.temp_allocator) != nil {
		return nil, .Unreadable, http_status, bytes
	}
	sets = make([]Found_Set, len(r.beatmapsets), allocator)
	for s, i in r.beatmapsets {
		sets[i] = {
			id      = s.id,
			artist  = strings.clone(s.artist, allocator),
			title   = strings.clone(s.title, allocator),
			creator = strings.clone(s.creator, allocator),
			status  = strings.clone(s.status, allocator),
			video   = s.video,
			size    = s.mirror.file_size,
		}
	}
	return
}
