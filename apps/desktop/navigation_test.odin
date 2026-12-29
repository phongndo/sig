package main

import "../../src/model"
import ws "../../src/workspace"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

// Exercise real hit testing with a fractional window, a viewport offset and
// a moving playhead. The last pixel before the next cell stays in this one.
verify_navigation :: proc(t: ^testing.T, c: ^Canvas) {
	if !testing.expect(t, configure_snapshot(c, 1060, 680, 1)) {return}
	p := model.Project {
		tempo_milli = 137500,
		samples     = []model.Sample{{id = "hat"}},
		patterns    = []model.Pattern{{id = "p", length = 4 * model.BAR}},
		clips       = []model.Clip{{pattern = "p"}},
	}
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{project = &p}
	e.view = .Roll
	e.base = 53
	e.roll.grid = 2
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)
	set_roll_window(e, {model.BAR + 77.32, 1799.6})
	v := enter_panel(c, .Roll, {140, 30, 786, 520}, true)
	defer leave_panel(c, v, true)
	l := layout(c, e)
	c.my = l.pad_top + l.height / 2
	tick := model.BAR + 4 * snap_ticks(e)
	for head in ([3]int{0, tick, tick + 800}) {
		e.frame, e.tick = model.frame(head, p.tempo_milli, RATE), head
		for x, j in ([4]int{LEFT, roll_x(c, e, tick), roll_x(c, e, tick + snap_ticks(e)) - 1, roll_x(c, e, tick + snap_ticks(e))}) {
			c.mx = x
			a: Action
			roll_grid(c, e, l, &a)
			cols := [4]int{0, 4, 4, 5}
			col := cols[j]
			if !testing.expect(t, a.op == .Pitch && a.delta == -1 && a.col == col) {return}
			press(c, e, a, false)
			testing.expect_value(t, e.drag.roll.anchor, model.BAR + col * snap_ticks(e))
			cancel_drag(e)
		}
	}
	c.mx = roll_x(c, e, tick)
	c.my = l.pad_top - 12
	a: Action
	roll_ruler(c, e, l, &a)
	testing.expect(t, a.op == .Seek && a.seek == .Piano && abs(a.delta - tick) < 4)
}

@(test)
navigation_inputs :: proc(t: ^testing.T) {
	tracks: [16]model.Track
	p := model.Project {
		tempo_milli = 120000,
		tracks      = tracks[:],
		patterns    = []model.Pattern{{id = "p", length = 5 * model.BAR}},
		clips       = []model.Clip{{pattern = "p"}},
	}
	e := Editor {
		current      = &Snapshot{project = &p},
		bars         = 8,
		base         = 60,
		visible_keys = 12,
	}
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)
	c := Canvas {
		w = 1260,
		h = 730,
	}
	e.space.ready = true
	e.space.tree = ws.single(.Arrangement)
	arrange_panels(&c, &e)
	w := c.w - GUTTER - PAD
	x := 431
	ev := s.MouseWheelEvent {
		mouse_x = f32(x + GUTTER),
		mouse_y = f32(LANES + 18),
		y       = 0.25,
	}
	start := timeline_window(&e)
	anchor := time_at(start, x, w)
	for _ in 0 ..< 4 {navigation_wheel(&c, &e, ev, s.KMOD_GUI)}
	zoom := timeline_window(&e)
	testing.expect(t, zoom.span < start.span && abs(time_at(zoom, x, w) - anchor) < 0.000001)
	ev.y = -1
	navigation_wheel(&c, &e, ev, s.KMOD_CTRL)
	testing.expect(t, abs(timeline_window(&e).span - start.span) < 0.000001)
	ev.x, ev.y = 0.125, -0.25
	for _ in 0 ..< 4 {navigation_wheel(&c, &e, ev, {})}
	v := timeline_window(&e)
	testing.expect(t, e.first_track == 1 && abs(v.first - start.span * 24 / f64(w)) < 0.000001)
	ev.x, ev.y = 0, -1
	navigation_wheel(&c, &e, ev, s.KMOD_SHIFT)
	testing.expect(t, timeline_window(&e).first > v.first && e.first_track == 1)
	e.drag.action.op = .Seek
	v = timeline_window(&e)
	navigation_wheel(&c, &e, ev, s.KMOD_CTRL)
	testing.expect_value(t, timeline_window(&e), v)
	e.drag = {}

	// SDL magnification is incremental. Capture the initial target and
	// anchor, even if the pointer drifts while the fingers are spreading.
	pinch: s.PinchFingerEvent
	pinch.type = .PINCH_BEGIN
	navigation_pinch(&c, &e, pinch)
	pinch.type, pinch.scale = .PINCH_UPDATE, 2
	c.mx += 136
	for _ in 0 ..< 2 {navigation_pinch(&c, &e, pinch)}
	after := timeline_window(&e)
	testing.expect(t, abs(after.span - v.span / 4) < 0.000001)
	testing.expect(t, abs(time_at(v, x, w) - time_at(after, x, w)) < 0.000001)
	pinch.type = .PINCH_END
	navigation_pinch(&c, &e, pinch)
	testing.expect(t, !e.nav.pinching)
	e.space.tree = ws.single(.Roll)
	arrange_panels(&c, &e)
	ev.y = 4
	navigation_wheel(&c, &e, ev, s.KMOD_CTRL)
	testing.expect(t, roll_window(&e).span == model.BAR / 2 && timeline_window(&e) == after)
	ev.x, ev.y = 50, 1
	navigation_wheel(&c, &e, ev, {})
	testing.expect(t, e.base == 61 && e.grid.page > 0 && e.current.revision == 0)
	testing.expect(t, e.view == .Steps && display_frame(&e) == 0)
}

