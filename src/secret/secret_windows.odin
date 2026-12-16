// Encrypts small secrets (the osu! client secret) for storing in a config
// file, with Windows DPAPI: the key belongs to the current Windows user, so
// a copied config file is useless on another account or PC.
package secret

import "core:encoding/base64"
import win "core:sys/windows"

foreign import crypt32 "system:Crypt32.lib"

@(private)
CRYPTPROTECT_UI_FORBIDDEN :: 0x1

@(private)
ENTROPY :: "osutools"

@(default_calling_convention = "system", private)
foreign crypt32 {
	CryptProtectData :: proc(data_in: ^win.CRYPTOAPI_BLOB, description: win.LPCWSTR, entropy: ^win.CRYPTOAPI_BLOB, reserved: rawptr, prompt: rawptr, flags: win.DWORD, data_out: ^win.CRYPTOAPI_BLOB) -> win.BOOL ---
	CryptUnprotectData :: proc(data_in: ^win.CRYPTOAPI_BLOB, description: ^win.LPWSTR, entropy: ^win.CRYPTOAPI_BLOB, reserved: rawptr, prompt: rawptr, flags: win.DWORD, data_out: ^win.CRYPTOAPI_BLOB) -> win.BOOL ---
}

@(private)
blob :: proc(s: string) -> win.CRYPTOAPI_BLOB {
	return {cbData = win.DWORD(len(s)), pbData = raw_data(s)}
}

// Returns the encrypted text as base64.
protect :: proc(plain: string, allocator := context.allocator) -> (encoded: string, ok: bool) {
	input, entropy := blob(plain), blob(ENTROPY)
	out: win.CRYPTOAPI_BLOB
	if !CryptProtectData(&input, nil, &entropy, nil, nil, CRYPTOAPI_UI_FORBIDDEN_FLAGS, &out) {
		return
	}
	defer win.LocalFree(out.pbData)
	enc, err := base64.encode(out.pbData[:out.cbData], allocator = allocator)
	return enc, err == nil
}

// Reverses protect. Fails for data from another Windows user or PC.
unprotect :: proc(encoded: string, allocator := context.allocator) -> (plain: string, ok: bool) {
	raw, err := base64.decode(encoded, allocator = context.temp_allocator)
	if err != nil || len(raw) == 0 {
		return
	}
	input, entropy := win.CRYPTOAPI_BLOB{cbData = win.DWORD(len(raw)), pbData = raw_data(raw)}, blob(ENTROPY)
	out: win.CRYPTOAPI_BLOB
	if !CryptUnprotectData(&input, nil, &entropy, nil, nil, CRYPTOAPI_UI_FORBIDDEN_FLAGS, &out) {
		return
	}
	defer win.LocalFree(out.pbData)
	return string(out.pbData[:out.cbData]) == "" ? "" : clone_bytes(out.pbData[:out.cbData], allocator), true
}

@(private)
CRYPTOAPI_UI_FORBIDDEN_FLAGS :: win.DWORD(CRYPTPROTECT_UI_FORBIDDEN)

@(private)
clone_bytes :: proc(b: []u8, allocator := context.allocator) -> string {
	c := make([]u8, len(b), allocator)
	copy(c, b)
	return string(c)
}
