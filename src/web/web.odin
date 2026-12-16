// Minimal HTTP client on top of libcurl: requests whose response fits in memory.
package web

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strconv"
import "core:strings"
import curl "vendor:curl"

import version "../version"

USER_AGENT :: "osutools/" + version.VERSION

Method :: enum {
	Get,
	Post,
}

Response :: struct {
	status:      int,    // 0 if the request never got an answer
	body:        []byte,
	retry_after: int,    // seconds, from a Retry-After header (0 if none)
}

// Call once at startup.
init :: proc() {
	curl.global_init(curl.GLOBAL_DEFAULT)
}

shutdown :: proc() {
	curl.global_cleanup()
}

// Performs a request. `headers` are full header lines ("Name: value").
// `body` is sent as is for POST. ok is false only for transport errors.
request :: proc(
	method: Method,
	url: string,
	headers: []string = nil,
	body := "",
	allocator := context.allocator,
) -> (resp: Response, ok: bool) {
	h := curl.easy_init()
	if h == nil {
		return
	}
	defer curl.easy_cleanup(h)

	state := Body_State{allocator = allocator}
	state.buf.allocator = allocator

	list: ^curl.slist
	for line in headers {
		list = curl.slist_append(list, strings.clone_to_cstring(line, context.temp_allocator))
	}
	defer curl.slist_free_all(list)

	curl.easy_setopt(h, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(h, .USERAGENT, cstring(USER_AGENT))
	curl.easy_setopt(h, .FOLLOWLOCATION, c.long(1))
	curl.easy_setopt(h, .CONNECTTIMEOUT, c.long(20))
	curl.easy_setopt(h, .TIMEOUT, c.long(120))
	curl.easy_setopt(h, .ACCEPT_ENCODING, cstring("")) // any encoding curl supports
	if list != nil {
		curl.easy_setopt(h, .HTTPHEADER, list)
	}
	if method == .Post {
		curl.easy_setopt(h, .POSTFIELDSIZE, c.long(len(body)))
		curl.easy_setopt(h, .COPYPOSTFIELDS, strings.clone_to_cstring(body, context.temp_allocator))
	}
	curl.easy_setopt(h, .WRITEFUNCTION, write_cb)
	curl.easy_setopt(h, .WRITEDATA, &state)
	curl.easy_setopt(h, .HEADERFUNCTION, header_cb)
	curl.easy_setopt(h, .HEADERDATA, &state)

	res := curl.easy_perform(h)
	status: c.long
	curl.easy_getinfo(h, .RESPONSE_CODE, &status)

	resp.status = int(status)
	resp.body = state.buf[:]
	resp.retry_after = state.retry_after
	if res != .E_OK {
		delete(state.buf)
		resp.body = nil
		return resp, false
	}
	return resp, true
}

// application/x-www-form-urlencoded body from key/value pairs.
form_encode :: proc(pairs: []string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for i := 0; i + 1 < len(pairs); i += 2 {
		if i > 0 {
			strings.write_byte(&b, '&')
		}
		url_escape(&b, pairs[i])
		strings.write_byte(&b, '=')
		url_escape(&b, pairs[i + 1])
	}
	return strings.to_string(b)
}

url_escape :: proc(b: ^strings.Builder, s: string) {
	for ch in transmute([]byte)s {
		switch ch {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '_', '.', '~':
			strings.write_byte(b, ch)
		case:
			fmt.sbprintf(b, "%%%02X", ch)
		}
	}
}

@(private)
Body_State :: struct {
	buf:         [dynamic]byte,
	allocator:   runtime.Allocator,
	retry_after: int,
}

@(private)
write_cb :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, outstream: rawptr) -> c.size_t {
	context = runtime.default_context()
	state := (^Body_State)(outstream)
	n := int(size * nitems)
	append(&state.buf, ..buffer[:n])
	return c.size_t(n)
}

@(private)
header_cb :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, userdata: rawptr) -> c.size_t {
	context = runtime.default_context()
	state := (^Body_State)(userdata)
	n := int(size * nitems)
	line := strings.trim_space(string(buffer[:n]))
	if colon := strings.index_byte(line, ':'); colon > 0 {
		if strings.equal_fold(line[:colon], "Retry-After") {
			if v, ok := strconv.parse_int(strings.trim_space(line[colon + 1:])); ok {
				state.retry_after = v
			}
		}
	}
	return c.size_t(n)
}
