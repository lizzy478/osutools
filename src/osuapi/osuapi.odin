// osu! API v2 client (client credentials: public data only).
// Requests are paced to `requests_per_minute`; osu! asks clients to stay
// around 60 per minute.
package osuapi

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import web "../web"

BASE      :: "https://osu.ppy.sh/api/v2"
TOKEN_URL :: "https://osu.ppy.sh/oauth/token"

Error :: enum {
	None,
	Credentials, // token request refused: wrong client id/secret
	Not_Found,
	Http,
	Network,
	Bad_Response,
	Cancelled,
	Cannot_Save, // not the API's: the results could not be written to disk (grades.scan)
}

Client :: struct {
	client_id:           string,
	client_secret:       string,
	requests_per_minute: int,
	cancel:              ^bool, // optional, checked while waiting

	token:               string,
	token_expires:       time.Time,
	last_request:        time.Tick,
	last_status:         int,
}

User :: struct {
	id:         int,
	username:   string,
	statistics: struct {
		play_count:   int, // in the mode the user was requested for
		grade_counts: struct {
			ss:  int,
			ssh: int,
			s:   int,
			sh:  int,
			a:   int,
		},
	},
}

Beatmap_Info :: struct {
	id:                int,
	beatmapset_id:     int,
	mode:              string, // osu, taiko, fruits, mania
	status:            string, // ranked, approved, qualified, loved, pending, graveyard, wip
	difficulty_rating: f32,
	version:           string,
	checksum:          string,
}

Beatmapset_Info :: struct {
	id:     int,
	artist: string,
	title:  string,
	creator: string,
}

Playcount :: struct {
	beatmap_id: int,
	count:      int,
	beatmap:    Beatmap_Info,
	beatmapset: Beatmapset_Info,
}

Score :: struct {
	id:                 i64,
	rank:               string, // XH X SH S A B C D
	accuracy:           f64,
	total_score:        i64,    // standardised: what the website ranks and counts by
	legacy_total_score: i64,    // classic: what osu!stable shows (0 for scores set in lazer)
	ended_at:           string,
	mods:               []Score_Mod,
	max_combo:          int,
	is_perfect_combo:   bool,
	legacy_perfect:     bool, // stable's "perfect" (full combo as stable counts it)
	pp:                 f64,  // 0 if none (unranked, or not computed)
	statistics:         Score_Statistics,
}

Score_Mod :: struct {
	acronym: string,
}

Score_Statistics :: struct {
	miss: int,
}

// Fetches an app token if there is none or it is about to expire.
authenticate :: proc(c: ^Client) -> Error {
	if c.token != "" && time.diff(time.now(), c.token_expires) > 5 * time.Minute {
		return .None
	}
	body := web.form_encode({
		"client_id", c.client_id,
		"client_secret", c.client_secret,
		"grant_type", "client_credentials",
		"scope", "public",
	}, context.temp_allocator)
	resp, ok := web.request(.Post, TOKEN_URL, {"Accept: application/json", "Content-Type: application/x-www-form-urlencoded"}, body, context.temp_allocator)
	c.last_status = resp.status
	if !ok {
		return .Network
	}
	if resp.status == 400 || resp.status == 401 {
		return .Credentials
	}
	if resp.status != 200 {
		return .Http
	}
	Token :: struct {
		access_token: string,
		expires_in:   int,
	}
	t: Token
	if json.unmarshal(resp.body, &t, allocator = context.temp_allocator) != nil || t.access_token == "" {
		return .Bad_Response
	}
	delete(c.token)
	c.token = strings.clone(t.access_token)
	c.token_expires = time.time_add(time.now(), time.Duration(t.expires_in) * time.Second)
	return .None
}

