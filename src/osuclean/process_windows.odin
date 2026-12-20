package osuclean

import "core:strings"
import win "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system", private = "file")
foreign kernel32 {
	QueryFullProcessImageNameW :: proc(process: win.HANDLE, flags: win.DWORD, name: win.LPWSTR, size: ^win.DWORD) -> win.BOOL ---
}

// True if an osu!stable osu!.exe is running. With `install` (the stable
// folder) only that installation counts; osu!lazer also runs as osu!.exe,
// from %LOCALAPPDATA%\osulazer, and is ignored. A process whose path can't
// be read counts as running, to stay on the safe side.
osu_stable_running :: proc(install: string) -> bool {
	snap := win.CreateToolhelp32Snapshot(win.TH32CS_SNAPPROCESS, 0)
	if snap == win.INVALID_HANDLE_VALUE {
		return false
	}
	defer win.CloseHandle(snap)

	entry := win.PROCESSENTRY32W{dwSize = size_of(win.PROCESSENTRY32W)}
	for ok := win.Process32FirstW(snap, &entry); ok; ok = win.Process32NextW(snap, &entry) {
		name, _ := win.wstring_to_utf8(cstring16(&entry.szExeFile[0]), -1, context.temp_allocator)
		if !strings.equal_fold(name, "osu!.exe") {
			continue
		}
		path, known := process_path(entry.th32ProcessID)
		if !known {
			return true
		}
		lower := strings.to_lower(path, context.temp_allocator)
		if strings.contains(lower, "osulazer") {
			continue
		}
		if install == "" {
			return true
		}
		dir := path[:max(strings.last_index_byte(path, '\\'), 0)]
		if strings.equal_fold(strings.trim_right(dir, "\\"), strings.trim_right(install, "\\/")) {
			return true
		}
	}
	return false
}

// The program path of a running osu!stable (not lazer), if one runs.
running_stable_exe :: proc() -> (path: string, ok: bool) {
	snap := win.CreateToolhelp32Snapshot(win.TH32CS_SNAPPROCESS, 0)
	if snap == win.INVALID_HANDLE_VALUE {
		return
	}
	defer win.CloseHandle(snap)
	entry := win.PROCESSENTRY32W{dwSize = size_of(win.PROCESSENTRY32W)}
	for more := win.Process32FirstW(snap, &entry); more; more = win.Process32NextW(snap, &entry) {
		name, _ := win.wstring_to_utf8(cstring16(&entry.szExeFile[0]), -1, context.temp_allocator)
		if !strings.equal_fold(name, "osu!.exe") {
			continue
		}
		if p, known := process_path(entry.th32ProcessID); known && !strings.contains(strings.to_lower(p, context.temp_allocator), "osulazer") {
			return p, true
		}
	}
	return
}

@(private = "file")
process_path :: proc(pid: win.DWORD) -> (path: string, ok: bool) {
	h := win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if h == nil {
		return
	}
	defer win.CloseHandle(h)
	buf: [1024]u16
	n := win.DWORD(len(buf))
	if !QueryFullProcessImageNameW(h, 0, &buf[0], &n) {
		return
	}
	p, err := win.wstring_to_utf8(cstring16(&buf[0]), int(n), context.temp_allocator)
	return p, err == nil
}
