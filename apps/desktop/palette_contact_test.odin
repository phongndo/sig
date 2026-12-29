package main

import "../../src/model"
import "../../src/plugins"
import "core:testing"
import s "vendor:sdl3"

@(test)
palette_contact_takeover :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{}
	c := Canvas {
		w = 1440,
		h = 900,
	}
	items: [48]Palette_Item
	for &item, i in items {item = {
			title = "Select",
			enabled = true,
			action = {op = .Track, row = i},
		}}
	p := &e.palette
	palette_open(p)
	palette_draw(&c, p, items[:], nil)
	list := palette_layout(&c, len(items)).list
	ev := s.MouseWheelEvent {
		integer_y = SCROLL_BEGAN,
		mouse_x   = f32(list.x + 8),
		mouse_y   = f32(list.y + 4 * PALETTE_ROW_H),
	}
	// The contact point anchors the gesture. A zero-delta contact alone
	// must not hover a new command after keyboard navigation.
	palette_move(p, items[:], 1)
	palette_draw(&c, p, items[:], nil)
	selected := p.selected
	navigation_wheel(&c, e, ev, {}, .Contact)
	palette_draw(&c, p, items[:], nil)
	testing.expect_value(t, p.selected, selected)
	testing.expect_value(t, c.wheel.y, int(ev.mouse_y))

	// Grip a detent between frames. Wait 32ms before the finger actually
	// moves and verify it starts exactly where the last frame was drawn.
	v := &p.viewport
	c.wheel = {}
	palette_wheel(&c, p, -1, 100)
	scroll_advance(v, 116)
	v.painted = v.offset
	last := v.offset
	palette_wheel(&c, p, -1, 124)
	testing.expect(t, v.goal > v.offset && v.offset > last)
	navigation_wheel(&c, e, ev, {}, .Contact)
	scroll_advance(v, 156)
	testing.expect(t, v.offset == last && v.goal == last)
	ev.integer_y, ev.y = SCROLL_CHANGED, -1
	navigation_wheel(&c, e, ev, {}, .Contact)
	testing.expect_value(t, v.offset, last + 10)
	ev.y = -0.05
	navigation_wheel(&c, e, ev, {}, .Momentum)
	testing.expect(t, abs(v.offset - last - 10.5) < 1e-6 && v.offset == v.goal)
}

@(test)
palette_device_contact_gaps :: proc(t: ^testing.T) {
	c: Canvas
	ev := s.MouseWheelEvent {
		integer_y = SCROLL_BEGAN,
		mouse_x   = 12,
		y         = -1,
	}
	// All packets were delivered in the same pump. A phase-less device
	// must neither inherit the trackpad's anchor nor its modifiers.
	ev.timestamp = 1_000_000_000
	testing.expect(t, wheel_begin(&c, ev, .Contact, s.KMOD_SHIFT, 5000))
	testing.expect(t, wheel_claim(&c.wheel, 42))
	ev.integer_y, ev.mouse_x = 0, 32
	ev.timestamp += 12_000_000
	testing.expect(t, wheel_begin(&c, ev, .Contact, {}, 5000))
	testing.expect(t, c.wheel.x == 32 && c.wheel.mod == {} && wheel_claim(&c.wheel, 43))
	ev.mouse_x = 56
	ev.timestamp += 100_000_000
	testing.expect(t, wheel_begin(&c, ev, .Contact, {}, 5000))
	testing.expect(t, c.wheel.x == 32 && wheel_claim(&c.wheel, 43))
	ev.timestamp += 300_000_000
	testing.expect(t, wheel_begin(&c, ev, .Contact, {}, 5000))
	testing.expect(t, c.wheel.x == 56 && wheel_claim(&c.wheel, 44))
	ev.integer_y = SCROLL_CHANGED
	testing.expect(t, !wheel_begin(&c, ev, .Contact, {}, 5000))
}

