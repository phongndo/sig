package main

import "../../src/model"
import "core:testing"
import s "vendor:sdl3"

@(test)
scroll_frame_deadline :: proc(t: ^testing.T) {
	for hz in ([5]int{60, 90, 120, 144, 240}) {
		period := i64(1_000_000_000 / hz)
		p := Frame_Pace {
			period = period,
		}
		// Ordinary SDL wheel events at the refresh rate never defer submission.
		for i in 0 ..< 8 {
			pace_packet(&p, u64(i + 1) * u64(period))
			pace_present(&p, i64(i) * period, i64(i) * period + 1, i64(i + 1) * period)
			testing.expect_value(t, p.shift, i64(0))
		}
		for i in 0 ..< 4 {pace_packet(&p, u64(period * i64(20 + i) / 2))}
		// The first input wakes immediately. A blocked submission lets the
		// next frame collect more packets, never past the same deadline.
		testing.expect_value(t, pace_wait(p, 0), i32(0))
		pace_present(&p, 0, 500_000, period)
		testing.expect_value(t, p.shift, period / 3)
		wait := pace_wait(p, period)
		testing.expect_value(t, wait, i32(period / 3_000_000))
		testing.expect_value(t, pace_wait(p, period + 1_000_000), wait - 1)
		testing.expect_value(t, pace_wait(p, p.deadline + 1), i32(0))
		// No drawable stalls, even on a heavily loaded renderer.
		for i in 1 ..= 6 {
			end := i64(i + 1) * period
			pace_present(&p, end - period, end - 100_000, end)
		}
		testing.expect_value(t, p.shift, i64(0))
		// A suspension or a slow frame must never build up timing debt.
		pace_present(&p, 0, 1, period)
		pace_present(&p, period, period + 1, 8 * period)
		testing.expect_value(t, p.shift, i64(0))
		testing.expect_value(t, p.deadline, i64(0))
		pace_packet(&p, u64(period * 200))
		testing.expect(t, !pace_dense(p))
	}
}

@(test)
scroll_first_packet_deadline :: proc(t: ^testing.T) {
	for hz in ([5]int{60, 90, 120, 144, 240}) {
		period := i64(1_000_000_000 / hz)
		p := Frame_Pace {
			period = period,
		}
		// AppKit's timestamp is unrelated to SDL's presentation clock.
		boot :: u64(1) << 63
		for i in 0 ..< 4 {
			pace_packet(&p, boot + u64(i) * u64(period), true)
			end := i64(i + 1) * period
			pace_present(&p, end - period, end - period + 500_000, end)
			if i < 3 {testing.expect_value(t, p.shift, i64(0))}
		}
		limit := min(period / 2, 4_500_000)
		testing.expect_value(t, p.shift, limit)
		testing.expect_value(t, p.deadline, period * 4 + limit)
		testing.expect(t, !p.gather) // Never wait again after the first event.
		for i in 4 ..< 8 {
			pace_packet(&p, boot + u64(i) * u64(period), true)
			end := i64(i + 1) * period
			pace_present(&p, end - period, end - 100_000, end)
		}
		testing.expect_value(t, p.shift, i64(0))
		// Slow precise input shouldn't hold frames. Dense input can batch.
		for i in 0 ..< 4 {pace_packet(&p, boot + u64(period) * u64(9 + i * 2), true)}
		pace_present(&p, 0, 1, period)
		testing.expect_value(t, p.shift, i64(0))
		for i in 0 ..< 4 {pace_packet(&p, boot + u64(period) * u64(32 + i) / 2, true)}
		pace_present(&p, 0, 1, period)
		testing.expect(t, p.gather && p.shift == period / 3)
		pace_packet(&p, 1)
		testing.expect(t, !p.gather && p.deadline == 0 && p.period == period)
		pace_packet(&p, boot, true)
		testing.expect_value(t, p.packets[2], u64(0))
		pace_packet(&p, boot - 1, true)
		testing.expect_value(t, p.packets[2], u64(0))
	}
}

// The first touch may stop a fling without any delta. Keep that receipt,
// then reject both kinds of late packet until a new gesture begins.
@(test)
scroll_after_grab :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	e.current = &e.slots[0]
	e.current.project = &model.Project{}
	c := Canvas {
		w = 1440,
		h = 900,
	}
	p := &e.palette
	palette_open(p)
	items := command_items(e)
	palette_draw(&c, p, items, nil)
	ev := s.MouseWheelEvent {
		integer_y = SCROLL_BEGAN,
		mouse_x   = 600,
		mouse_y   = 350,
	}
	testing.expect(t, navigation_wheel(&c, e, ev, {}, .Contact))
	ev.y, ev.integer_y = -5, SCROLL_CHANGED
	testing.expect(t, navigation_wheel(&c, e, ev, {}, .Contact))
	palette_draw(&c, p, items, nil)
	testing.expect(t, navigation_wheel(&c, e, ev, {}, .Momentum))
	wheel_keyboard(&c, p)
	key_event(e, {key = s.K_DOWN})
	palette_draw(&c, p, items, nil)
	selected, offset := p.selected, p.viewport.offset
	for i in 0 ..< 12 {
		ev.timestamp = u64(i + 1) * 8_333_333
		testing.expect(t, !navigation_wheel(&c, e, ev, {}, .Momentum))
		testing.expect(t, !navigation_wheel(&c, e, ev, {}, .Contact))
	}
	testing.expect(t, p.selected == selected && p.viewport.offset == offset && c.wheel.owner == 0)
	ev.integer_y = SCROLL_BEGAN
	testing.expect(t, navigation_wheel(&c, e, ev, {}, .Contact))
	testing.expect(t, p.viewport.offset > offset)
	ev.integer_y = SCROLL_CANCELLED
	testing.expect(t, !navigation_wheel(&c, e, ev, {}, .Contact))
	testing.expect(t, !navigation_wheel(&c, e, ev, {}, .Momentum))
	c.pressed = true
	ev.integer_y = SCROLL_BEGAN
	testing.expect(t, !navigation_wheel(&c, e, ev, {}, .Contact))
}

@(test)
scroll_discarded_tail :: proc(t: ^testing.T) {
	p := Frame_Pace {
		period = 8_333_333,
	}
	redraw := false
	for i in 1 ..= 5 {
		testing.expect(t, pace_event(&p, &redraw, .Precise, u64(i) * 4_000_000))
	}
	pace_present(&p, 0, 1, p.period)
	testing.expect(t, p.shift > 0 && redraw)
	// A discarded event cannot cancel a redraw already requested by
	// another source in this batch, but it ends the scroll wait.
	testing.expect(t, !pace_event(&p, &redraw, .Discarded, 24_000_000))
	testing.expect(t, p == {} && redraw)
	redraw = false
	for i in 1 ..= 8 {
		testing.expect(t, !pace_event(&p, &redraw, .Discarded, u64(i) * 8_000_000))
	}
	testing.expect(t, !redraw && p == {})
	testing.expect(t, !pace_event(nil, &redraw, .Other, 0) && redraw)
	redraw = false
	testing.expect(t, pace_event(nil, &redraw, .Wheel, 0) && redraw)
}
