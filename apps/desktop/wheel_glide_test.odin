package main

import pref "../../src/preferences"
import "core:testing"
import s "vendor:sdl3"

@(test)
wheel_glide_response :: proc(t: ^testing.T) {
	for mode in pref.Wheel_Glide {
		v: List_Scroll
		scroll_wheel(&v, -1, 28, 500, 100, glide = mode)
		durations := [pref.Wheel_Glide]u64 {
			.Normal = 122,
			.Short  = 61,
			.Off    = 0,
		}
		deadline := 100 + durations[mode]
		testing.expect_value(t, v.duration, f64(durations[mode]))
		if mode != .Off {
			scroll_advance(&v, deadline - 1)
			testing.expect(t, v.offset > 0 && v.offset < v.goal)
		}
		scroll_advance(&v, deadline)
		testing.expect(t, v.goal == 28 && v.offset == v.goal)
		// Repeated turns preserve travel and land without overshoot.
		for i in 0 ..< 160 {
			now := u64(300 + i)
			previous := v.offset
			if i < 40 && i % 10 == 0 {scroll_wheel(&v, -1, 28, 500, now, glide = mode)}
			scroll_advance(&v, now)
			testing.expect(t, previous <= v.offset && v.offset <= v.goal)
			if mode == .Off {testing.expect_value(t, v.offset, v.goal)}
		}
		scroll_advance(&v, 494)
		testing.expect_value(t, v.offset, f64(5 * 28))
		// Untagged fractions and the next whole step in the burst stay direct.
		scroll_wheel(&v, -0.25, 28, 500, 505, fractional_rows = true, glide = mode)
		scroll_wheel(&v, -1, 28, 500, 525, fractional_rows = true, glide = mode)
		testing.expect(t, v.offset == 175 && v.goal == v.offset && v.duration == 0)
	}

	// Reloading Off while already heading for the edge still settles there.
	v: List_Scroll
	scroll_wheel(&v, -1, 28, 28, 100)
	scroll_wheel(&v, -1, 28, 28, 120, glide = .Off)
	testing.expect(t, v.offset == 28 && !v.unpainted_wheel)
}

@(test)
wheel_glide_ownership :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	row_fixture(e)
	defer delete(e.grid.rows)
	c := Canvas {
		w = 1060,
		h = 680,
	}
	cfg := pref.settings_default()
	cfg.wheel_glide = .Short
	install_preferences(e, &cfg)
	palette_open(&e.palette)
	v := &e.palette.viewport
	ev := s.MouseWheelEvent {
		mouse_x = 440,
		mouse_y = 180,
		y       = -1,
	}
	navigation_wheel(&c, e, ev, {})
	testing.expect(t, v.duration == 61 && v.goal == PALETTE_ROW_H && v.offset == 0)
	// Reloading preferences doesn't teleport the palette. The next notch
	// includes the original travel and lands immediately.
	cfg.wheel_glide = .Off
	install_preferences(e, &cfg)
	testing.expect(t, v.duration == 61 && v.offset == 0)
	navigation_wheel(&c, e, ev, {})
	testing.expect(t, v.offset == 2 * PALETTE_ROW_H && v.duration == 0)
	start := v.offset
	ev.integer_y = SCROLL_BEGAN
	ev.timestamp = 1 // Private AppKit stamps never contribute to wheel age.
	navigation_wheel(&c, e, ev, {}, .Contact)
	testing.expect(t, c.wheel.owner == uintptr(v) && v.offset == start + 10)
	testing.expect(t, c.wheel.age_ms == 0)
	v.painted, v.has_paint = v.offset, true
	cfg.wheel_glide = .Normal
	install_preferences(e, &cfg)
	ev.mouse_y, ev.y = 410, -0.25
	navigation_wheel(&c, e, ev, {}, .Momentum)
	testing.expect(t, c.wheel.owner == uintptr(v) && v.offset == start + 12.5 && v.duration == 0)
	wheel_keyboard(&c, &e.palette)
	testing.expect(t, !navigation_wheel(&c, e, ev, {}, .Momentum))
	testing.expect(t, v.offset == start + 10 && v.goal == v.offset)
}

