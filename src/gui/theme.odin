package main

import "core:c"
import rl "vendor:raylib"

// Colour schemes, chosen in the settings (theme= in osutools.ini). The values
// are set on raygui's DEFAULT style, which passes them on to every control;
// osutools' own drawing (tabs, tooltips, window background) reads them too.

Theme :: enum c.int {
	Light, // raygui's own colours
	Dark,
	Cute,  // pink
}

@(private = "file")
Palette :: [14]u32

@(private = "file")
PALETTE_PROPS := [14]c.int {
	c.int(rl.GuiControlProperty.BORDER_COLOR_NORMAL),
	c.int(rl.GuiControlProperty.BASE_COLOR_NORMAL),
	c.int(rl.GuiControlProperty.TEXT_COLOR_NORMAL),
	c.int(rl.GuiControlProperty.BORDER_COLOR_FOCUSED),
	c.int(rl.GuiControlProperty.BASE_COLOR_FOCUSED),
	c.int(rl.GuiControlProperty.TEXT_COLOR_FOCUSED),
	c.int(rl.GuiControlProperty.BORDER_COLOR_PRESSED),
	c.int(rl.GuiControlProperty.BASE_COLOR_PRESSED),
	c.int(rl.GuiControlProperty.TEXT_COLOR_PRESSED),
	c.int(rl.GuiControlProperty.BORDER_COLOR_DISABLED),
	c.int(rl.GuiControlProperty.BASE_COLOR_DISABLED),
	c.int(rl.GuiControlProperty.TEXT_COLOR_DISABLED),
	c.int(rl.GuiDefaultProperty.LINE_COLOR),
	c.int(rl.GuiDefaultProperty.BACKGROUND_COLOR),
}

// same order as PALETTE_PROPS: border, base, text for normal, focused,
// pressed, disabled; then line and background
@(private = "file")
DARK :: Palette {
	0x50565eff, 0x2d3138ff, 0xd4d8deff,
	0x5ab4e6ff, 0x34414dff, 0xe6f3fbff,
	0x5ab4e6ff, 0x1d5a80ff, 0xffffffff,
	0x3c4148ff, 0x272a30ff, 0x6c727bff,
	0x50565eff, 0x1f2227ff,
}

@(private = "file")
CUTE :: Palette {
	0xe8a5c0ff, 0xffe1ecff, 0x6b3a52ff,
	0xff69a8ff, 0xffd0e2ff, 0x5a2340ff,
	0xf0609eff, 0xffb3d1ff, 0x5a2340ff, // dark text: the active tab draws it on the background
	0xf0d0dcff, 0xfbeef3ff, 0xc9a0b2ff,
	0xe8a5c0ff, 0xfff0f5ff,
}

@(private = "file")
light: Palette // raygui's colours, read before the first change

@(private = "file")
light_saved: bool

current_theme: Theme

apply_theme :: proc(t: Theme) {
	if !light_saved {
		for p, i in PALETTE_PROPS {
			light[i] = u32(rl.GuiGetStyle(.DEFAULT, p))
		}
		light_saved = true
	}
	pal: Palette
	switch t {
	case .Light: pal = light
	case .Dark:  pal = DARK
	case .Cute:  pal = CUTE
	}
	for p, i in PALETTE_PROPS {
		rl.GuiSetStyle(.DEFAULT, p, c.int(cast(i32)pal[i]))
	}
	current_theme = t
}

// Red for error text, readable on the theme's background.
error_color :: proc() -> u32 {
	return current_theme == .Dark ? 0xff7a6bff : 0xc0392bff
}
