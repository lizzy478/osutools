package main

import "core:c"
import "core:os"
import "core:slice"
import rl "vendor:raylib"

// raylib fonts only contain the glyphs they were built with, and a full CJK
// font would be a huge atlas. So the UI font is rebuilt whenever text with
// new characters shows up (folder names), pulling each glyph from a font that
// has it: Segoe UI for Latin, Yu Gothic for Japanese/Chinese, Malgun Gothic
// for Hangul.

FONT_SIZE :: 18

@(private = "file")
Font_Source :: enum {
	Latin,
	Cjk,
	Hangul,
}

@(private = "file")
FONT_FILES := [Font_Source]string {
	.Latin  = `C:\Windows\Fonts\segoeui.ttf`,
	.Cjk    = `C:\Windows\Fonts\YuGothM.ttc`,
	.Hangul = `C:\Windows\Fonts\malgun.ttf`,
}

Ui_Font :: struct {
	font:  rl.Font,
	built: bool,
	seen:  map[rune]bool,
	dirty: bool,
	data:  [Font_Source][]byte,
}

ui_font_init :: proc(f: ^Ui_Font) {
	for path, src in FONT_FILES {
		if data, err := os.read_entire_file(path, context.allocator); err == nil {
			if ttc_to_ttf(data) {
				f.data[src] = data
			} else {
				delete(data)
			}
		}
	}
	for r in rune(32) ..= 255 {
		if r < 127 || r >= 160 { // skip DEL and the C1 control range
			f.seen[r] = true
		}
	}
	for r in "–—…·•“”‘’→←" {
		f.seen[r] = true
	}
	f.dirty = true
	ui_font_update(f)
}

// Registers the characters of `text`; new ones trigger a rebuild on the next
// ui_font_update.
ui_font_note :: proc(f: ^Ui_Font, text: string) {
	for r in text {
		if r >= 32 && !(r in f.seen) {
			f.seen[r] = true
			f.dirty = true
		}
	}
}

ui_font_update :: proc(f: ^Ui_Font) {
	if !f.dirty {
		return
	}
	f.dirty = false

	groups: [Font_Source][dynamic]rune
	defer for g in groups {
		delete(g)
	}
	for r in f.seen {
		src := source_for(f, r)
		append(&groups[src], r)
	}

	all_glyphs: [dynamic]rl.GlyphInfo
	defer delete(all_glyphs)
	parts: [dynamic][^]rl.GlyphInfo
	defer delete(parts)

	for &cps, src in groups {
		data := f.data[src]
		if len(cps) == 0 || len(data) == 0 {
			continue
		}
		slice.sort(cps[:])
		count: c.int
		glyphs := rl.LoadFontData(raw_data(data), c.int(len(data)), FONT_SIZE, raw_data(cps), c.int(len(cps)), .DEFAULT, &count)
		if glyphs == nil {
			continue
		}
		append(&all_glyphs, ..glyphs[:count])
		append(&parts, glyphs)
	}
	if len(all_glyphs) == 0 {
		return // no font files at all: keep raylib's default font
	}

	// the font takes ownership of the glyph images; only the arrays are freed
	n := len(all_glyphs)
	glyphs := ([^]rl.GlyphInfo)(rl.MemAlloc(c.uint(n * size_of(rl.GlyphInfo))))
	copy(glyphs[:n], all_glyphs[:])
	for p in parts {
		rl.MemFree(p)
	}

	recs: [^]rl.Rectangle
	atlas := rl.GenImageFontAtlas(glyphs, &recs, c.int(n), FONT_SIZE, 2, 0)
	new_font := rl.Font {
		baseSize     = FONT_SIZE,
		glyphCount   = c.int(n),
		glyphPadding = 2,
		texture      = rl.LoadTextureFromImage(atlas),
		recs         = recs,
		glyphs       = glyphs,
	}
	rl.UnloadImage(atlas)
	rl.SetTextureFilter(new_font.texture, .BILINEAR)

	if f.built {
		rl.UnloadFont(f.font)
	}
	f.font = new_font
	f.built = true
	rl.GuiSetFont(f.font)
}

ui_font_destroy :: proc(f: ^Ui_Font) {
	if f.built {
		rl.UnloadFont(f.font)
	}
	for d in f.data {
		delete(d)
	}
	delete(f.seen)
}

@(private = "file")
source_for :: proc(f: ^Ui_Font, r: rune) -> Font_Source {
	src: Font_Source
	switch r {
	case 0x1100 ..= 0x11FF, 0x3130 ..= 0x318F, 0xAC00 ..= 0xD7AF:
		src = .Hangul
	case 0x0000 ..= 0x24FF:
		src = .Latin // Latin, Greek, Cyrillic, punctuation, arrows, symbols
	case:
		src = .Cjk
	}
	if len(f.data[src]) == 0 {
		// font missing on this system: try the others
		for d, other in f.data {
			if len(d) > 0 {
				return other
			}
		}
	}
	return src
}

// raylib (stb_truetype at offset 0) can't read .ttc collections. The tables of
// the first font in a collection use absolute file offsets, so moving just its
// table directory to the start of the file turns the buffer into a valid .ttf.
// The bytes overwritten are only the collection header and directory.
@(private = "file")
ttc_to_ttf :: proc(data: []byte) -> bool {
	if len(data) < 16 || string(data[:4]) != "ttcf" {
		return true // already a plain font
	}
	be32 :: proc(b: []byte, at: int) -> int {
		return int(b[at]) << 24 | int(b[at + 1]) << 16 | int(b[at + 2]) << 8 | int(b[at + 3])
	}
	offset := be32(data, 12) // first font
	if offset + 12 > len(data) {
		return false
	}
	num_tables := int(data[offset + 4]) << 8 | int(data[offset + 5])
	dir_len := 12 + 16 * num_tables
	if offset + dir_len > len(data) {
		return false
	}
	copy(data[:dir_len], data[offset:offset + dir_len]) // memmove, overlap is fine
	return true
}
