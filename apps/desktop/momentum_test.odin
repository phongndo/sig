package main

import "../../src/model"
import "core:testing"
import s "vendor:sdl3"

@(test)
wheel_retarget_preserves_speed_and_settles :: proc(t: ^testing.T) {
	for interval in ([4]u64{4, 8, 17, 32}) {
		v: List_Scroll
		scroll_wheel(&v, -1, 28, 520, 1)
		for i in 1 ..= 10 {
			now := 1 + u64(i) * interval
			before := scroll_advance(&v, now)
			at := v.offset
			scroll_wheel(&v, -1, 28, 520, now)
			after := scroll_advance(&v, now)
			testing.expect(t, abs(before - after) < 1e-8)
			testing.expect_value(t, v.offset, at)
		}
		for ms in 1 ..= 170 {
			before := v.offset
			speed := scroll_advance(&v, 1 + 10 * interval + u64(ms))
			testing.expect(t, v.offset >= before && v.offset <= 308 && speed >= -1e-8)
		}
		testing.expect_value(t, v.offset, f64(308))
	}
}

@(test)
coast_stays_with_original_list :: proc(t: ^testing.T) {
	p := model.Project {
		tempo_milli = 120000,
	}
	e := Editor {
		current = &Snapshot{project = &p},
	}
	c := Canvas {
		w = 1440,
		h = 900,
	}
	palette_open(&e.palette)
	e.palette.count, e.palette.visible = 69, 10
	ev := s.MouseWheelEvent {
		mouse_x = 590,
		mouse_y = 315,
		y       = -1,
	}
	// An integral first packet from a touch surface is ten points, not
	// one wheel notch. The system already provides the deceleration.
	navigation_wheel(&c, &e, ev, {}, .Contact)
	v := &e.palette.viewport
	testing.expect_value(t, v.offset, f64(10))
	for delta in ([6]f32{-2, -1, -0.5, -0.3, -0.1, -0.05}) {
		ev.y = delta
		navigation_wheel(&c, &e, ev, {}, .Momentum)
	}
	testing.expect(t, abs(v.offset - 49.5) < 0.00001 && v.goal == v.offset)
	// A contact in another list cannot inherit the previous velocity.
	e.palette.active = false
	e.settings.active = true
	e.outputs.count = 25
	r := settings_rows(&e, settings_area(&c))
	c.mx, c.my = r.view.x + 5, r.view.y + 10
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	testing.expect_value(t, r.v.offset, f64(0))
	e.settings.active = false
	c.mx, c.my = tempo_box().x + 8, tempo_box().y + 5
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	testing.expect(t, !e.error && p.tempo_milli == 120000)
	e.palette.active = true
	c.wheel = {} // focus lost, click, key or pinch
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	testing.expect(t, abs(v.offset - 49.5) < 0.00001)
}
