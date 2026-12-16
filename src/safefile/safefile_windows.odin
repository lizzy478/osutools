// Replaces one of osu!'s own files (collection.db, osu!.db) without
// ever leaving it half written:
//   1. the new content is written to osutools' data folder and read back,
//      and the caller checks that it parses to what it meant to write;
//   2. right before the swap: osu! must be closed and the original must be
//      unchanged since it was read;
//   3. the original is copied to the backup folder (dated, never overwritten);
//   4. the new content goes next to the original as a temporary file, is read
//      back, and only then takes the original's place in one rename.
package safefile

import "core:bytes"
import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"

import osuclean "../osuclean"

Error :: enum {
	None,
	Osu_Running,       // osu! would overwrite the file when it exits
	Changed_Meanwhile, // the original changed after it was read: read it again
	Write_Failed,      // the work copy in the data folder
	Verify_Failed,     // a copy did not read back as written
	Backup_Failed,
	Replace_Failed,
}

// What the original looked like when it was read: size and last write time.
// exists = false for a file that is not there yet.
Stamp :: struct {
	exists: bool,
	size:   i64,
	time:   i64,
}

stamp :: proc(path: string) -> Stamp {
	if !os.is_file(path) {
		return {}
	}
	size, _ := osuclean.file_size(path)
	return {exists = true, size = size, time = osuclean.last_write(path)}
}

// Checks the read-back work copy, e.g. that it parses to what was meant.
Verify_Proc :: #type proc(data: []byte, user: rawptr) -> bool

// Replaces `target` with `data`. `before` is the original's stamp from when
// it was read. `osu_root` is the osu! folder (for the running check; "" =
// any osu!.exe). Returns where the backup went ("" if there was no original).
replace :: proc(
	target: string,
	data: []byte,
	before: Stamp,
	work_dir, backup_dir: string,
	osu_root: string,
	verify: Verify_Proc,
	user: rawptr,
	allocator := context.allocator,
) -> (backup: string, err: Error) {
	name := os.base(target)

	// 1. work copy in osutools' data folder
	work := fmt.tprintf("%s\\%s.new", work_dir, name)
	if os.write_entire_file(work, data) != nil {
		return "", .Write_Failed
	}
	defer os.remove(work)
	if !reads_back(work, data) {
		return "", .Verify_Failed
	}
	if verify != nil {
		back, rerr := os.read_entire_file(work, context.temp_allocator)
		if rerr != nil || !verify(back, user) {
			return "", .Verify_Failed
		}
	}

	// 2. last checks right before touching the original
	if osuclean.osu_stable_running(osu_root) {
		return "", .Osu_Running
	}
	if stamp(target) != before {
		return "", .Changed_Meanwhile
	}

	// 3. backup
	if before.exists {
		os.make_directory_all(backup_dir)
		dot := strings.last_index_byte(name, '.')
		stem, ext := name, ""
		if dot > 0 {
			stem, ext = name[:dot], name[dot:]
		}
		backup = fmt.aprintf("%s\\%s %s%s", backup_dir, stem, now_stamp(), ext, allocator = allocator)
		if !win.CopyFileW(wide(target), wide(backup), true) { // true: never overwrite a backup
			delete(backup, allocator)
			return "", .Backup_Failed
		}
	}

	// 4. temporary file next to the original, then one rename
	tmp := fmt.tprintf("%s.osutools-tmp", target)
	if os.write_entire_file(tmp, data) != nil {
		return backup, .Replace_Failed
	}
	if !reads_back(tmp, data) {
		os.remove(tmp)
		return backup, .Verify_Failed
	}
	if !win.MoveFileExW(wide(tmp), wide(target), win.MOVEFILE_REPLACE_EXISTING | win.MOVEFILE_WRITE_THROUGH) {
		os.remove(tmp)
		return backup, .Replace_Failed
	}
	if !reads_back(target, data) {
		return backup, .Verify_Failed // the backup holds the original
	}
	return backup, .None
}

// "2026-12-14 16-46-21" on the user's clock (not UTC), for backup names.
now_stamp :: proc(allocator := context.temp_allocator) -> string {
	st: win.SYSTEMTIME
	GetLocalTime(&st)
	return fmt.aprintf("%d-%02d-%02d %02d-%02d-%02d", st.year, st.month, st.day, st.hour, st.minute, st.second, allocator = allocator)
}

@(private)
reads_back :: proc(path: string, data: []byte) -> bool {
	back, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil && bytes.equal(back, data)
}

@(private)
wide :: proc(s: string) -> win.LPCWSTR {
	return win.utf8_to_wstring(s, context.temp_allocator)
}

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system", private)
foreign kernel32 {
	GetLocalTime :: proc(lpSystemTime: ^win.SYSTEMTIME) ---
}