// Looks a user up by name (or numeric id). `mode` selects which mode's
// statistics are returned ("osu", "taiko", "fruits", "mania").
get_user :: proc(c: ^Client, name_or_id: string, mode := "osu", allocator := context.allocator) -> (user: User, err: Error) {
	b := strings.builder_make(context.temp_allocator)
	web.url_escape(&b, name_or_id)
	key := "username"
	if _, numeric := strconv.parse_int(name_or_id); numeric {
		key = "id"
	}
	body := get(c, fmt.tprintf("%s/users/%s/%s?key=%s", BASE, strings.to_string(b), mode, key)) or_return
	if json.unmarshal(body, &user, allocator = allocator) != nil || user.id == 0 {
		return {}, .Bad_Response
	}
	return user, .None
}

// One page of the beatmaps a user has played (all modes), most played first.
most_played :: proc(c: ^Client, user_id, offset: int, limit := 100, allocator := context.allocator) -> (page: []Playcount, err: Error) {
	body := get(c, fmt.tprintf("%s/users/%d/beatmapsets/most_played?limit=%d&offset=%d", BASE, user_id, limit, offset)) or_return
	if json.unmarshal(body, &page, allocator = allocator) != nil {
		return nil, .Bad_Response
	}
	return page, .None
}

// Every score the user has kept on a beatmap (the server keeps the best ones,
// not every play). An empty list when there is none.
user_beatmap_scores :: proc(c: ^Client, beatmap_id, user_id: int, mode: string, allocator := context.allocator) -> (scores: []Score, err: Error) {
	body, e := get(c, fmt.tprintf("%s/beatmaps/%d/scores/users/%d/all?mode=%s", BASE, beatmap_id, user_id, mode))
	if e == .Not_Found {
		return nil, .None
	}
	if e != .None {
		return nil, e
	}
	Wrapper :: struct {
		scores: []Score,
	}
	w: Wrapper
	if json.unmarshal(body, &w, allocator = allocator) != nil {
		return nil, .Bad_Response
	}
	return w.scores, .None
}

// GET with pacing, token refresh and retries (429, 5xx, network errors).
// The body is allocated with the temp allocator.
@(private)
get :: proc(c: ^Client, url: string) -> (body: []byte, err: Error) {
	attempt := 0
	for {
		authenticate(c) or_return
		pace(c) or_return

		headers := []string {
			"Accept: application/json",
			fmt.tprintf("Authorization: Bearer %s", c.token),
			"x-api-version: 20240529",
		}
		resp, ok := web.request(.Get, url, headers, allocator = context.temp_allocator)
		c.last_status = resp.status
		attempt += 1

		wait: time.Duration
		switch {
		case !ok:
			wait = 5 * time.Second
		case resp.status == 200:
			return resp.body, .None
		case resp.status == 404:
			return nil, .Not_Found
		case resp.status == 401:
			delete(c.token)
			c.token = "" // expired or revoked: get a new one
			wait = time.Second
		case resp.status == 429:
			wait = time.Duration(max(resp.retry_after, 30)) * time.Second
		case resp.status >= 500:
			wait = 10 * time.Second
		case:
			return nil, .Http
		}
		if attempt >= 6 {
			return nil, ok ? .Http : .Network
		}
		sleep_cancellable(c, wait) or_return
	}
}

@(private)
pace :: proc(c: ^Client) -> Error {
	rpm := c.requests_per_minute > 0 ? c.requests_per_minute : 60
	interval := time.Minute / time.Duration(rpm)
	if c.last_request != {} {
		if elapsed := time.tick_since(c.last_request); elapsed < interval {
			sleep_cancellable(c, interval - elapsed) or_return
		}
	}
	c.last_request = time.tick_now()
	return .None
}

@(private)
sleep_cancellable :: proc(c: ^Client, d: time.Duration) -> Error {
	remaining := d
	for remaining > 0 {
		if c.cancel != nil && sync.atomic_load(c.cancel) {
			return .Cancelled
		}
		step := min(remaining, 100 * time.Millisecond)
		time.sleep(step)
		remaining -= step
	}
	return .None
}

destroy :: proc(c: ^Client) {
	delete(c.token)
	c.token = ""
}
