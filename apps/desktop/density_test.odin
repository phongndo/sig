package main

import "../../src/model"
import "core:testing"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(private)
pixel_matches :: proc(surf: ^s.Surface, x, y: i32, color: u32) -> bool {
	r, g, b, a: u8
	s.ReadSurfacePixel(surf, x, y, &r, &g, &b, &a)
	return r == u8(color >> 16) && g == u8((color >> 8) & 0xff) && b == u8(color & 0xff)
}

// Called from inside an active dummy-video + software-renderer + SDL_ttf
// lifetime (e.g., software_canvas in editor_test.odin). Never calls SDL/TTF
// Init or Quit so multi-threaded test runs cannot race on global SDL state.
density_check :: proc(t: ^testing.T) {
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true), string(s.GetError())) {return}

	// Reject invalid dimensions and scales without disturbing canvas state.
	testing.expect(t, !configure_snapshot(nil, 1440, 900, 2))
	testing.expect(t, !configure_snapshot(&c, 1440, 900, 0))
	testing.expect(t, !configure_snapshot(&c, 1440, 900, 4))
	testing.expect(t, !configure_snapshot(&c, 1059, 680, 1))
	testing.expect(t, !configure_snapshot(&c, 1060, 679, 1))
	testing.expect(t, !configure_snapshot(&c, 4097, 900, 1))
	testing.expect_value(t, c.w, 1440)
	testing.expect_value(t, c.h, 900)
	testing.expect_value(t, c.scale, f32(1))

	// Warm one cached label at 1x, then verify reconfigure to 2x preserves the
	// cache slot while rasterizing fonts and geometry at 2x physical pixels.
	if !testing.expect(t, configure_snapshot(&c, 1440, 900, 1)) {return}
	label(&c, {20, 10, 140, 40}, "Sig", c.theme.fg, .Brand)
	if !testing.expect(t, c.text[0] != nil) {return}
	cached := c.text[0]
	w1, h1: i32
	ttf.GetTextSize(cached, &w1, &h1)
	testing.expect(t, w1 > 0 && h1 > 0)

	if !testing.expect(t, configure_snapshot(&c, 1440, 900, 2)) {return}
	testing.expect_value(t, c.w, 1440)
	testing.expect_value(t, c.h, 900)
	testing.expect_value(t, c.scale, f32(2))
	testing.expect_value(t, c.labels, 0)
	out_w, out_h: i32
	testing.expect(t, s.GetCurrentRenderOutputSize(c.renderer, &out_w, &out_h))
	testing.expect_value(t, out_w, i32(2880))
	testing.expect_value(t, out_h, i32(1800))

	sizes := SIZES
	for font, i in c.fonts {
		testing.expect(t, font != nil)
		testing.expect_value(t, ttf.GetFontSize(font), f32(sizes[i]) * 2)
		testing.expect_value(t, ttf.GetFontHinting(font), ttf.Hinting.LIGHT)
	}

	fill(&c, {0, 0, c.w, c.h}, c.theme.bg)
	fill(&c, {20, 80, 120, 1}, c.theme.accent) // logical 1px hairline -> physical rows 160..161
	label(&c, {20, 10, 140, 40}, "Sig", c.theme.fg, .Brand)
	testing.expect(t, c.text[0] == cached)
	w2, h2: i32
	ttf.GetTextSize(cached, &w2, &h2)
	testing.expect(t, w2 >= w1 * 2 - 2 && h2 >= h1 * 2 - 2)

	surf2 := s.RenderReadPixels(c.renderer, nil)
	if !testing.expect(t, surf2 != nil) {return}
	defer s.DestroySurface(surf2)
	testing.expect_value(t, surf2.w, i32(2880))
	testing.expect_value(t, surf2.h, i32(1800))

	// Hairline sits crisply on physical rows 160..161 with untouched c.theme.bg above and below.
	testing.expect(t, pixel_matches(surf2, 80, 159, c.theme.bg))
	testing.expect(t, pixel_matches(surf2, 80, 160, c.theme.accent))
	testing.expect(t, pixel_matches(surf2, 80, 161, c.theme.accent))
	testing.expect(t, pixel_matches(surf2, 80, 162, c.theme.bg))

	// Text glyph pixels rendered inside the 2x physical label box [40..320) x [20..100).
	lit := 0
	for y in i32(20) ..< 100 {
		for x in i32(40) ..< 160 {
			if !pixel_matches(surf2, x, y, c.theme.bg) {lit += 1}
		}
	}
	testing.expect(t, lit > 40)

	// Reconfiguring to the same physical dimensions reuses the active target texture.
	t2, has_t2 := s.GetRenderTarget(c.renderer).?
	testing.expect(t, has_t2 && t2 != nil)
	testing.expect(t, configure_snapshot(&c, 1440, 900, 2))
	t2_again, has_t2_again := s.GetRenderTarget(c.renderer).?
	testing.expect(t, has_t2_again && t2_again == t2)

	// Exercise full UI draw() across 1060x680@2, 1440x900@2, and 1920x1080@3.
	p := model.Project {
		name        = "Density test",
		tempo_milli = 120000,
		samples     = []model.Sample{{id = "kick", name = "Kick.wav"}},
		patterns    = []model.Pattern {
			{
				id = "p",
				name = "Beat",
				length = model.BAR,
				notes = []model.Note {
					{id = "n0", sample = "kick", tick = 0, key = 60, velocity = 110},
				},
			},
		},
		tracks      = []model.Track{{id = "t0", name = "Drums"}},
		clips       = []model.Clip{{id = "c0", track = "t0", pattern = "p"}},
	}
	e := Editor {
		device  = true,
		current = &Snapshot{project = &p, revision = 1},
	}
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)

	cases := [?][3]int{{1060, 680, 2}, {1440, 900, 2}, {1920, 1080, 3}}
	for tc in cases {
		w, h, sc := tc[0], tc[1], tc[2]
		if !testing.expect(t, configure_snapshot(&c, w, h, sc)) {return}
		draw(&c, &e)
		snap := s.RenderReadPixels(c.renderer, nil)
		if !testing.expect(t, snap != nil) {return}
		testing.expect_value(t, snap.w, i32(w * sc))
		testing.expect_value(t, snap.h, i32(h * sc))
		s.DestroySurface(snap)
	}
}
