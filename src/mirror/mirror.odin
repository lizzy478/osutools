// Client for the beatmap mirror (mirror.nekoha.moe by default).
// The mirror asks not to be hammered with parallel requests: call these one
// at a time.
package mirror

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import curl "vendor:curl"

import version "../version"

DEFAULT_BASE :: "https://mirror.nekoha.moe"
USER_AGENT   :: "osutools/" + version.VERSION

Error :: enum {
	None,
	Not_Found,   // 404: the mirror does not have the set (yet)
	Unavailable, // 410: missing audio or DMCA takedown
	Http,        // any other HTTP error
	Network,
	File,        // could not write the destination
	Cancelled,
}

// After this many requests in a row that found the mirror unreachable, a
// job stops instead of trying every remaining set.
OFFLINE_AFTER :: 5

// No connection, or the mirror (or the proxy in front of it) failing with a
// server error: says nothing about the set, everything about the mirror.
unreachable :: proc(err: Error, http_status: int) -> bool {
	return err == .Network || (err == .Http && http_status >= 500)
}

// Called while downloading; return false to cancel. `total` is 0 if unknown.
Progress_Proc :: #type proc(user: rawptr, done, total: i64) -> bool

// Call once at startup (not thread-safe).
init :: proc() {
	curl.global_init(curl.GLOBAL_DEFAULT)
}

shutdown :: proc() {
	curl.global_cleanup()
}

set_download_url :: proc(set_id: int, no_video: bool, base := DEFAULT_BASE, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/d/%d%s", base, set_id, no_video ? "?noVideo=1" : "", allocator = allocator)
}

// Downloads a beatmapset .osz to `dest_path`. Writes to `<dest_path>.part`
// first and renames on success, so a cancelled or failed download never
// leaves a broken .osz behind for osu! to import.
download_set :: proc(
	set_id: int,
	dest_path: string,
	no_video := false,
	base := DEFAULT_BASE,
	progress: Progress_Proc = nil,
	user: rawptr = nil,
) -> (err: Error, http_status: int) {
	part_path := fmt.tprintf("%s.part", dest_path)
	f, ferr := os.create(part_path)
	if ferr != nil {
		return .File, 0
	}

	state := Transfer_State{file = f, progress = progress, user = user}
	url := set_download_url(set_id, no_video, base)
	err, http_status = perform(url, &state)
	os.close(f)

	if err == .None && state.write_failed {
		err = .File
	}
	if err != .None {
		_ = os.remove(part_path)
		return
	}
	_ = os.remove(dest_path) // rename does not overwrite on every platform
	if os.rename(part_path, dest_path) != nil {
		_ = os.remove(part_path)
		return .File, http_status
	}
	return .None, http_status
}

error_text :: proc(err: Error, http_status: int) -> string {
	switch err {
	case .None:        return "ok"
	case .Not_Found:   return "not on the mirror (yet)"
	case .Unavailable: return "unavailable (missing audio or DMCA)"
	case .Http:        return fmt.tprintf("HTTP %d", http_status)
	case .Network:     return "network error"
	case .File:        return "could not write file"
	case .Cancelled:   return "cancelled"
	}
	return "?"
}

@(private)
Transfer_State :: struct {
	file:         ^os.File,
	progress:     Progress_Proc,
	user:         rawptr,
	write_failed: bool,
	cancelled:    bool,
}

@(private)
perform :: proc(url: string, state: ^Transfer_State) -> (err: Error, http_status: int) {
	h := curl.easy_init()
	if h == nil {
		return .Network, 0
	}
	defer curl.easy_cleanup(h)

	curl.easy_setopt(h, .URL, fmt.ctprintf("%s", url))
	curl.easy_setopt(h, .USERAGENT, cstring(USER_AGENT))
	curl.easy_setopt(h, .FOLLOWLOCATION, c.long(1))
	curl.easy_setopt(h, .CONNECTTIMEOUT, c.long(20))
	// give up if the transfer stalls below 1 KB/s for 60 s
	curl.easy_setopt(h, .LOW_SPEED_LIMIT, c.long(1024))
	curl.easy_setopt(h, .LOW_SPEED_TIME, c.long(60))
	curl.easy_setopt(h, .WRITEFUNCTION, write_cb)
	curl.easy_setopt(h, .WRITEDATA, state)
	curl.easy_setopt(h, .NOPROGRESS, c.long(0))
	curl.easy_setopt(h, .XFERINFOFUNCTION, xferinfo_cb)
	curl.easy_setopt(h, .XFERINFODATA, state)

	res := curl.easy_perform(h)

	status: c.long
	curl.easy_getinfo(h, .RESPONSE_CODE, &status)
	http_status = int(status)

	if state.cancelled {
		return .Cancelled, http_status
	}
	if res != .E_OK && http_status == 0 {
		return .Network, 0
	}
	switch {
	case http_status == 404:
		return .Not_Found, http_status
	case http_status == 410:
		return .Unavailable, http_status
	case http_status < 200 || http_status >= 300:
		return .Http, http_status
	case res != .E_OK:
		return .Network, http_status
	}
	return .None, http_status
}

@(private)
write_cb :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, outstream: rawptr) -> c.size_t {
	context = runtime.default_context()
	state := (^Transfer_State)(outstream)
	n := int(size * nitems)
	if _, err := os.write(state.file, buffer[:n]); err != nil {
		state.write_failed = true
		return 0 // makes curl abort the transfer
	}
	return c.size_t(n)
}

@(private)
xferinfo_cb :: proc "c" (clientp: rawptr, dltotal, dlnow, ultotal, ulnow: curl.off_t) -> c.int {
	context = runtime.default_context()
	state := (^Transfer_State)(clientp)
	if state.progress != nil && !state.progress(state.user, i64(dlnow), i64(dltotal)) {
		state.cancelled = true
		return 1 // non-zero aborts
	}
	return 0
}
