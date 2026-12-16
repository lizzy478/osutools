package main

import "core:c"
import "core:fmt"
import "core:strings"
import rl "vendor:raylib"

// Multi-line hover help. raygui's own tooltips are single-line and only
// shown by some controls (not by checkboxes), so this draws its own box.
// Controls register a hover area with `tip` while they are drawn; the box
// appears after the mouse rested on one area for TIP_DELAY seconds.

TIP_DELAY :: 0.5
TIP_WIDTH :: 460 // text width; lines wrap at word boundaries

Tooltip :: struct {
	text:  Text, // area under the mouse this frame
	on:    bool, // some area is under the mouse this frame
	last:  Text, // area the timer belongs to
	timer: f32,
	test_mouse: Maybe([2]f32), // test hook --hover: pretend the mouse is here
}

mouse :: proc(app: ^App) -> rl.Vector2 {
	if m, ok := app.tip.test_mouse.?; ok {
		return m
	}
	return rl.GetMousePosition()
}

// Registers a hover area. Later calls win, so a group can register its
// whole box first and the controls inside it their own areas afterwards.
tip :: proc(app: ^App, r: rl.Rectangle, t: Text) {
	if rl.GuiIsLocked() { // a dialog is open
		return
	}
	if rl.CheckCollisionPointRec(mouse(app), r) {
		app.tip.text = t
		app.tip.on = true
	}
}

// A checkbox whose label is part of the hover area.
check :: proc(app: ^App, x, y: f32, label: cstring, value: ^bool, t: Text) {
	rl.GuiCheckBox({x, y, 22, 22}, label, value)
	w := rl.MeasureTextEx(rl.GuiGetFont(), label, f32(FONT_SIZE), 0).x
	tip(app, {x, y - 2, 22 + 10 + w, 26}, t)
}

// Draws the box for the area under the mouse, if it rested long enough.
// Call once per frame, after everything else.
draw_tooltip :: proc(app: ^App) {
	tt := &app.tip
	defer tt.on = false
	if !tt.on {
		tt.timer = 0
		return
	}
	if tt.text != tt.last {
		tt.last = tt.text
		tt.timer = 0
	}
	tt.timer += rl.GetFrameTime()
	if tt.timer < TIP_DELAY {
		return
	}

	font := rl.GuiGetFont()
	size := f32(FONT_SIZE)
	lines := wrap_text(T(tt.text), TIP_WIDTH, font, size)
	widest: f32
	for l in lines {
		widest = max(widest, rl.MeasureTextEx(font, l, size, 0).x)
	}
	PAD :: 10
	LINE_H :: 22
	w := widest + 2 * PAD
	h := f32(len(lines)) * LINE_H + 2 * PAD - 4
	m := mouse(app)
	x := min(m.x + 14, f32(WINDOW_W) - w - 6)
	y := m.y + 22
	if y + h > f32(WINDOW_H) - 6 { // no room below the mouse: show it above
		y = m.y - h - 8
	}
	style :: proc(p: rl.GuiControlProperty) -> rl.Color {
		return rl.GetColor(u32(rl.GuiGetStyle(.DEFAULT, c.int(p))))
	}
	rl.DrawRectangleRec({x + 3, y + 3, w, h}, rl.Fade(rl.BLACK, 0.12)) // shadow
	rl.DrawRectangleRec({x, y, w, h}, rl.GetColor(u32(rl.GuiGetStyle(.DEFAULT, c.int(rl.GuiDefaultProperty.BACKGROUND_COLOR)))))
	rl.DrawRectangleLinesEx({x, y, w, h}, 1, style(.BORDER_COLOR_FOCUSED))
	for l, i in lines {
		rl.DrawTextEx(font, l, {x + PAD, y + PAD + f32(i) * LINE_H}, size, 0, style(.TEXT_COLOR_NORMAL))
	}
}

// Splits text into lines no wider than `width`; "\n" starts a new paragraph,
// shown with an empty line before it.
@(private = "file")
wrap_text :: proc(text: string, width: f32, font: rl.Font, size: f32) -> []cstring {
	lines := make([dynamic]cstring, context.temp_allocator)
	rest := text
	first := true
	for para in strings.split_lines_iterator(&rest) {
		if !first {
			append(&lines, "")
		}
		first = false
		line := strings.builder_make(context.temp_allocator)
		words := para
		for word in strings.fields_iterator(&words) {
			if strings.builder_len(line) > 0 {
				try := fmt.ctprintf("%s %s", strings.to_string(line), word)
				if rl.MeasureTextEx(font, try, size, 0).x > width {
					append(&lines, strings.clone_to_cstring(strings.to_string(line), context.temp_allocator))
					strings.builder_reset(&line)
				} else {
					strings.write_byte(&line, ' ')
				}
			}
			strings.write_string(&line, word)
		}
		append(&lines, strings.clone_to_cstring(strings.to_string(line), context.temp_allocator))
	}
	return lines[:]
}
