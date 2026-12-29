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
wheel_to_contact_reversal :: proc(t: ^testing.T) {
	c := Canvas {
		mx = 24,
		my = 31,
	}
	first := 2
	v := List_Scroll {
		offset    = 48,
		painted   = 48,
		goal      = 48,
		has_paint = true,
	}
	r := List_Rows{{10, 20, 120, 100}, 24, 100, &first, &v}
	// Two accelerated detents and then a finger reversing direction,
	// all before another paint. The finger controls the displayed row.
	rows_wheel(&c, r, -1, 100)
	rows_wheel(&c, r, -1, 118)
	testing.expect(t, v.offset > 48 && v.goal == 96)
	c.wheel.phase = .Contact
	rows_wheel(&c, r, 0.1, 130)
	testing.expect_value(t, v.offset, 47.0)
	c.wheel.phase = .Momentum
	rows_wheel(&c, r, 0.05, 137)
	testing.expect(t, v.offset == 46.5 && v.goal == v.offset)
	// A fresh detent gets a full row and its own easing curve.
	c.wheel = {}
	rows_wheel(&c, r, -1, 140)
	testing.expect(t, v.offset == 46.5 && v.goal == 70.5)
	scroll_advance(&v, 400)
	testing.expect_value(t, v.offset, 70.5)
	// Reverse a mouse wheel after another burst but before the next
	// paint. Even the first pixel of the new motion must go upwards.
	v.painted = v.offset
	first = rows_first(r)
	rows_wheel(&c, r, -1, 500)
	rows_wheel(&c, r, -1, 516)
	rows_wheel(&c, r, 1, 527)
	testing.expect_value(t, v.origin, 70.5)
	testing.expect_value(t, v.goal, 46.5)
	scroll_advance(&v, 528)
	testing.expect(t, v.offset < v.painted)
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

@(test)
palette_wheel_device_handoff :: proc(t: ^testing.T) {
	c := Canvas {
		w = 1280,
		h = 800,
	}
	p := Palette {
		active  = true,
		count   = 64,
		visible = PALETTE_VISIBLE_MAX,
	}
	v := &p.viewport
	ev := s.MouseWheelEvent {
		which = 7,
	}
	for dy, i in ([2]f64{-0.5, -1}) {
		now := 100 + 5 * u64(i)
		wheel_begin(&c, ev, .Wheel, {}, now)
		palette_wheel(&c, &p, dy, now)
	}
	unit := 10.0 when ODIN_OS == .Darwin else f64(PALETTE_ROW_H)
	testing.expect_value(t, v.offset, unit * 1.5)
	// A separate mouse inside the high-resolution gesture timeout gets
	// an eased, full-row step starting exactly at the previous position.
	ev.which = 9
	wheel_begin(&c, ev, .Wheel, {}, 110)
	palette_wheel(&c, &p, -1, 110)
	testing.expect_value(t, v.offset, unit * 1.5)
	testing.expect_value(t, v.goal, unit * 1.5 + PALETTE_ROW_H)
	scroll_advance(v, 232)
	testing.expect_value(t, v.offset, v.goal)
}

@(test)
wheel_deadline_at_edge :: proc(t: ^testing.T) {
	// Spinning against the same boundary must not push back the time at
	// which the last visible fraction settles into place.
	v: List_Scroll
	for i in 0 ..= 15 {scroll_wheel(&v, -1, 28, 28, 100 + 8 * u64(i))}
	scroll_advance(&v, 222)
	testing.expect_value(t, v.offset, 28.0)
}