@(test)
wheel_glide_editor_rows :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	row_fixture(e)
	defer delete(e.grid.rows)
	c := Canvas {
		w = 1060,
		h = 680,
	}
	e.settings.current.wheel_glide = .Off
	ev := s.MouseWheelEvent {
		mouse_x = 440,
		mouse_y = 180,
		y       = -1,
	}
	navigation_wheel(&c, e, ev, {})
	testing.expect_value(t, e.nav.tracks.motion.offset, f64(e.nav.tracks.step))
	axis := pitch_rows(e, detail_layout(e, 396, .Roll))
	before := axis.motion.offset
	ev.mouse_y = 410
	navigation_wheel(&c, e, ev, {})
	testing.expect_value(t, axis.motion.offset, before + f64(axis.step))
	sequencer_fixture(e)
	r := sequencer_dock_rows(e)
	ev.mouse_y = f32(r.view.y + 4)
	navigation_wheel(&c, e, ev, {})
	testing.expect_value(t, r.v.offset, f64(r.step))
	testing.expect(t, !lists_animating(e))
}

@(test)
wheel_first_paint :: proc(t: ^testing.T) {
	// A queued notch from rest has visible travel on the very first
	// frame. All later positions remain within one pixel of the usual
	// curve, including on a stale packet after a stalled event pump.
	for scale in ([4]f32{1, 1.5, 2, 3}) {
		for mode in ([2]pref.Wheel_Glide{.Normal, .Short}) {
			for dir in ([2]f64{-1, 1}) {
				v := List_Scroll {
					has_paint   = true,
					paint_scale = scale,
					painted     = 80,
				}
				scroll_direct(&v, 80, 160)
				base := v
				scroll_wheel(&base, -dir, 28, 160, 200, glide = mode)
				scroll_wheel(&v, -dir, 28, 160, 200, glide = mode, age_ms = 5000)
				testing.expect(
					t,
					v.offset == 80 && v.goal == base.goal && v.duration == base.duration,
				)
				previous := v.offset
				for ms in 0 ..= int(v.duration) {
					scroll_advance(&base, 200 + u64(ms))
					speed := scroll_advance(&v, 200 + u64(ms))
					lead := (v.offset - base.offset) * dir * f64(scale)
					testing.expect(t, lead >= -1e-8 && lead <= 1.0000001)
					testing.expect(t, (v.offset - previous) * dir >= 0 && speed * dir >= 0)
					if ms == 0 {testing.expect(t, lead > 0.99 && !v.unpainted_wheel)}
					previous = v.offset
				}
				testing.expect(t, v.offset == v.goal && v.goal == 80 + dir * 28)
			}
		}
	}
}

@(test)
wheel_queued_takeover :: proc(t: ^testing.T) {
	v := List_Scroll {
		has_paint   = true,
		paint_scale = 2,
		painted     = 56,
	}
	scroll_direct(&v, 56, 112)
	initial := v
	// A nearly fresh event keeps its subpixel start. It does not get
	// a whole pixel unless that much time passed in the queue.
	scroll_wheel(&v, -1, 28, 112, 200, age_ms = 0.5)
	scroll_advance(&v, 200)
	testing.expect(t, v.offset > 56 && v.offset < 56.25 && v.unpainted_wheel)
	v = initial
	scroll_wheel(&v, -1, 28, 112, 200, age_ms = 4)
	// Neither a fractional correction in the same batch nor a fresh
	// explicit contact sees the unpainted lead as extra travel.
	p := Palette {
		active   = true,
		browsing = true,
		count    = 64,
		visible  = 10,
		viewport = v,
	}
	c: Canvas
	wheel_keyboard(&c, &p)
	testing.expect(t, p.viewport.offset == 56 && p.viewport.goal == 56)
	fraction := v
	scroll_wheel(&fraction, -0.25, 28, 112, 201, fractional_rows = true, age_ms = 4)
	testing.expect(t, fraction.offset == 91 && fraction.goal == 91)
	scroll_wheel(&v, 1, 28, 112, 201, precise = true, age_ms = 4)
	testing.expect(t, v.offset == 46 && v.goal == 46)
	v = initial
	scroll_wheel(&v, -1, 28, 112, 200, age_ms = 4)
	scroll_advance(&v, 218)
	v.painted = v.offset
	for dir in ([2]f64{-1, 1}) {
		a, b := v, v
		scroll_wheel(&a, dir, 28, 112, 219, age_ms = 8)
		scroll_wheel(&b, dir, 28, 112, 219)
		testing.expect_value(t, a, b)
	}
	v = initial
	scroll_wheel(&v, -1, 28, 56, 200, age_ms = 8)
	testing.expect_value(t, v, initial)
}