@(test)
contact_grips_only_visible_list :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	samples: [60]model.Sample
	project := model.Project {
		samples = samples[:],
	}
	e.current = &Snapshot{}
	e.current.project = &project
	c := Canvas {
		w  = 1280,
		h  = 800,
		mx = 10,
		my = 20,
	}
	contact :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor, r: List_Rows) {
		if !testing.expect(t, r.v != nil && rows_limit(r) > r.step * 4) {return}
		r.v^ = {
			has_paint = true,
			painted   = 10.25,
			offset    = f64(r.step) + 5,
			goal      = f64(r.step * 3),
		}
		r.first^ = 1
		ev := s.MouseWheelEvent {
			integer_y = SCROLL_BEGAN,
			mouse_x   = f32(r.view.x + 6),
			mouse_y   = f32(r.view.y - 1),
		}
		navigation_wheel(c, e, ev, {}, .Contact)
		testing.expect(t, r.v.goal != r.v.offset)
		ev.mouse_y += 6
		navigation_wheel(c, e, ev, {}, .Contact)
		testing.expect(t, r.first^ == 0 && r.v.offset == 10.25 && r.v.goal == 10.25)
		testing.expect(t, c.mx == 10 && c.my == 20)
	}
	g := &e.space.geometry
	g.visible[.Sounds] = true
	g.panel_rects[.Sounds] = {10, 80, 240, 280}
	contact(t, &c, e, browser_dock_rows(e))
	lib := Sound_List {
		count = 60,
	}
	e.browser.library, e.browser.list = true, &lib
	contact(t, &c, e, browser_dock_rows(e))
	e.settings.active = true
	e.outputs.count = 50
	contact(t, &c, e, settings_rows(e, settings_area(&c)))
	e.settings.page = .Shortcuts
	e.shortcuts.panel.count = 60
	contact(t, &c, e, settings_rows(e, settings_area(&c)))
	testing.expect(t, !e.shortcuts.panel.browsing)
	e.settings.active = false
	e.starter = {
		active = true,
		mode   = .Browse,
		count  = 60,
		row    = 4,
	}
	contact(t, &c, e, starter_pointer_rows(&c, &e.starter))
	testing.expect_value(t, e.starter.row, 4)
	e.starter.active = false
	catalog, page: Plugin_Job
	items: [1]plugins.Descriptor
	catalog.catalog.items = items[:]
	matches: [60]int
	b := &e.plugin
	b.active, b.catalog, b.page = true, &catalog, &page
	b.files.matches, b.files.count, b.params.count = matches[:], 60, 60
	panel := plugin_panel(&c)
	b.params.viewport.goal = 44
	contact(t, &c, e, plugin_rows(panel, b, false))
	testing.expect_value(t, b.params.viewport.goal, f64(44))
	contact(t, &c, e, plugin_rows(panel, b, true))
	b.bank.mode, b.bank.count, b.bank.row = .Browse, 40, 7
	contact(t, &c, e, preset_rows(panel, &b.bank))
	testing.expect(t, b.bank.row == 7 && !b.controls && b.job == nil && b.parameter_serial == 0)
}

@(test)
contact_axis_and_clock_switch :: proc(t: ^testing.T) {
	p: model.Project
	pattern: model.Pattern
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{}
	e.current.project = &p
	e.grid.pattern = &pattern
	g := &e.space.geometry
	g.group_count = 2
	g.groups[0].active, g.groups[0].rect = .Arrangement, {20, 40, 790, 199}
	g.groups[1].active, g.groups[1].rect = .Roll, {20, 244, 790, 396}
	e.nav.tracks = {
		step = 20,
		span = 100,
		limit = 400,
		painted = 35.5,
		motion = {offset = 50, goal = 80},
	}
	e.nav.keys = e.nav.tracks
	e.first_track, e.visible_keys, e.base = 4, 5, 119
	c := Canvas {
		w = 1060,
		h = 680,
	}
	ev := s.MouseWheelEvent {
		mouse_x   = 240,
		mouse_y   = 160,
		integer_y = SCROLL_BEGAN,
	}
	navigation_wheel(&c, e, ev, s.KMOD_SHIFT, .Contact)
	testing.expect_value(t, e.first_track, 4)
	navigation_wheel(&c, e, ev, {}, .Contact)
	testing.expect(t, e.first_track == 1 && e.nav.tracks.motion.offset == 35.5)
	testing.expect(t, e.nav.keys.motion.goal == 80 && e.base == 119)
	ev.mouse_y = 400
	navigation_wheel(&c, e, ev, {}, .Contact)
	testing.expect(t, e.base == 122 && e.nav.keys.motion.goal == 35.5)

	// AppKit's clock can be much older than SDL's. Switching either way
	// must not classify a discontinuity as a dense packet stream.
	pace := Frame_Pace {
		period = 8_333_333,
	}
	for stamp in ([7]u64{1, 2, 3, 0xfffffffffffffff0, 4, 5, 6}) {
		pace_packet(&pace, stamp)
		testing.expect(t, !pace_dense(pace))
	}
	pace_packet(&pace, 7)
	testing.expect(t, pace_dense(pace))
}
