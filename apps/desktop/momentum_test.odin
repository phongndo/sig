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

@(test)
wheel_whole_first_burst :: proc(t: ^testing.T) {
	// SDL's unphased Windows and Linux inputs can report whole and
	// fractional detents in either order within one event pump.
	step :: PALETTE_ROW_H
	add :: proc(v: ^List_Scroll, dy: f64, ms: u64, id: u32 = 0, contact := false) {
		scroll_wheel(v, dy, step, 1000, ms, contact, id, fractional_rows = true)
	}
	for packets in ([4][3]f64{{-1, -1, -0.25}, {-1, -0.25, -1}, {-0.25, -1, -1}, {-2, -0.25, 0}}) {
		v := List_Scroll {
			has_paint = true,
		}
		for dy, i in packets {add(&v, dy, 100 + u64(i))}
		testing.expect_value(t, v.offset, 2.25 * step)
		testing.expect_value(t, v.goal, v.offset)
	}
	// An actual takeover uses the displayed position. Separate devices,
	// a reversal, stale input and explicit AppKit contact are not merged.
	start := List_Scroll {
		has_paint = true,
	}
	scroll_direct(&start, 100, 1000)
	start.painted = start.offset
	add(&start, -1, 100, 5)
	testing.expect(t, start.offset == 100 && start.goal == 100 + step)
	v := start
	scroll_advance(&v, 100)
	add(&v, -0.25, 102, 5)
	testing.expect_value(t, v.offset, 100 + 1.25 * step)
	v = start
	add(&v, -0.25, 102, 6)
	testing.expect_value(t, v.offset, 100 + 0.25 * step)
	v = start
	add(&v, 0.25, 102, 5)
	testing.expect_value(t, v.offset, 100 - 0.25 * step)
	v = start
	add(&v, -0.25, 500, 5)
	testing.expect_value(t, v.offset, 100 + 0.25 * step)
	v = start
	add(&v, -0.25, 102, 5, true)
	testing.expect_value(t, v.offset, 102.5)

	// At one millisecond this detent has moved less than half a point.
	// A 1x display is still on the old pixel. A 2x display has moved.
	for scale in ([2]f32{1, 2}) {
		v = start
		v.paint_scale = scale
		scroll_advance(&v, 101)
		testing.expect(t, v.offset > v.painted && v.offset < v.painted + 0.5)
		v.painted = v.offset
		add(&v, -0.25, 102, 5)
		base := start.goal if scale == 1 else v.painted
		testing.expect_value(t, v.offset, base + 0.25 * step)
	}
	// Even a fresh detent cannot revive the rest of a painted glide.
	v = start
	scroll_advance(&v, 108)
	v.painted = v.offset
	add(&v, -1, 110, 5)
	add(&v, -0.25, 112, 5)
	testing.expect_value(t, v.offset, v.painted + 0.25 * step)
}

// A diagonal scroll can report a whole unit on just one axis. A redraw
// between samples must not turn that unit into a partial wheel glide.
@(test)
palette_cross_axis_burst :: proc(t: ^testing.T) {
	for split in ([2]bool{true, false}) {
		for gap in ([4]u64{4, 8, 17, 33}) {
			c := Canvas {
				w     = 1280,
				h     = 800,
				scale = 2,
			}
			p := Palette {
				active  = true,
				count   = 64,
				visible = PALETTE_VISIBLE_MAX,
			}
			lay := palette_layout(&c, p.count)
			v := &p.viewport
			v.paint_scale = c.scale
			palette_position(&p, lay, p.count, 90)
			if split {wheel_begin(&c, {x = 0.125, which = 7}, .Wheel, {}, 99)}
			x: f32 = 0 if split else 0.125
			wheel_begin(&c, {x = x, y = -1, which = 7}, .Wheel, {}, 100)
			palette_wheel(&c, &p, -1, 100)
			palette_position(&p, lay, p.count, 100 + gap)
			unit := 10.0 when ODIN_OS == .Darwin else f64(PALETTE_ROW_H)
			testing.expect_value(t, v.painted, unit)
			wheel_begin(&c, {y = -0.25, which = 7}, .Wheel, {}, 100 + gap)
			palette_wheel(&c, &p, -0.25, 100 + gap)
			testing.expect_value(t, v.offset, 1.25 * unit)
			testing.expect_value(t, v.goal, v.offset)
		}
	}

	// A direct list handler can run without a new wheel_begin.
	g := Wheel_Gesture {
		last = 100,
	}
	testing.expect(t, wheel_fine(&g, 280) && !wheel_fine(&g, 281) && !wheel_fine(&g, 99))

	// A different device or a gap after the X packet restores detents.
	for device in ([2]s.MouseID{7, 8}) {
		c := Canvas {
			w = 1280,
			h = 800,
		}
		p := Palette {
			active = true,
			count  = 64,
		}
		wheel_begin(&c, {x = 0.125, which = 7}, .Wheel, {}, 100)
		now: u64 = 281 if device == 7 else 101
		wheel_begin(&c, {y = -1, which = device}, .Wheel, {}, now)
		palette_wheel(&c, &p, -1, now)
		testing.expect(t, p.viewport.offset == 0 && p.viewport.goal == PALETTE_ROW_H)
	}
}

@(test)
wheel_ambiguous_first_paint :: proc(t: ^testing.T) {
	// With no initial X or Y fraction, a Windows/Linux whole step is
	// indistinguishable from a wheel detent. Take over a visible glide
	// at the displayed position, without reinstating the cancelled span.
	for gap in ([4]u64{4, 8, 17, 33}) {
		for paint in ([2]bool{false, true}) {
			v := List_Scroll {
				has_paint   = true,
				paint_scale = 2,
			}
			scroll_wheel(&v, -1, PALETTE_ROW_H, 1000, 100, fractional_rows = true)
			testing.expect(t, v.offset == 0 && v.goal == PALETTE_ROW_H)
			if paint {
				scroll_advance(&v, 100 + gap)
				v.painted = v.offset
				testing.expect(t, v.painted > 0 && v.painted < v.goal)
			}
			from := v.painted if paint else v.goal
			scroll_wheel(&v, -0.25, PALETTE_ROW_H, 1000, 100 + gap, fractional_rows = true)
			testing.expect_value(t, v.offset, from + 0.25 * PALETTE_ROW_H)
			testing.expect_value(t, v.goal, v.offset)
		}
	}
}

@(test)
navigation_cross_axis_burst :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	row_fixture(e)
	defer delete(e.grid.rows)
	c := Canvas {
		w = 1060,
		h = 680,
	}
	ev := s.MouseWheelEvent {
		mouse_x = 440,
		mouse_y = 180,
		x       = 0.125,
		y       = -1,
	}
	navigation_wheel(&c, e, ev, {})
	axis := &e.nav.tracks
	testing.expect_value(t, axis.motion.offset, f64(axis.step))
	testing.expect(t, axis.step > 0 && !lists_animating(e))
	sequencer_fixture(e)
	r := sequencer_dock_rows(e)
	ev.mouse_x, ev.mouse_y = f32(r.view.x + GUTTER + 8), f32(r.view.y + 4)
	ev.which = 2
	navigation_wheel(&c, e, ev, {})
	testing.expect_value(t, r.v.offset, f64(r.step))
	testing.expect(t, r.step > 0 && !lists_animating(e))
}
