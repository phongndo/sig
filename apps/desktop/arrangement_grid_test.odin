package main

import "../../src/model"
import pref "../../src/preferences"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

@(test)
arrangement_partial_bars :: proc(t: ^testing.T) {
	// A pickup, one full 5/8 bar, a shortened beat, 3/4 and a tiny 1/16
	// bar before the longest allowed signature.
	p := model.Project {
		meter_points = []model.Meter_Point {
			{tick = 2593, numerator = 5, denominator = 8},
			{tick = 5410, numerator = 3, denominator = 4},
			{tick = 8290, numerator = 1, denominator = 16},
			{tick = 8530, numerator = 8, denominator = 2},
		},
	}
	m := model.meter_map(&p)
	if !testing.expect(t, model.index_meters(m)) {return}
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{project = &p}
	e.bars = 4
	testing.expect_value(t, timeline_window(e), Time_Window{0, 8290})
	e.start = 1
	testing.expect_value(t, timeline_window(e), Time_Window{2593, 8530 - 2593})
	testing.expect_value(t, section_duration(e, {0, 5410}), "3 bars")
	testing.expect_value(t, section_duration(e, {4993, 5410}), "1 bar")
	testing.expect_value(t, section_duration(e, {3073, 4033}), "2 beats")
	testing.expect_value(t, section_duration(e, {2220, 6060}), "3840 ticks")
	testing.expect_value(t, automation_position(e, 2592), "1:3:672")
	testing.expect_value(t, automation_position(e, 2593), "2:1:000")
	testing.expect_value(t, automation_position(e, 5409), "3:1:416")
	testing.expect_value(t, automation_position(e, 5410), "4:1:000")

	// Halfway over a partial beat or bar belongs to the new downbeat.
	testing.expect_value(t, nearest_grid(m, 2256.49, GRID_BEAT), 1920)
	testing.expect_value(t, nearest_grid(m, 2256.5, GRID_BEAT), 2593)
	testing.expect_value(t, nearest_grid(m, 5201.5, GRID_BAR), 5410)
	testing.expect_value(t, nearest_grid(m, 5201.5, GRID_BAR, true), 4993)
	testing.expect_value(t, nearest_grid(m, 2814, STEP), 2833)
	testing.expect_value(t, nearest_grid(m, 2814, 1), 2814)
	testing.expect_value(t, grid_nudge(e, 4993, 1), 5410)
	testing.expect_value(t, grid_nudge(e, 5410, -1), 4993)
	testing.expect_value(t, grid_nudge(e, 2593, -1), 1920)
	testing.expect_value(t, grid_nudge(e, 2593, 1), 3073)
	e.nav.timeline = {2400.25, 4000}
	testing.expect_value(t, grid_drag(e, 4993 + 23, 104, 1000, GRID_BEAT), 5410 + 23)
	testing.expect_value(t, grid_drag(e, 5410 - 23, -104, 1000, GRID_BEAT), 4993 - 23)
	testing.expect_value(t, grid_drag(e, 5410 - 23, 0, 1000, GRID_BEAT), 5410 - 23)
	testing.expect_value(t, grid_drag(e, 5410, -104, 1000, 1), 4994)

	// Resize from inside a truncated beat to the next reachable edge,
	// preserving the end's 31-tick delay relative to its grid line.
	testing.expect_value(t, grid_min_length(e, 2201, 903, GRID_BEAT), 2593 + 31 - 2201)
	testing.expect_value(t, grid_min_length(e, 2201, 121, GRID_BEAT), 121)

	// A drop must not jump outside a cropped view. An entirely off-grid
	// window deliberately falls back to free placement.
	g := &e.space.geometry
	g.visible[.Arrangement] = true
	g.panel_rects[.Arrangement] = {30, 120, GUTTER + 1000 + PAD, 320}
	x, y := 30 + GUTTER, 120 + TABS
	testing.expect_value(t, file_target(e, x, y, true).tick, 2593)
	testing.expect_value(t, file_target(e, x + 999, y, true).tick, 6370)
	set_timeline(e, {2640.125, 300})
	drop := file_target(e, x + 500, y, true)
	testing.expect(t, drop.valid && !drop.snapped && drop.tick == 2790)
	v := timeline_window(e)
	set_timeline(e, v, 0.75, 1, 20)
	testing.expect_value(t, timeline_window(e), Time_Window{8640.125, 300})
	set_timeline(e, timeline_window(e), 0.75, 1, -20)
	testing.expect_value(t, timeline_window(e), v)
	// The lower limit stays put even when the anchor straddles the
	// shortest and longest meters. Every tick can be hit at this zoom.
	set_timeline(e, {7929.25, 1200}, 0.5, 100)
	fine := Time_Window{8409.25, STEP}
	testing.expect_value(t, timeline_window(e), fine)
	testing.expect(t, !command_item(e, .ViewZoomIn).enabled)
	testing.expect_value(t, bar_under_pointer(e, time_x(fine, 8530, 641), 641).number, 6)
	c := Canvas {
		w = LEFT + PAD + 641,
	}
	for tick in 8410 ..< 8650 {
		px := timeline_x(&c, e, tick)
		testing.expect_value(t, ruler_tick(&c, e, px, 1), tick)
	}
	set_timeline(e, fine, 0.5, 1, 1)
	testing.expect_value(t, timeline_window(e), Time_Window{8649.25, STEP})
	set_timeline(e, fine, 0, 1, 1e8)
	testing.expect_value(t, timeline_window(e), Time_Window{model.MAX_TICK - STEP, STEP})

	e.settings.current.follow_playhead = true
	transport_play(&e.rt)
	set_timeline(e, {8530.25, 300.5})
	for tick in ([7]int{8531, 8829, 8830, 8831, 11717, 11718, 8290}) {
		e.tick = tick
		follow_position(e)
		first, last := visible_ticks(timeline_window(e))
		testing.expect(t, first <= tick && tick < last)
	}
}

