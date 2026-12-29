package main

import "../../src/model"
import "core:testing"
import s "vendor:sdl3"

@(test)
scroll_surface_palette :: proc(t: ^testing.T) {
	p := model.Project {
		tempo_milli = 120_000,
	}
	e := Editor {
		current = &Snapshot{project = &p},
	}
	c := Canvas {
		w = 1440,
		h = 900,
	}
	items: [69]Palette_Item
	for &item, i in items {item = {
			title = "Select",
			enabled = true,
			action = {op = .Track, row = i},
		}}
	palette_open(&e.palette)
	a: Action
	v := &e.palette
	area := palette_layout(&c, len(items)).list
	palette_draw(&c, v, items[:], &a)
	ev := s.MouseWheelEvent {
		mouse_x   = f32(area.x + 12),
		mouse_y   = f32(area.y + 2),
		integer_y = SCROLL_BEGAN,
	}
	navigation_wheel(&c, &e, ev, {}, .Contact)
	// Fractions must accumulate across multiple 128-event batches.
	ev.integer_y, ev.y = SCROLL_CHANGED, -0.01
	for _ in 0 ..< 360 {navigation_wheel(&c, &e, ev, {}, .Contact)}
	// A final horizontal packet must not discard the vertical gesture.
	ev.x, ev.y = 0.01, 0
	navigation_wheel(&c, &e, ev, {}, .Contact)
	ev.x, ev.y = 0, -0.5
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	palette_draw(&c, v, items[:], &a)
	testing.expect_value(t, v.drawn_y, 41)
	testing.expect_value(t, a.row, 43 / PALETTE_ROW_H)
	// Key takeover cancels queued packets, including native changed events.
	c.wheel = {}
	palette_page(v, items[:], s.K_END)
	navigation_wheel(&c, &e, ev, {}, .Contact)
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	palette_draw(&c, v, items[:], &a)
	testing.expect(t, v.selected == 68 && !v.browsing)
	// A wheel packet and press can arrive in the same batch. Hit-test
	// the last displayed row before advancing the viewport.
	last := a.row
	ev.integer_y, ev.y = SCROLL_BEGAN, 4
	navigation_wheel(&c, &e, ev, {}, .Contact)
	c.pressed = true
	palette_draw(&c, v, items[:], &a)
	testing.expect_value(t, a.row, last)
}

