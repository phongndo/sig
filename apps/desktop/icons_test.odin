package main

import "core:fmt"
import "core:testing"
import s "vendor:sdl3"

@(private)
icon_position :: proc(glyph: Icon, scale: int) -> (x, y: int) {
	offsets := [3]int{0, 24, 72}
	return 24 + int(glyph) % 7 * 144 + offsets[scale - 1],
		36 + int(glyph) / 7 * 108 + (3 - scale) * 10
}

// Use the SDL lifetime of software_canvas. Pass -define:SIG_ICON_SHEET=path.png
// to review the atlas with all three densities at their native resolution.
verify_icons :: proc(t: ^testing.T, c: ^Canvas) {
	if !testing.expect(
		t,
		configure_snapshot(c, 1060, max(680, 24 + 108 * (1 + int(max(Icon)) / 7)), 1),
	) {return}
	sheet :: #config(SIG_ICON_SHEET, "")
	fill(c, {0, 0, c.w, c.h}, 0x14161a)
	for glyph in Icon {
		x, y := icon_position(glyph, 1)
		label(c, {x, y - 44, 132, 20}, fmt.tprintf("%v", glyph), c.theme.dim, .Small, true)
	}
	defer c.scale = 1
	for scale in 1 ..= 3 {
		c.scale = f32(scale)
		for glyph in Icon {
			x, y := icon_position(glyph, scale)
			icon(c, {x / scale, y / scale, ICON_SIZE, ICON_SIZE}, glyph, 0xffffff)
		}
	}
	if sheet != "" {testing.expect(t, screenshot(c, sheet))}
	surf := s.RenderReadPixels(c.renderer, nil)
	if !testing.expect(t, surf != nil) {return}
	defer s.DestroySurface(surf)
	for glyph in Icon {
		area := f32(0)
		for scale in 1 ..= 3 {
			x, y := icon_position(glyph, scale)
			n := ICON_SIZE * scale
			l, top, r, b := n, n, 0, 0
			ink, sx, sy := f32(0), f32(0), f32(0)
			for j in 0 ..< n {
				for i in 0 ..< n {
					red, _, _ := surface_rgb(surf, i32(x + i), i32(y + j))
					a := (f32(red) - 20) / 235
					if a >=
					   0.5 {l = min(l, i); top = min(top, j); r = max(r, i + 1); b = max(b, j + 1)}
					ink += a
					sx += a * (f32(i) + 0.5)
					sy += a * (f32(j) + 0.5)
				}
			}
			if !testing.expectf(t, ink > 0, "Missing %v at %dx", glyph, scale) {continue}
			k := f32(scale)
			span := f32(max(r - l, b - top)) / k
			dx := (sx / ink - f32(n) / 2) / k
			dy := (sy / ink - f32(n) / 2) / k
			if scale == 1 {area = ink}
			// Preserve perceived stroke weight and optical centering, including
			// asymmetric shapes such as the play triangle and export tray.
			lo := f32(10) if glyph == .Stop else f32(12)
			testing.expectf(
				t,
				span >= lo &&
				span <= 16.5 &&
				max(abs(dx), abs(dy)) < 1.1 &&
				abs(ink / k / k - area) < area * 0.04,
				"%v at %dx spans %.2f pt, center %.2f %.2f, area %.2f vs %.2f",
				glyph,
				scale,
				span,
				dx,
				dy,
				ink / k / k,
				area,
			)
		}
	}
	// The Command knot retains four open loops and an open center even at 1x.
	for scale in 1 ..= 3 {
		x, y := icon_position(.Command, scale)
		m := f32(ICON_SIZE / 2)
		for dx in ([2]f32{-1, 1}) {
			for dy in ([2]f32{-1, 1}) {
				for p in ([4][3]f32{{0, 0, 0}, {4.75, 4.75, 0}, {2.5, 0, 1}, {4.75, 7, 1}}) {
					red, _, _ := surface_rgb(
						surf,
						i32(x) + i32((m + p.x * dx) * f32(scale)),
						i32(y) + i32((m + p.y * dy) * f32(scale)),
					)
					testing.expectf(
						t,
						(red > 127) == (p.z == 1),
						"Command loop at %dx, pixel %v",
						scale,
						p,
					)
				}
			}
		}
	}
	// Odd logical cell dimensions still have an exact center at 2x.
	c.scale = 2
	fill(c, {0, 0, 25, 27}, 0x14161a)
	icon(c, {0, 0, 25, 27}, .Command, 0xffffff)
	rect := s.Rect{0, 0, 50, 54}
	button := s.RenderReadPixels(c.renderer, &rect)
	if !testing.expect(t, button != nil) {return}
	defer s.DestroySurface(button)
	for y: i32 = 0; y < 27; y += 1 {
		for x: i32 = 0; x < 50; x += 1 {
			a, _, _ := surface_rgb(button, x, y)
			b, _, _ := surface_rgb(button, 49 - x, 53 - y)
			if !testing.expectf(
				t,
				abs(int(a) - int(b)) <= 1,
				"Odd button offset at %d,%d",
				x,
				y,
			) {return}
		}
	}
}
