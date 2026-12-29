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
	e.nav.step_height = 22
	ev.y = -0.2
	navigation_wheel(&c, &e, ev, {}, .Contact)
	testing.expect_value(t, e.grid.row, 0)
	ev.integer_y, ev.y = SCROLL_CHANGED, -2
	navigation_wheel(&c, &e, ev, {}, .Contact)
	testing.expect_value(t, e.grid.row, 1)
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
