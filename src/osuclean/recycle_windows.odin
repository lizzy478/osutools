package osuclean

import "core:strings"
import win32 "core:sys/windows"

foreign import shell32 "system:Shell32.lib"
foreign import kernel32_rb "system:Kernel32.lib"

@(private = "file")
SHQUERYRBINFO :: struct {
	cbSize:      win32.DWORD,
	i64Size:     i64,
	i64NumItems: i64,
}

@(default_calling_convention = "system", private = "file")
foreign shell32 {
	SHQueryRecycleBinW :: proc(pszRootPath: win32.LPCWSTR, pSHQueryRBInfo: ^SHQUERYRBINFO) -> win32.HRESULT ---
}

@(default_calling_convention = "system", private = "file")
foreign kernel32_rb {
	GetVolumePathNameW :: proc(lpszFileName: win32.LPCWSTR, lpszVolumePathName: win32.LPWSTR, cchBufferLength: win32.DWORD) -> win32.BOOL ---
	GetVolumeNameForVolumeMountPointW :: proc(lpszVolumeMountPoint: win32.LPCWSTR, lpszVolumeName: win32.LPWSTR, cchBufferLength: win32.DWORD) -> win32.BOOL ---
	GetDriveTypeW :: proc(lpRootPathName: win32.LPCWSTR) -> win32.UINT ---
	GetDiskFreeSpaceExW :: proc(lpDirectoryName: win32.LPCWSTR, lpFreeBytesAvailableToCaller, lpTotalNumberOfBytes, lpTotalNumberOfFreeBytes: ^win32.ULARGE_INTEGER) -> win32.BOOL ---
	GetDiskFreeSpaceW :: proc(lpRootPathName: win32.LPCWSTR, lpSectorsPerCluster, lpBytesPerSector, lpNumberOfFreeClusters, lpTotalNumberOfClusters: ^win32.DWORD) -> win32.BOOL ---
}

@(private = "file") DRIVE_REMOVABLE :: 2
@(private = "file") DRIVE_REMOTE    :: 4
@(private = "file") DRIVE_CDROM     :: 5
@(private = "file") DRIVE_RAMDISK   :: 6

// Moves files or folders to the Recycle Bin in one shell operation.
// Returns false if the shell reported an error or the user aborted.
//
// No confirmation and no error dialogs, but Windows still warns before it
// deletes anything permanently (too big for the Recycle Bin, or the bin is
// off for that drive): the callers check the bin beforehand, this is only the
// last safety net. Answering "No" there counts as a failure.
recycle_paths :: proc(paths: []string) -> bool {
	if len(paths) == 0 {
		return true
	}
	// pFrom is a list of NUL-terminated paths, ended by an extra NUL
	buf: [dynamic]u16
	buf.allocator = context.temp_allocator
	for p in paths {
		w := win32.utf8_to_utf16(p, context.temp_allocator)
		append(&buf, ..w)
		append(&buf, 0)
	}
	append(&buf, 0)

	flags := win32.FOF_ALLOWUNDO | win32.FOF_SILENT | win32.FOF_NOCONFIRMATION | win32.FOF_NOERRORUI | win32.FOF_NOCONFIRMMKDIR | win32.FOF_WANTNUKEWARNING
	op := win32.SHFILEOPSTRUCTW {
		wFunc  = win32.FO_DELETE,
		pFrom  = cstring16(raw_data(buf)),
		fFlags = win32.FILEOP_FLAGS(flags),
	}
	res := win32.SHFileOperationW(&op)
	return res == 0 && !bool(op.fAnyOperationsAborted)
}

// The Recycle Bin of the drive a path is on.
Bin_Info :: struct {
	root:    string, // volume root, e.g. "D:\"
	known:   bool,   // the bin's settings were found (registry or policy)
	off:     bool,   // "Don't move files to the Recycle Bin" is set for this drive (or by policy)
	no_bin:  bool,   // the drive has no Recycle Bin at all (USB stick, network drive, ...)
	policy:  bool,   // a group policy decides (set by an administrator)
	max:     i64,    // maximum size in bytes
	used:    i64,    // bytes in the bin right now
	cluster: i64,    // allocation unit of the drive; the bin counts whole clusters
}

@(private = "file")
POLICY_KEY :: `Software\Microsoft\Windows\CurrentVersion\Policies\Explorer`

