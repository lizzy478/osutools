package main

import "core:c"
import "core:fmt"
import "core:strings"
import rl "vendor:raylib"

import config "../config"
import secret "../secret"
import web "../web"

OAUTH_PAGE :: "https://osu.ppy.sh/home/account/edit#oauth"

// Dialog for entering the osu! OAuth client id and secret. Shown on first
// start (no credentials yet) and from the "API access..." button.
Setup :: struct {
	open:        bool,
	id_buf:      [32]u8,
	secret_buf:  [128]u8,
	id_edit:     bool,
	secret_edit: bool,
	testing:     int, // frames since "Test & save" (the test runs on frame 2)
	result_buf:  [160]u8,
	result:      string, // points into result_buf
	result_ok:   bool,
}

open_setup :: proc(app: ^App) {
	st := &app.setup
	st.open = true
	set_result(st, "", true)
	st.testing = 0
	n := copy(st.id_buf[:len(st.id_buf) - 1], app.cred_id)
	st.id_buf[n] = 0
	st.secret_buf = {}
}

draw_setup :: proc(app: ^App) {
	st := &app.setup
	rl.DrawRectangle(0, 0, WINDOW_W, WINDOW_H, rl.Fade(rl.BLACK, 0.45))
	w, h: f32 = 720, 400
	x, y := (f32(WINDOW_W) - w) / 2, (f32(WINDOW_H) - h) / 2
	rl.GuiPanel({x, y, w, h}, C(.Setup_Title))
	px := x + 24
	cy := y + 40

	body := T(.Setup_Text)
	for l in strings.split_lines_iterator(&body) {
		rl.GuiLabel({px, cy, w - 48, 22}, fmt.ctprintf("%s", l))
		cy += 24
	}
	if rl.GuiButton({x + w - 224, y + 40 + 3 * 24 - 4, 200, 30}, C(.Setup_Open)) {
		rl.OpenURL(OAUTH_PAGE)
	}
	cy += 12

	busy := st.testing > 0
	if busy {
		rl.GuiDisable()
	}
	rl.GuiLabel({px, cy, 120, 32}, C(.Setup_Id))
	if rl.GuiTextBox({px + 120, cy, 200, 32}, cstring(&st.id_buf[0]), c.int(len(st.id_buf)), st.id_edit) {
		st.id_edit = !st.id_edit
		st.secret_edit = st.secret_edit && !st.id_edit
	}
	cy += 44
	rl.GuiLabel({px, cy, 120, 32}, C(.Setup_Secret))
	secret_box := rl.Rectangle{px + 120, cy, w - 168, 32}
	if st.secret_edit {
		if rl.GuiTextBox(secret_box, cstring(&st.secret_buf[0]), c.int(len(st.secret_buf)), true) {
			st.secret_edit = false
		}
	} else {
		// masked while not editing; a saved secret is shown as saved, so the
		// empty box does not look as if the access was lost
		n := len(string(cstring(&st.secret_buf[0])))
		masked := strings.repeat("•", n, context.temp_allocator)
		if n == 0 && app.cred_secret != "" {
			masked = T(.Setup_Secret_Stored)
		}
		ui_font_note(&app.font, "•")
		dummy: [256]u8
		copy(dummy[:len(dummy) - 1], masked)
		if rl.GuiTextBox(secret_box, cstring(&dummy[0]), c.int(len(dummy)), false) {
			st.secret_edit = true
			st.id_edit = false
		}
	}
	cy += 44
	stored := app.cred_secret != "" && len(string(cstring(&st.secret_buf[0]))) == 0
	rl.GuiLabel({px + 120, cy, w - 168, 22}, C(stored ? .Setup_Secret_Keep : .Setup_Secret_Note))
	cy += 34

	if rl.GuiButton({px, cy, 180, 36}, C(.Setup_Test)) {
		st.id_edit, st.secret_edit = false, false
		st.testing = 1
		set_result(st, T(.Setup_Testing), true)
	}
	if rl.GuiButton({px + 190, cy, 120, 36}, C(app.cred_id != "" ? .Setup_Close : .Setup_Later)) {
		st.open = false
	}
	rl.GuiEnable()

	if st.result != "" {
		prop := c.int(rl.GuiControlProperty.TEXT_COLOR_NORMAL)
		old := rl.GuiGetStyle(.LABEL, prop)
		if !st.result_ok {
			rl.GuiSetStyle(.LABEL, prop, c.int(transmute(i32)u32(0xc0392bff)))
		}
		rl.GuiLabel({px + 330, cy, w - 378, 36}, fmt.ctprintf("%s", st.result))
		rl.GuiSetStyle(.LABEL, prop, old)
	}

	// run the test one frame later, so "Testing ..." is on screen meanwhile
	if busy {
		st.testing += 1
		if st.testing >= 3 {
			st.testing = 0
			test_and_save(app)
		}
	}
}

@(private = "file")
test_and_save :: proc(app: ^App) {
	st := &app.setup
	id := strings.trim_space(string(cstring(&st.id_buf[0])))
	sec := strings.trim_space(string(cstring(&st.secret_buf[0])))
	if sec == "" && app.cred_secret != "" {
		// nothing typed: test (and keep) the saved secret
		if saved, ok := secret.unprotect(app.cred_secret, context.temp_allocator); ok {
			sec = saved
		}
	}
	if id == "" || sec == "" {
		set_result(st, T(.Setup_Enter_Both), false)
		return
	}
	web.init()
	err, code := config.test_credentials(id, sec)
	web.shutdown()
	#partial switch err {
	case .None:
	case .Credentials:
		set_result(st, T(.Setup_Refused), false)
		return
	case .Network:
		set_result(st, T(.Setup_No_Connection), false)
		return
	case:
		set_result(st, TF(.Setup_Http, code), false)
		return
	}
	enc, ok := secret.protect(sec)
	if !ok {
		set_result(st, T(.Setup_Encrypt), false)
		return
	}
	delete(app.cred_id)
	delete(app.cred_secret)
	app.cred_id = strings.clone(id)
	app.cred_secret = enc
	save_settings(app)
	st.secret_buf = {}
	set_result(st, T(.Setup_Saved), true)
	st.open = false
	set_message(app, T(.Setup_Saved_Msg))
}

@(private = "file")
set_result :: proc(st: ^Setup, text: string, ok: bool) {
	st.result = fmt.bprintf(st.result_buf[:], "%s", text)
	st.result_ok = ok
}

// True when API credentials have been saved.
have_credentials :: proc() -> bool {
	_, _, ok := config.load_credentials(context.temp_allocator)
	return ok
}