@(test)
arrangement_dense_grid :: proc(t: ^testing.T) {
	// An entire cluster of one-tick changes can share a single pixel.
	// Zoomed out, a million-bar song must not visit every placement.
	p := model.Project {
		meter_points = make([]model.Meter_Point, model.MAX_METER_POINTS),
	}
	defer delete(p.meter_points)
	for &pt, i in p.meter_points {pt = {
			tick        = i + 1,
			numerator   = 1,
			denominator = 16,
		}}
	if !testing.expect(t, model.index_meters(model.meter_map(&p))) {return}
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{project = &p}
	for view in ([4]Time_Window{{0, model.MAX_TICK}, {0, 16384}, {931.4, 810.5}, {model.MAX_TICK - 240, 240}}) {
		r := timeline_ruler(e, view, 640)
		x0, label, count := -100, -100, 0
		for {
			b, x, major := ruler_next(&r)
			if b.number == 0 {break}
			if !testing.expect(t, (count == 0 || x > x0) && x < 640 && count < 100) {break}
			testing.expect_value(t, x, time_x(view, b.start, 640))
			if major {
				testing.expect(t, x - label >= 36)
				label = x
			}
			x0 = x
			count += 1
		}
		testing.expect(t, count > 0)
	}
}

@(test)
arrangement_meter_gestures :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-meter-gestures-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	edit(
		e,
		`{"op":"meter.set","tick":2593,"numerator":5,"denominator":8},` +
		`{"op":"meter.set","tick":5410,"numerator":3,"denominator":4}`,
	)
	if !testing.expect(t, !e.error && len(e.current.project.meter_points) == 2) {return}
	e.bars = 4
	e.settings.current = pref.settings_default()
	c := Canvas {
		w  = LEFT + PAD + 960,
		h  = 900,
		my = LANES + 12,
	}
	set_timeline(e, {0, 9600})
	rev := e.current.revision

	// A bar beginning between pixels is drawn and double-clicked on the
	// same pixel. Its length must stop at the next signature, not 5/8.
	c.mx = timeline_x(&c, e, 4993)
	press(&c, e, {op = .Seek}, false, {}, true)
	if !testing.expect(t, e.drag.clip.mode == .Bar && e.drag.value == 4993) {return}
	release(e)
	if !testing.expect(t, e.grid.clip.tick == 4993 && e.grid.pattern.length == 417) {return}
	testing.expect_value(t, e.current.revision, rev + 1)

	// Elastic resize uses the meter at the end, crossing from 5/8 to 3/4.
	c.mx = timeline_x(&c, e, 5410)
	press(&c, e, {op = .Move, col = 1, grip = true}, false)
	c.mx += 80
	motion(&c, e)
	release(e)
	testing.expect_value(t, e.grid.pattern.length, 417 + 960)
	dispatch(e, {op = .Undo})
	testing.expect_value(t, e.grid.pattern.length, 417)
	dispatch(e, {op = .Variation, delta = int(Variation.Repeat)})
	testing.expect_value(t, e.grid.clip.tick, 5410)
	dispatch(e, {op = .Variation, delta = int(Variation.Clone)})
	testing.expect_value(t, e.grid.clip.tick, 8290)

	// The new track starts with the actual pickup in one transaction.
	before := e.current.revision
	dispatch(e, {op = .Variation, delta = int(Variation.New)})
	testing.expect_value(t, e.current.revision, before + 1)
	testing.expect(t, e.grid.clip.tick == 0 && e.grid.pattern.length == 2593)
	dispatch(e, {op = .Undo})
	testing.expect_value(t, len(e.current.project.tracks), 1)

	c.mx, c.my = LEFT + 264, LANES - 15
	press(&c, e, {op = .Ruler}, false, TEST_PRIMARY)
	c.mx = LEFT + 530
	motion(&c, e)
	release(e)
	testing.expect_value(t, selection(&e.rt), Section{2593, 5410})
	c.mx = LEFT + 274
	press(&c, e, {op = .Ruler}, false)
	testing.expect_value(
		t,
		display_frame(e),
		model.frame(2740, model.clock(e.current.project), RATE),
	)
	cancel_drag(e)
	press(&c, e, {op = .Ruler}, true, s.KMOD_SHIFT)
	testing.expect(t, e.tempo.open && e.tempo.tick == 2593)
	key_event(e, {key = s.K_ESCAPE})
	press(&c, e, {op = .Ruler}, true, s.KMOD_SHIFT | s.KMOD_ALT)
	testing.expect(t, e.tempo.open && e.tempo.tick == 2740)
	key_event(e, {key = s.K_ESCAPE})

	// Automation insertion, coarse nudging and dragging use the exact
	// same lines as clips. A one-tick nudge survives a direction change.
	dispatch(e, automation_action(.Gain, 0))
	b := automation_plot(&c, layout(&c, e))
	c.mx, c.my = LEFT + 497, automation_y(b, -12, false)
	press(&c, e, automation_action(.Point, 0), false)
	release(e)
	if !testing.expect(t, len(automation_current(e).points) == 1) {return}
	testing.expect_value(t, automation_current(e).points[0].tick, 4993)
	key_event(e, {key = s.K_RIGHT, mod = s.KMOD_SHIFT})
	key_event(e, {key = s.K_RIGHT})
	testing.expect_value(t, automation_current(e).points[0].tick, 5411)
	c.mx = timeline_x(&c, e, 5411)
	press(&c, e, automation_action(.Point, 0, 0), false)
	c.mx -= 42
	motion(&c, e)
	release(e)
	testing.expect_value(t, automation_current(e).points[0].tick, 4994)
	dispatch(e, automation_action(.Toggle))

	// Stale grid gestures must not apply after replacing a signature.
	c.mx, c.my = LEFT + 274, LANES + 12
	press(&c, e, {op = .Seek}, false, s.KMOD_SHIFT)
	c.mx += 52
	motion(&c, e)
	testing.expect(
		t,
		e.drag.clip.mode == .Draw && e.drag.value == 2593 && e.drag.clip.length == 480,
	)
	rev = e.current.revision
	edit(e, `{"op":"meter.remove","tick":2593}`)
	testing.expect(t, !e.error && e.drag.action.op == .None)
	release(e)
	testing.expect_value(t, e.current.revision, rev + 1)
}
