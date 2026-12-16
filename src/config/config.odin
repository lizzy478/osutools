// osutools.ini: GUI settings and the osu! API credentials (client secret
// encrypted with DPAPI). All tools share it, and the grade scan results
// (grades_<id>.json) live next to it, in data_dir().
package config

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"

import osuapi "../osuapi"
import secret "../secret"

INI_NAME        :: "osutools.ini"
KEY_CLIENT_ID   :: "client_id"
KEY_SECRET      :: "client_secret_protected"

exe_dir :: proc(allocator := context.allocator) -> string {
	dir, err := os.get_executable_directory(allocator)
	if err != nil {
		return strings.clone(".", allocator)
	}
	return dir
}

// Why the data folder is where it is.
Data_Place :: enum {
	Exe_Dir,       // next to the program (portable)
	Not_Writable,  // the program's folder can't be written (Program Files, ...): %LOCALAPPDATA%\osutools
	Temp,          // started from a temporary folder, e.g. straight out of the zip: %LOCALAPPDATA%\osutools
}

@(private = "file")
data: struct {
	once:  sync.Once,
	dir:   string,
	place: Data_Place,
}

// The folder osutools keeps its files in: next to the program when that
// folder can be written and is not a temporary one, else
// %LOCALAPPDATA%\osutools. Files found only in the other of the two places
// are copied over once, so moving the program loses nothing.
data_dir :: proc(allocator := context.allocator) -> string {
	sync.once_do(&data.once, find_data_dir)
	return strings.clone(data.dir, allocator)
}

data_place :: proc() -> Data_Place {
	sync.once_do(&data.once, find_data_dir)
	return data.place
}

@(private = "file")
find_data_dir :: proc() {
	context.allocator = runtime.heap_allocator()
	exe := exe_dir()
	fallback := ""
	if local := os.get_env("LOCALAPPDATA", context.temp_allocator); local != "" {
		fallback = strings.concatenate({local, "\\osutools"})
	}
	place := Data_Place.Exe_Dir
	switch {
	case in_temp(exe):       place = .Temp
	case !can_write(exe):    place = .Not_Writable
	}
	if place == .Exe_Dir || fallback == "" {
		data.dir, data.place = exe, place
		if fallback != "" {
			adopt_files(fallback, exe)
		}
		return
	}
	_ = os.make_directory(fallback)
	adopt_files(exe, fallback)
	data.dir, data.place = fallback, place
	delete(exe)
}

@(private = "file")
can_write :: proc(dir: string) -> bool {
	probe := strings.concatenate({dir, "\\osutools-write-test.tmp"}, context.temp_allocator)
	if os.write_entire_file(probe, transmute([]u8)string("x")) != nil {
		return false
	}
	_ = os.remove(probe)
	return true
}

@(private = "file")
in_temp :: proc(dir: string) -> bool {
	for name in ([]string{"TEMP", "TMP"}) {
		t := os.get_env(name, context.temp_allocator)
		if t != "" && strings.has_prefix(strings.to_lower(dir, context.temp_allocator), strings.to_lower(t, context.temp_allocator)) {
			return true
		}
	}
	return false
}

// Copies osutools.ini and grades_*.json from `from` to `to` when `to` has no
// osutools.ini yet (first start at the new place).
@(private = "file")
adopt_files :: proc(from, to: string) {
	if os.exists(strings.concatenate({to, "\\", INI_NAME}, context.temp_allocator)) {
		return
	}
	entries, err := os.read_all_directory_by_path(from, context.temp_allocator)
	if err != nil {
		return
	}
	for e in entries {
		name := e.name
		if name != INI_NAME && !(strings.has_prefix(name, "grades_") && strings.has_suffix(name, ".json")) {
			continue
		}
		bytes, rerr := os.read_entire_file(strings.concatenate({from, "\\", name}, context.temp_allocator), context.temp_allocator)
		if rerr == nil {
			_ = os.write_entire_file(strings.concatenate({to, "\\", name}, context.temp_allocator), bytes)
		}
	}
}

ini_path :: proc(allocator := context.allocator) -> string {
	dir := data_dir(context.temp_allocator)
	return strings.concatenate({dir, "\\", INI_NAME}, allocator)
}

// key=value lines; values and keys point into the temp allocator.
read_ini :: proc(path: string) -> (values: map[string]string, ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return
	}
	values = make(map[string]string, 64, context.temp_allocator)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if eq := strings.index_byte(line, '='); eq > 0 {
			values[strings.trim_space(line[:eq])] = strings.trim_space(line[eq + 1:])
		}
	}
	return values, true
}

// Credentials saved by osutools.exe ("API access..." dialog) in osutools.ini.
load_credentials :: proc(allocator := context.allocator) -> (id, client_secret: string, ok: bool) {
	if values, found := read_ini(ini_path(context.temp_allocator)); found {
		cid, enc := values[KEY_CLIENT_ID], values[KEY_SECRET]
		if cid != "" && enc != "" {
			if plain, dec_ok := secret.unprotect(enc, allocator); dec_ok {
				return strings.clone(cid, allocator), plain, true
			}
		}
	}
	return
}

// Asks the osu! API for a token with these credentials.
test_credentials :: proc(id, client_secret: string) -> (err: osuapi.Error, http_status: int) {
	client := osuapi.Client{client_id = id, client_secret = client_secret, requests_per_minute = 60}
	defer osuapi.destroy(&client)
	err = osuapi.authenticate(&client)
	return err, client.last_status
}
