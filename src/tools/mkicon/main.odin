// Makes res/osutools.ico (and a 256 px PNG preview) from the icon template:
// cuts the rounded square out of its white background with an antialiased
// mask, then stores PNG images of the usual Windows icon sizes in one .ico.
//
//   mkicon <template.jpg> <out.ico> <preview.png>
package mkicon

import "core:fmt"
import "core:math"
import "core:os"
import rl "vendor:raylib"

SIZES :: [?]i32{256, 128, 64, 48, 32, 24, 16}

is_white :: proc(c: rl.Color) -> bool {
	return c.r > 235 && c.g > 235 && c.b > 235
}

main :: proc() {
	if len(os.args) != 4 {
		fmt.eprintln("usage: mkicon <template.jpg> <out.ico> <preview.png>")
		os.exit(2)
	}
	rl.SetTraceLogLevel(.WARNING)
	img := rl.LoadImage(fmt.ctprintf("%s", os.args[1]))
	if img.data == nil {
		fmt.eprintln("cannot load", os.args[1])
		os.exit(1)
	}
	rl.ImageFormat(&img, .UNCOMPRESSED_R8G8B8A8)
	w, h := img.width, img.height
	px := ([^]rl.Color)(img.data)
	at :: proc(px: [^]rl.Color, w, x, y: i32) -> rl.Color {return px[y * w + x]}

	// edges of the rounded square: first non-white pixel from each side,
	// along the middle row / column
	cx, cy := w / 2, h / 2
	left, right, top, bottom: i32 = 0, w - 1, 0, h - 1
	for left < cx && is_white(at(px, w, left, cy)) {left += 1}
	for right > cx && is_white(at(px, w, right, cy)) {right -= 1}
	for top < cy && is_white(at(px, w, cx, top)) {top += 1}
	for bottom > cy && is_white(at(px, w, cx, bottom)) {bottom -= 1}
	// corner radius: along the diagonal from the top-left corner the arc is
	// r * (sqrt2 - 1) * sqrt2 away... measured in steps of (1,1): r * (1 - 1/sqrt2)
	d: i32 = 0
	for d < 400 && is_white(at(px, w, left + d, top + d)) {d += 1}
	radius := f32(d) / (1 - 1 / math.SQRT_TWO)
	fmt.printfln("square %d,%d - %d,%d, corner radius %.1f", left, top, right, bottom, radius)

	// alpha from the signed distance to the rounded rectangle (1 px soft edge)
	x0, y0, x1, y1 := f32(left), f32(top), f32(right + 1), f32(bottom + 1)
	for y in 0 ..< h {
		for x in 0 ..< w {
			p := [2]f32{f32(x) + 0.5, f32(y) + 0.5}
			// distance from the rectangle shrunk by the radius
			qx := max(x0 + radius - p.x, p.x - (x1 - radius), 0)
			qy := max(y0 + radius - p.y, p.y - (y1 - radius), 0)
			dist := math.sqrt(qx * qx + qy * qy) - radius // < 0 inside
			a := clamp(0.5 - dist, 0, 1)
			px[y * w + x].a = u8(a * 255)
		}
	}
	rl.ImageCrop(&img, {x0, y0, x1 - x0, y1 - y0})
	// square canvas
	side := max(img.width, img.height)
	rl.ImageResizeCanvas(&img, side, side, (side - img.width) / 2, (side - img.height) / 2, {0, 0, 0, 0})

	// PNG data per size
	pngs: [len(SIZES)][]u8
	for size, i in SIZES {
		scaled := rl.ImageCopy(img)
		rl.ImageResize(&scaled, size, size) // bicubic
		n: i32
		data := rl.ExportImageToMemory(scaled, ".png", &n)
		pngs[i] = ([^]u8)(data)[:n]
		if size == 256 {
			rl.ExportImage(scaled, fmt.ctprintf("%s", os.args[3]))
		}
		rl.UnloadImage(scaled)
	}

	// .ico: ICONDIR, ICONDIRENTRY per image, then the PNG data
	out: [dynamic]u8
	put16 :: proc(b: ^[dynamic]u8, v: int) {append(b, u8(v), u8(v >> 8))}
	put32 :: proc(b: ^[dynamic]u8, v: int) {append(b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))}
	put16(&out, 0)
	put16(&out, 1) // icon
	put16(&out, len(SIZES))
	offset := 6 + 16 * len(SIZES)
	for size, i in SIZES {
		dim := u8(size == 256 ? 0 : size)
		append(&out, dim, dim, 0, 0) // width, height, colors, reserved
		put16(&out, 1)  // planes
		put16(&out, 32) // bits per pixel
		put32(&out, len(pngs[i]))
		put32(&out, offset)
		offset += len(pngs[i])
	}
	for p in pngs {
		append(&out, ..p)
	}
	if os.write_entire_file(os.args[2], out[:]) != nil {
		fmt.eprintln("cannot write", os.args[2])
		os.exit(1)
	}
	fmt.printfln("wrote %s (%d bytes)", os.args[2], len(out))
}