// Reads the Recycle Bin settings of the drive `path` is on:
// - removable, network, CD and RAM drives have no Recycle Bin: Windows
//   always deletes there permanently;
// - group policies (HKLM before HKCU, ...\Policies\Explorer): NoRecycleFiles
//   turns the bin off everywhere, RecycleBinSize sets its size in percent of
//   the drive; both override the user's own settings;
// - otherwise Windows keeps them per volume in
//   HKCU\...\Explorer\BitBucket\Volume\{volume GUID}: MaxCapacity (MB) and
//   NukeOnDelete.
// Allocates `root` with `allocator`.
bin_info :: proc(path: string, allocator := context.allocator) -> (info: Bin_Info) {
	info.cluster = 4096
	wpath := win32.utf8_to_wstring(path, context.temp_allocator)
	root_buf: [300]u16
	if !GetVolumePathNameW(wpath, &root_buf[0], len(root_buf)) {
		return
	}
	root_w := win32.LPCWSTR(&root_buf[0])
	root, _ := win32.wstring_to_utf8(win32.wstring(&root_buf[0]), -1, allocator)
	info.root = root

	spc, bps, free_c, total_c: win32.DWORD
	if GetDiskFreeSpaceW(root_w, &spc, &bps, &free_c, &total_c) && spc > 0 && bps > 0 {
		info.cluster = i64(spc) * i64(bps)
	}

	switch GetDriveTypeW(root_w) {
	case DRIVE_REMOVABLE, DRIVE_REMOTE, DRIVE_CDROM, DRIVE_RAMDISK:
		info.no_bin = true
		info.known = true
		return
	}
	info.used, _ = bin_used(info.root)

	// group policies win over the user's own settings
	for hive in ([]win32.HKEY{win32.HKEY_LOCAL_MACHINE, win32.HKEY_CURRENT_USER}) {
		if v, ok := reg_dword(hive, POLICY_KEY, "NoRecycleFiles"); ok && v != 0 {
			info.known, info.off, info.policy = true, true, true
			return
		}
	}
	for hive in ([]win32.HKEY{win32.HKEY_LOCAL_MACHINE, win32.HKEY_CURRENT_USER}) {
		if pct, ok := reg_dword(hive, POLICY_KEY, "RecycleBinSize"); ok {
			total: win32.ULARGE_INTEGER
			if GetDiskFreeSpaceExW(root_w, nil, &total, nil) {
				info.known, info.policy = true, true
				info.max = i64(u64(total) / 100 * u64(min(pct, 100)))
				return
			}
		}
	}

	vol_buf: [64]u16
	if !GetVolumeNameForVolumeMountPointW(root_w, &vol_buf[0], len(vol_buf)) {
		return
	}
	vol, _ := win32.wstring_to_utf8(win32.wstring(&vol_buf[0]), -1, context.temp_allocator)
	// "\\?\Volume{0df94ff0-...}\" -> "{0df94ff0-...}"
	open := strings.index_byte(vol, '{')
	close := strings.index_byte(vol, '}')
	if open < 0 || close < open {
		return
	}
	key := strings.concatenate({`Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket\Volume\`, vol[open:close + 1]}, context.temp_allocator)
	max_mb, max_ok := reg_dword(win32.HKEY_CURRENT_USER, key, "MaxCapacity")
	nuke, _ := reg_dword(win32.HKEY_CURRENT_USER, key, "NukeOnDelete")
	if !max_ok {
		return
	}
	info.known = true
	info.max = i64(max_mb) * 1024 * 1024
	info.off = nuke != 0
	return
}

// Bytes in the Recycle Bin of a drive right now.
bin_used :: proc(root: string) -> (used: i64, ok: bool) {
	q := SHQUERYRBINFO{cbSize = size_of(SHQUERYRBINFO)}
	if SHQueryRecycleBinW(win32.utf8_to_wstring(root, context.temp_allocator), &q) != 0 {
		return
	}
	return q.i64Size, true
}

@(private = "file")
reg_dword :: proc(hive: win32.HKEY, key, name: string) -> (value: u32, ok: bool) {
	size := win32.DWORD(size_of(value))
	res := win32.RegGetValueW(
		hive,
		win32.utf8_to_wstring(key, context.temp_allocator),
		win32.utf8_to_wstring(name, context.temp_allocator),
		win32.RRF_RT_REG_DWORD,
		nil,
		&value,
		&size,
	)
	return value, res == 0
}

// Size of a file without opening it (an open makes the virus scanner look at
// it). ok is false when it does not exist or is a directory.
file_size :: proc(path: string) -> (size: i64, ok: bool) {
	data: win32.WIN32_FILE_ATTRIBUTE_DATA
	w := win32.utf8_to_wstring(long_path(path), context.temp_allocator)
	if !win32.GetFileAttributesExW(w, win32.GetFileExInfoStandard, &data) {
		return
	}
	if data.dwFileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY != 0 {
		return
	}
	return i64(data.nFileSizeHigh) << 32 | i64(data.nFileSizeLow), true
}

// Last write time of a file or folder (100 ns ticks), 0 if it does not exist.
// A folder's time changes when entries are added, removed or renamed in it.
last_write :: proc(path: string) -> i64 {
	data: win32.WIN32_FILE_ATTRIBUTE_DATA
	w := win32.utf8_to_wstring(long_path(path), context.temp_allocator)
	if !win32.GetFileAttributesExW(w, win32.GetFileExInfoStandard, &data) {
		return 0
	}
	t := data.ftLastWriteTime
	return i64(t.dwHighDateTime) << 32 | i64(t.dwLowDateTime)
}
