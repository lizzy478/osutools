package osuclean

import "core:strings"
import win "core:sys/windows"

// One entry of a directory listing.
Dir_Entry :: struct {
	name:   string,
	is_dir: bool,
	size:   i64,
}

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	FindFirstFileExW :: proc(lpFileName: win.LPCWSTR, fInfoLevelId: i32, lpFindFileData: ^win.WIN32_FIND_DATAW, fSearchOp: i32, lpSearchFilter: rawptr, dwAdditionalFlags: win.DWORD) -> win.HANDLE ---
}

@(private = "file")
FIND_EX_INFO_BASIC :: 1 // skip the 8.3 short names
@(private = "file")
FIND_EX_SEARCH_NAME_MATCH :: 0
@(private = "file")
FIND_FIRST_EX_LARGE_FETCH :: 2

// Lists a directory without opening its entries. os.read_all_directory_by_path
// opens every file to read its file id, and each open makes the virus scanner
// check the file: on a Songs folder with ~300k files that alone took minutes.
// Symlinks, junctions and other reparse points are left out (never followed
// or deleted). Entries are allocated with `allocator`.
list_dir :: proc(dir: string, allocator := context.temp_allocator) -> (entries: [dynamic]Dir_Entry, ok: bool) {
	entries = make([dynamic]Dir_Entry, allocator)
	pattern := win.utf8_to_wstring(strings.concatenate({long_path(dir), "\\*"}, context.temp_allocator), context.temp_allocator)
	fd: win.WIN32_FIND_DATAW
	h := FindFirstFileExW(pattern, FIND_EX_INFO_BASIC, &fd, FIND_EX_SEARCH_NAME_MATCH, nil, FIND_FIRST_EX_LARGE_FETCH)
	if h == win.INVALID_HANDLE_VALUE {
		// an empty directory still has "." and "..": failing here means it can't be read
		return entries, false
	}
	defer win.FindClose(h)
	for {
		name, err := win.wstring_to_utf8(win.wstring(&fd.cFileName[0]), -1, allocator)
		if err == nil && name != "." && name != ".." && fd.dwFileAttributes & win.FILE_ATTRIBUTE_REPARSE_POINT == 0 {
			append(&entries, Dir_Entry {
				name   = name,
				is_dir = fd.dwFileAttributes & win.FILE_ATTRIBUTE_DIRECTORY != 0,
				size   = i64(fd.nFileSizeHigh) << 32 | i64(fd.nFileSizeLow),
			})
		}
		if !win.FindNextFileW(h, &fd) {
			break
		}
	}
	return entries, win.GetLastError() == win.ERROR_NO_MORE_FILES
}

// Absolute paths longer than MAX_PATH need the \\?\ prefix (and backslashes only).
@(private)
long_path :: proc(path: string) -> string {
	p, _ := strings.replace_all(path, "/", "\\", context.temp_allocator)
	if len(p) < 240 || strings.has_prefix(p, "\\\\?\\") {
		return p
	}
	if strings.has_prefix(p, "\\\\") {
		return strings.concatenate({"\\\\?\\UNC\\", p[2:]}, context.temp_allocator)
	}
	if len(p) >= 3 && p[1] == ':' && p[2] == '\\' {
		return strings.concatenate({"\\\\?\\", p}, context.temp_allocator)
	}
	return p
}

// How many files in `dir` end in .osz (downloaded sets osu! has not imported
// yet, in a Songs folder). Asks Windows for *.osz only: quick even next to
// tens of thousands of folders.
count_osz :: proc(dir: string) -> int {
	pattern := win.utf8_to_wstring(long_path(strings.concatenate({strings.trim_right(dir, "\\/"), "\\*.osz"}, context.temp_allocator)), context.temp_allocator)
	data: win.WIN32_FIND_DATAW
	h := win.FindFirstFileW(pattern, &data)
	if h == win.INVALID_HANDLE_VALUE {
		return 0
	}
	defer win.FindClose(h)
	n := 0
	for {
		if data.dwFileAttributes & win.FILE_ATTRIBUTE_DIRECTORY == 0 {
			n += 1
		}
		if !win.FindNextFileW(h, &data) {
			break
		}
	}
	return n
}