@(test)
scroll_surface_ownership :: proc(t: ^testing.T) {
	tracks: [21]model.Track
	samples: [40]model.Sample
	p := model.Project {
		tempo_milli = 120000,
		tracks      = tracks[:],
		samples     = samples[:],
	}
	e := Editor {
		current = &Snapshot{project = &p},
	}
	c := Canvas {
		w = 1250,
		h = 750,
	}
	g := &e.space.geometry
	g.group_count = 1
	group := &g.groups[0]
	group.rect = {0, HEADER, 1250, 620}
	group.active = .Mixer
	g.visible[.Mixer] = true
	m := &e.mix
	m.bank_area = {10, 160, 720, 300}
	bind_rows(&m.bank, 0, len(tracks), 140, 840)
	m.visible, m.rows, m.count = 6, 5, 12
	m.list_step, m.list_area = 28, {750, 160, 300, 190}
	ev := s.MouseWheelEvent {
		mouse_x   = 770,
		mouse_y   = 180,
		integer_y = SCROLL_BEGAN,
		y         = -0.1,
	}
	navigation_wheel(&c, &e, ev, {}, .Contact)
	testing.expect(t, m.first == 0 && m.offset == 0)
	ev.integer_y = SCROLL_CHANGED
	for _ in 0 ..< 27 {navigation_wheel(&c, &e, ev, {}, .Contact)}
	testing.expect(t, m.first == 0 && m.offset == 1)
	// Cursor moves over the bank during the coast, then the list is
	// closed. Momentum must stay on the list or stop, never bank tracks.
	c.mx, c.my = 60, 220
	ev.y = -2.8
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	testing.expect(t, m.offset == 2 && m.first == 0 && c.mx == 60 && c.my == 220)
	m.list_area = {}
	m.bank_area.w = 1000 // closing an overlay uncovers strips at the gesture origin
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	testing.expect(t, m.offset == 2 && m.first == 0 && m.bank.motion.offset == 0)
	ev.mouse_x, ev.integer_y, ev.y = 60, SCROLL_BEGAN, -14
	navigation_wheel(&c, &e, ev, {}, .Contact)
	testing.expect(t, m.first == 1 && e.first_track == 0)
	ev.integer_y = SCROLL_CANCELLED
	navigation_wheel(&c, &e, ev, {}, .Contact)
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	testing.expect_value(t, m.first, 1)
	group.active = .Custom1
	e.space.block_limit[0] = 100
	ev.integer_y, ev.y = SCROLL_BEGAN, -0.025
	navigation_wheel(&c, &e, ev, {}, .Contact)
	for _ in 0 ..< 7 {navigation_wheel(&c, &e, ev, {}, .Momentum)}
	testing.expect_value(t, e.space.block_scroll[0], 2)
	group.active = .Custom2
	e.space.block_limit[1] = 100
	ev.y = -20
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	testing.expect_value(t, e.space.block_scroll[1], 0)
	navigation_wheel(&c, &e, ev, {}, .Contact)
	testing.expect_value(t, e.space.block_scroll[1], 100)
	group.active = .Sequencer
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)
	g.visible[.Mixer] = false
	g.visible[.Sequencer], g.panel_rects[.Sequencer] = true, group.rect
	e.grid.pattern = &model.Pattern{}
	ev.mouse_y = 220
	ev.y = -0.2
	navigation_wheel(&c, &e, ev, {}, .Contact)
	testing.expect_value(t, e.grid.row, 0)
	ev.integer_y, ev.y = SCROLL_CHANGED, -2
	navigation_wheel(&c, &e, ev, {}, .Contact)
	testing.expect_value(t, e.grid.row, 0)
	testing.expect(t, abs(e.nav.step_motion.offset - 22) < 0.001)
	names: [20]string
	e.space.menu, e.space.names = true, names[:]
	ev.integer_y, ev.y = SCROLL_BEGAN, -0.1
	navigation_wheel(&c, &e, ev, {}, .Contact)
	testing.expect_value(t, e.space.scroll, 0)
	ev.y = -2.5
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	testing.expect_value(t, e.space.scroll, 1)
	e.space.menu = false
	tempo := tempo_box()
	ev.mouse_x, ev.mouse_y = f32(tempo.x + 1), f32(tempo.y + 1)
	navigation_wheel(&c, &e, ev, {}, .Contact)
	testing.expect(t, c.wheel.owner == 0 && !e.error && p.tempo_milli == 120_000)
}

@(test)
scroll_surface_comparison :: proc(t: ^testing.T) {
	samples: [32]model.Sample
	project := model.Project {
		samples = samples[:],
	}
	e := Editor {
		current = &Snapshot{project = &project},
		swap = {active = true, source = 4, target = 9},
	}
	c := Canvas {
		w = 1200,
		h = 700,
	}
	e.space.geometry.visible[.Sounds] = true
	e.space.geometry.panel_rects[.Sounds] = {10, 80, 240, 280}
	ev := s.MouseWheelEvent {
		integer_y = SCROLL_BEGAN,
		mouse_x   = 82,
		mouse_y   = 175,
		y         = -3.5,
	}
	navigation_wheel(&c, &e, ev, {}, .Contact)
	c.mx, c.my = 772, 360
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	testing.expect_value(t, e.browser.project_scroll.offset, f64(70))
	testing.expect(
		t,
		e.swap.active && e.swap.source == 4 && e.swap.target == 9 && !transport_running(&e.rt),
	)
	e.swap.active = false
	palette_open(&e.palette)
	e.palette.count, e.palette.visible = 60, 10
	navigation_wheel(&c, &e, ev, {}, .Momentum)
	testing.expect(t, !e.palette.browsing && e.palette.viewport.offset == 0)
}