@(test)
navigation_precision :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-navigation-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	dispatch(&e, {op = .Toggle, col = 0, row = 0})
	e.view = .Roll
	tempo := e.current.project.tempo_milli
	set_roll_window(&e, {321.42, 1439.012})
	c := Canvas {
		w = LEFT + PAD + 957,
	}
	for x in 0 ..< 957 {
		c.mx = LEFT + x
		press(&c, &e, {op = .Seek, seek = .Piano}, false)
		testing.expect_value(t, window_head(roll_window(&e), display_frame(&e), tempo, 957), x)
		cancel_drag(&e)
	}
	testing.expect(t, display_frame(&e) == 0)
}

@(test)
navigation_edges :: proc(t: ^testing.T) {
	e := Editor {
		bars  = 8,
		start = 234567,
	}
	v := timeline_window(&e)
	for _ in 0 ..< 80 {
		set_timeline(&e, timeline_window(&e), 0.371, 1.01)
		set_timeline(&e, timeline_window(&e), 0.371, 1.0 / 1.01)
	}
	testing.expect_value(t, timeline_window(&e), v)
	set_timeline(&e, v, 0.61, 0.01, 100000)
	limit := timeline_window(&e)
	testing.expect(t, limit.span == 64 * model.BAR && limit.first + limit.span == model.MAX_TICK)
	set_timeline(&e, v, 0.61, 100, -1000000)
	testing.expect_value(t, timeline_window(&e), Time_Window{0, model.BAR})
	e.tick = 13 * model.BAR
	e.nav.pinching = true
	follow_position_before := timeline_window(&e)
	follow_timeline(&e, 13)
	testing.expect_value(t, timeline_window(&e), follow_position_before)
	navigation_cancel(&e)
	follow_timeline(&e, 13)
	testing.expect_value(t, timeline_window(&e).first, f64(13 * model.BAR))

	p := model.Project {
		patterns = []model.Pattern{{id = "p", length = 2 * model.BAR}},
		clips    = []model.Clip{{pattern = "p"}},
	}
	e.current = &Snapshot{project = &p}
	e.view = .Roll
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)
	set_roll_window(&e, {180.25, model.BAR})
	testing.expect(t, roll_bars(&e) == 2 && can_turn_page(&e, true) && can_turn_page(&e, false))
	dispatch(&e, {op = .Bar, delta = 1})
	testing.expect(t, e.grid.page == 1 && !can_turn_page(&e, true))
	dispatch(&e, {op = .Bar, delta = -1})
	testing.expect(t, e.grid.page == 0 && !can_turn_page(&e, false))
	set_roll_window(&e, {model.BAR + 512, model.PPQ})
	p.patterns[0].length = model.BAR
	reindex(&e.grid, &p)
	limit_page(&e)
	testing.expect(t, roll_window(&e).first == model.BAR - model.PPQ && e.grid.page == 0)
}

@(test)
timeline_fit :: proc(t: ^testing.T) {
	for bars in ([6]int{1, 8, 64, 145, 1000, 1 + model.MAX_TICK / model.BAR}) {
		for width in ([4]int{1, 216, 1080, 4000}) {
			window := Time_Window{0, f64(min(bars * model.BAR, model.MAX_TICK))}
			minor, major := ruler_density(window, width)
			testing.expect(t, minor >= 1 && major >= minor && major % minor == 0)
			testing.expect(t, bars / minor <= width / 10 + 1)
			testing.expect(t, bars / major <= width / 36 + 1)
		}
	}
	p := model.Project {
		tempo_milli = 123456,
		tracks      = []model.Track{{id = "t"}},
		patterns    = []model.Pattern{{id = "p", length = 2 * model.BAR}},
		clips       = []model.Clip {
			{id = "late", track = "t", pattern = "p", tick = 310 * model.BAR + 120},
		},
	}
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{project = &p, revision = 8}
	e.arranged_ticks = song_end(&p)
	reindex(&e.grid, &p)
	defer delete(e.grid.rows)
	key_event(e, {key = s.K_0, mod = TEST_PRIMARY})
	testing.expect_value(t, timeline_window(e), Time_Window{0, f64(e.arranged_ticks)})
	e.nav.hold_follow = 0
	e.tick = e.arranged_ticks
	follow_timeline(e, e.tick / model.BAR)
	testing.expect_value(t, timeline_window(e), Time_Window{0, f64(e.arranged_ticks)})
	key_event(e, {key = s.K_0, mod = TEST_PRIMARY | s.KMOD_SHIFT})
	testing.expect_value(t, timeline_window(e), Time_Window{f64(p.clips[0].tick), 2 * model.BAR})
	start := p.clips[0].tick + model.PPQ
	if !testing.expect(t, select_section(e, start, start + model.PPQ)) {return}
	position := transport_position(&e.rt)
	press(&Canvas{}, e, {op = .FitTime}, false, s.KMOD_SHIFT)
	testing.expect_value(
		t,
		timeline_window(e),
		Time_Window{f64(start) - 1.5 * model.PPQ, model.BAR},
	)
	testing.expect_value(t, selection(&e.rt), Section{start, start + model.PPQ})
	testing.expect_value(t, transport_position(&e.rt), position)
	testing.expect(t, e.current.revision == 8)
	clear_section(&e.rt)
	e.grid.clip = nil
	before := timeline_window(e)
	testing.expect(t, !fit_timeline(e, true) && timeline_window(e) == before)
	e.arranged_ticks = 0
	testing.expect(t, !fit_timeline(e, false) && timeline_limit(e) == 64 * model.BAR)
}
