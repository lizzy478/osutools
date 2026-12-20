package osuclean

import "core:os"
import "core:strings"
import win "core:sys/windows"

foreign import kernel32_locate "system:Kernel32.lib"

@(default_calling_convention = "system", private = "file")
foreign kernel32_locate {
	GetLogicalDrives :: proc() -> win.DWORD ---
	GetDriveTypeW :: proc(root: win.LPCWSTR) -> win.UINT ---
}

@(private = "file")
DRIVE_FIXED :: 3

// The osu!stable installs on this computer, most likely first, each once:
// the running osu!, the one Windows knows from osu!'s registrations (file
// types .osz/.osk/.osr, osu:// links, the uninstall entry), the default
// place %LOCALAPPDATA%\osu!, and "osu!" or "Games\osu!" at a drive's root.
// Each holds an osu!.exe; osu!lazer folders are left out. Temp allocated.
stable_installs :: proc() -> []string {
	list := make([dynamic]string, context.temp_allocator)
	add :: proc(list: ^[dynamic]string, path: string) {
		dir := strings.trim_right(path, "\\/")
		if dir == "" || strings.contains(strings.to_lower(dir, context.temp_allocator), "osulazer") {
			return
		}
		if !os.is_file(strings.concatenate({dir, "\\osu!.exe"}, context.temp_allocator)) {
			return
		}
		for d in list {
			if strings.equal_fold(d, dir) {
				return
			}
		}
		append(list, strings.clone(dir, context.temp_allocator))
	}

	if exe, ok := running_stable_exe(); ok {
		add(&list, exe_dir(exe))
	}
	for key in ([]string{"osustable.File.osz\\shell\\open\\command", "osustable.Uri.osu\\Shell\\Open\\Command", "osustable.File.osk\\shell\\open\\command", "osustable.File.osr\\shell\\open\\command"}) {
		if cmd, ok := reg_string(win.HKEY_CLASSES_ROOT, key, ""); ok {
			add(&list, exe_dir(command_exe(cmd)))
		}
	}
	for icon in uninstall_icons() {
		add(&list, exe_dir(command_exe(icon)))
	}
	if local := os.get_env("LOCALAPPDATA", context.temp_allocator); local != "" {
		add(&list, strings.concatenate({local, "\\osu!"}, context.temp_allocator))
	}
	drives := GetLogicalDrives()
	for i in u32(2) ..< 26 { // C: to Z:
		if drives & (1 << i) == 0 {
			continue
		}
		root := [3]u8{'A' + u8(i), ':', '\\'}
		r := string(root[:])
		if GetDriveTypeW(win.utf8_to_wstring(r, context.temp_allocator)) != DRIVE_FIXED {
			continue // no network drives or card readers: they may be slow to answer
		}
		for sub in ([]string{"osu!", "Games\\osu!"}) {
			add(&list, strings.concatenate({r, sub}, context.temp_allocator))
		}
	}
	return list[:]
}

// The Songs folder of an install: BeatmapDirectory from its
// osu!.<user>.cfg if set (relative to the install or absolute), else Songs.
songs_of_install :: proc(root: string, allocator := context.allocator) -> string {
	songs := "Songs"
	if infos, err := os.read_all_directory_by_path(root, context.temp_allocator); err == nil {
		for info in infos {
			name := strings.to_lower(info.name, context.temp_allocator)
			if info.type != .Regular || !strings.has_prefix(name, "osu!.") || !strings.has_suffix(name, ".cfg") {
				continue
			}
			if dir, found := read_cfg_value(info.fullpath, "BeatmapDirectory"); found && dir != "" {
				songs = dir
				break
			}
		}
	}
	if os.is_absolute_path(songs) {
		return strings.clone(strings.trim_right(songs, "\\/"), allocator)
	}
	return strings.concatenate({root, "\\", strings.trim_right(songs, "\\/")}, allocator)
}

// "C:\osu!\osu!.exe" "%1"  or  C:\osu!\osu!.exe,1  ->  C:\osu!\osu!.exe
@(private = "file")
command_exe :: proc(cmd: string) -> string {
	s := strings.trim_space(cmd)
	if strings.has_prefix(s, "\"") {
		if end := strings.index_byte(s[1:], '"'); end >= 0 {
			return s[1:][:end]
		}
		return s[1:]
	}
	if i := strings.index(strings.to_lower(s, context.temp_allocator), ".exe"); i >= 0 {
		return s[:i + 4]
	}
	return s
}

@(private = "file")
exe_dir :: proc(exe: string) -> string {
	if !strings.has_suffix(strings.to_lower(exe, context.temp_allocator), "osu!.exe") {
		return ""
	}
	i := strings.last_index_any(exe, "\\/")
	if i <= 0 {
		return ""
	}
	return exe[:i]
}

// A string value from the registry (temp allocated).
@(private = "file")
reg_string :: proc(root: win.HKEY, key, value: string) -> (s: string, ok: bool) {
	k := win.utf8_to_wstring(key, context.temp_allocator)
	v := value != "" ? win.utf8_to_wstring(value, context.temp_allocator) : nil
	size: win.DWORD
	rflags: win.DWORD = win.RRF_RT_REG_SZ | win.RRF_RT_REG_EXPAND_SZ
	if win.RegGetValueW(root, k, v, rflags, nil, nil, &size) != 0 || size < 2 {
		return
	}
	buf := make([]u16, size / 2 + 1, context.temp_allocator)
	if win.RegGetValueW(root, k, v, rflags, nil, raw_data(buf), &size) != 0 {
		return
	}
	str, err := win.wstring_to_utf8(win.wstring(raw_data(buf)), -1, context.temp_allocator)
	return str, err == nil && str != ""
}

// DisplayIcon of the uninstall entries named "osu!" (the osu!stable installer's)
@(private = "file")
uninstall_icons :: proc() -> []string {
	icons := make([dynamic]string, context.temp_allocator)
	UNINSTALL :: "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall"
	Place :: struct {
		root: win.HKEY,
		sam:  win.REGSAM,
	}
	for p in ([]Place{{win.HKEY_CURRENT_USER, 0}, {win.HKEY_LOCAL_MACHINE, win.KEY_WOW64_64KEY}, {win.HKEY_LOCAL_MACHINE, win.KEY_WOW64_32KEY}}) {
		h: win.HKEY
		if win.RegOpenKeyExW(p.root, win.L(UNINSTALL), 0, win.KEY_READ | p.sam, &h) != 0 {
			continue
		}
		defer win.RegCloseKey(h)
		name: [256]u16
		for i: win.DWORD = 0; ; i += 1 {
			n := win.DWORD(len(name))
			if win.RegEnumKeyExW(h, i, &name[0], &n, nil, nil, nil, nil) != 0 {
				break
			}
			sub, _ := win.wstring_to_utf8(win.wstring(&name[0]), int(n), context.temp_allocator)
			if shown, ok := reg_string(h, sub, "DisplayName"); ok && shown == "osu!" {
				if icon, iok := reg_string(h, sub, "DisplayIcon"); iok {
					append(&icons, icon)
				}
			}
		}
	}
	return icons[:]
}