// SDL on Windows and Wayland reports 120ths of a detent in x/y, with
// no gesture phase. The integer fields need not agree with each packet.
@(test)
scroll_unphased_surface :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	samples: [40]model.Sample
	e.current = &Snapshot{}
	e.current.project = &model.Project{tempo_milli = 120000, samples = samples[:]}
	reindex(&e.grid, e.current.project)
	defer delete(e.grid.rows)
	c := Canvas {
		w = 1060,
		h = 680,
	}
	g := &e.space.geometry
	g.group_count = 1
	group := &g.groups[0]
	group.rect, group.active = {0, HEADER, 1000, 600}, .Sequencer
	g.visible[.Sequencer], g.panel_rects[.Sequencer] = true, group.rect
	e.grid.pattern = &model.Pattern{}
	ev := s.MouseWheelEvent {
		mouse_x = 120,
		mouse_y = 210,
		y       = -15.0 / 120,
	}
	// WM_MOUSEHWHEEL and XInput2 can interleave single-axis events.
	for _ in 0 ..< 8 {
		navigation_wheel(&c, e, ev, {})
		horizontal := ev
		horizontal.x, horizontal.y = 0.125, 0
		navigation_wheel(&c, e, horizontal, {})
	}
	testing.expect_value(t, e.grid.row, 0)
	testing.expect_value(t, e.nav.step_motion.offset, f64(19))
	group.active = .Custom1
	e.space.block_limit[0] = 400
	for _ in 0 ..< 8 {navigation_wheel(&c, e, ev, {})}
	testing.expect_value(t, e.space.block_scroll[0], 24)
	names: [32]string
	e.space.menu, e.space.names = true, names[:]
	for _ in 0 ..< 8 {navigation_wheel(&c, e, ev, {})}
	testing.expect_value(t, e.space.scroll, 1)
	e.space.menu = false

	// Capture any attempted writes without creating a project or worker.
	e.writes.job = &Edit_Job{}
	b := tempo_box()
	ev.mouse_x, ev.mouse_y = f32(b.x + 1), f32(b.y + 1)
	navigation_wheel(&c, e, ev, {})
	ev.y = -1
	navigation_wheel(&c, e, ev, {})
	testing.expect_value(t, e.writes.count, 0)
	// A separate mouse can still adjust BPM with an actual detent.
	ev.which = 2
	navigation_wheel(&c, e, ev, {})
	testing.expect_value(t, e.writes.count, 1)
	testing.expect_value(t, e.writes.queue[0].action.op, Operation.Tempo)
}

@(test)
scroll_unphased_boundaries :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	c: Canvas
	names: [32]string
	e.space.menu, e.space.names = true, names[:]
	first := &e.space.scroll
	// Supply deterministic dispatch times, including a clock reset.
	add :: proc(c: ^Canvas, e: ^Editor, dy: f32, now: u64, device: s.MouseID = 0) {
		ev := s.MouseWheelEvent {
			which = device,
			y     = dy,
		}
		wheel_begin(c, ev, .Wheel, {}, now)
		panel_scroll(c, e, 1 if dy > 0 else -1, f64(dy))
	}
	add(&c, e, -0.5, 100)
	add(&c, e, -0.5, 281)
	add(&c, e, -0.5, 100)
	add(&c, e, -0.5, 103, 1)
	testing.expect_value(t, first^, 0)
	// Integral packets inside the same burst count without consuming
	// or resetting the partial detent. Exactly 180 ms still counts.
	add(&c, e, -1, 110, 1)
	add(&c, e, -0.5, 290, 1)
	testing.expect_value(t, first^, 2)
	add(&c, e, -0.75, 291, 1)
	wheel_keyboard(&c, &e.palette)
	add(&c, e, -0.25, 292, 1)
	testing.expect_value(t, first^, 2)
	// An AppKit tail cannot inherit an unphased surface identity.
	testing.expect(t, !wheel_begin(&c, {}, .Momentum, {}, 293))
	// Pressing against an edge discards outward pressure immediately.
	add(&c, e, 2.75, 294, 1)
	testing.expect_value(t, first^, 0)
	add(&c, e, -1, 295, 1)
	testing.expect_value(t, first^, 1)
	// Crossing a panel or passing through a control without a target
	// ends the old remainder. Even an intervening mouse click clears it.
	add(&c, e, -0.75, 300, 1)
	e.space.menu = false
	wheel_begin(&c, {which = 1, y = -0.25}, .Wheel, {}, 301)
	e.space.menu = true
	add(&c, e, -0.25, 302, 1)
	testing.expect_value(t, first^, 1)
	c.wheel = {}
	add(&c, e, -0.75, 303, 1)
	testing.expect_value(t, first^, 1)
	// A classic detent on a fresh device retains the one-step path.
	add(&c, e, -1, 304, 2)
	testing.expect_value(t, first^, 2)

	// Fine 120th-unit packets count in either direction. The final
	// step should land exactly even though SDL represents them in f32.
	for n in ([6]int{3, 8, 15, 24, 60, 120}) {
		c.wheel = {}
		for sign in ([2]int{-1, 1}) {
			start := first^
			for i in 0 ..< n {
				add(&c, e, f32(sign) / f32(n), 500 + u64(i + (n if sign > 0 else 0)))
				testing.expect_value(t, first^, start - sign * int(i == n - 1))
			}
		}
	}
}
