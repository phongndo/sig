package main

import "../../src/model"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

@(test)
automation_editor_points :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-automation-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	e.bars = 4
	c := Canvas {
		local = true,
		ox    = SIDE,
		oy    = HEADER,
		w     = LEFT + PAD + 960,
		h     = HEADER + 420,
	}
	rev := e.current.revision
	testing.expect(t, command_item(e, .ViewAutomation).enabled)
	key_event(e, {key = s.K_A})
	if !testing.expect(t, e.automation.open && automation_row(e) == 0) {return}
	testing.expect(t, menu_checked(e, automation_action(.Toggle)))
	dispatch(e, automation_action(.Shape))
	b := automation_plot(&c, layout(&c, e))
	c.mx, c.my = LEFT + 60, automation_y(b, -12, false)
	point := automation_action(.Point, 0)
	press(&c, e, point, false)
	c.mx += 60
	motion(&c, e)
	testing.expect(t, e.drag.automation.insert && e.drag.automation.tick == 2 * model.PPQ)
	testing.expect_value(t, e.current.revision, rev)
	key_event(e, {key = s.K_ESCAPE})
	release(e)
	testing.expect_value(t, len(e.current.project.automation), 0)

	press(&c, e, point, false)
	start := e.drag.automation.start_value
	release(e)
	lane := automation_current(e)
	if !testing.expect(t, len(lane.points) == 1 && e.automation.selected) {return}
	testing.expect_value(t, lane.points[0], model.Automation_Point{2 * model.PPQ, start, "step"})
	testing.expect_value(t, e.current.revision, rev + 1)
	dispatch(e, automation_action(.Shape))
	testing.expect_value(t, automation_current(e).points[0].shape, "linear")
	dispatch(e, automation_action(.Bypass))
	testing.expect(t, automation_current(e).bypassed)
	key_event(e, {key = s.K_UP})
	key_event(e, {key = s.K_RIGHT})
	lane = automation_current(e)
	testing.expect_value(t, lane.points[0].tick, 2 * model.PPQ + 1)
	testing.expect_value(t, lane.points[0].value, automation_clamp(start + 0.1, false))
	testing.expect(t, lane.bypassed)
	c.mx, c.my = LEFT + 291, automation_y(b, -36, false)
	press(&c, e, point, false, s.KMOD_CTRL)
	release(e)
	lane = automation_current(e)
	if !testing.expect(t, len(lane.points) == 2) {return}
	testing.expect_value(t, lane.points[1].tick, 291 * 16)
	testing.expect(t, lane.bypassed)
	// Preserve displacement on an off-grid source. Never cross a neighbor.
	right := automation_action(.Point, 0, 1)
	press(&c, e, right, false, s.KMOD_SHIFT)
	c.mx, c.my = LEFT, c.my - 4
	motion(&c, e)
	testing.expect_value(t, e.drag.automation.tick, 2 * model.PPQ + 2)
	testing.expect_value(
		t,
		e.drag.automation.value,
		automation_clamp(lane.points[1].value + 0.4, false),
	)
	release(e)
	testing.expect_value(t, e.current.revision, rev + 7)
	testing.expect_value(t, automation_current(e).points[1].tick, 2 * model.PPQ + 2)
	key_event(e, {key = s.K_DELETE})
	testing.expect_value(t, len(automation_current(e).points), 1)
	key_event(e, {key = s.K_DELETE, repeat = true})
	key_event(e, {key = s.K_DELETE})
	testing.expect_value(t, len(e.current.project.clips), 1)
	press(&c, e, automation_action(.Point, 0, 0), true)
	testing.expect_value(t, len(e.current.project.automation), 0)
	dispatch(e, {op = .Undo})
	testing.expect(t, len(automation_current(e).points) == 1 && automation_current(e).bypassed)
	dispatch(e, {op = .Redo})
	testing.expect_value(t, len(e.current.project.automation), 0)
	// A stale edit cannot target another revision or a newly created bus.
	press(&c, e, point, false)
	edit(e, `{"op":"track.create","id":"bus","name":"Bus"}`)
	release(e)
	testing.expect_value(t, len(e.current.project.automation), 0)
	dispatch(e, automation_action(.Next))
	testing.expect_value(t, automation_row(e), 1)
	testing.expect_value(t, e.grid.clip_index, 0)
	dispatch(e, automation_action(.Pan, 1))
	press(&c, e, automation_action(.Point, 1), false)
	release(e)
	lane = automation_current(e)
	testing.expect(t, lane.track == "bus" && lane.parameter == "pan" && len(lane.points) == 1)
	testing.expect_value(t, e.current.revision, rev + 13)
	// Changing axes must not retarget a held point into an empty lane.
	press(&c, e, automation_action(.Point, 1, 0), false)
	testing.expect(t, automation_valid(e, e.drag))
	dispatch(e, automation_action(.Gain, 1))
	testing.expect(t, !automation_valid(e, e.drag))
	release(e)
	testing.expect_value(t, e.current.revision, rev + 13)
	testing.expect_value(t, len(automation_current(e).points), 0)
}

@(test)
automation_editor_touch :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-automation-mix-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	dispatch(e, {op = .Toggle, row = 0, col = 0})
	dispatch(e, automation_action(.Pan, 0))
	points := []model.Automation_Point{{0, -1, "linear"}, {960, -1, "step"}}
	automation_write_range(e, automation_current(e), 0, 961, points, -1)
	start := e.current
	rev := start.revision
	if !testing.expect(t, start.plan != nil && len(automation_current(e).points) == 2) {return}
	buf: [384][2]f32
	transport_play(&e.rt)
	process(&e.rt, buf[:])
	c := Canvas {
		w = 1440,
		h = 900,
	}
	a := Action {
		op    = .Pan,
		row   = 0,
		delta = 100,
	}
	press(&c, e, a, false)
	testing.expect_value(t, start.mix_row, i32(1))
	process(&e.rt, buf[:])
	right: f32
	for v in buf[260:] {right = max(right, abs(v.y)); testing.expect_value(t, v.x, f32(0))}
	testing.expect(t, right > 0)
	release(e)
	testing.expect(t, start.mix_row == 0 && start == e.current && start.project.tracks[0].pan == 0)
	process(&e.rt, buf[:])
	left: f32
	for v in buf[260:] {left = max(left, abs(v.x)); testing.expect_value(t, v.y, f32(0))}
	testing.expect(t, left > 0)
	press(&c, e, a, true)
	testing.expect(t, e.current.revision == rev && e.automation.pan)
	dispatch(e, automation_action(.Bypass))
	press(&c, e, a, false)
	release(e)
	testing.expect_value(t, e.current.revision, rev + 2)
	testing.expect_value(t, e.current.project.tracks[0].pan, 1.0)
	testing.expect(t, automation_current(e).bypassed)
}

@(test)
automation_editor_boundaries :: proc(t: ^testing.T) {
	points := []model.Automation_Point{{10, -6, "step"}, {20, -40, "linear"}, {40, 10, "linear"}}
	for tick, i in ([6]int{9, 10, 19, 20, 30, model.MAX_TICK}) {
		want := [6]f64{-8, -6, -6, -40, -15, 10}
		testing.expect_value(t, automation_value(points, tick, -8), want[i])
	}
	for v in ([7]f64{-120, -99.1, -36.1, -36, -12.2, 0, 12}) {
		testing.expect(
			t,
			math.abs(automation_at(automation_fraction(v, false), false) - v) < 0.0001,
		)
	}
	for v in ([5]f64{-1, -0.5, 0, 0.23, 1}) {
		testing.expect_value(t, automation_at(automation_fraction(v, true), true), v)
	}
}


// Shares software_canvas's dummy-video lifetime. No native input or device.
automation_canvas :: proc(t: ^testing.T) {
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true) && configure_snapshot(&c, 1060, 680, 2)) {return}
	e := new(Editor)
	defer free(e)
	p := model.Project {
		name        = "Automation",
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "x", name = "Long track name across the entire gutter"}},
		automation  = []model.Automation_Lane {
			{
				track = "x",
				parameter = "pan",
				points = []model.Automation_Point {
					{0, 0.75, "linear"},
					{model.BAR, -0.25, "step"},
					{2 * model.BAR, -0.75, "linear"},
				},
			},
		},
	}
	e.current = &Snapshot{project = &p, revision = 1}
	e.bars = 2
	dispatch(e, automation_action(.Pan, 0))
	for scale in ([3]f32{1, 1.25, 2}) {
		c.scale = scale
		for size in ([2][2]int{{410, 136}, {1034, 460}}) {
			c.mx, c.my = 21, 17
			old := enter_panel(&c, .Arrangement, {21, 17, size.x, size.y}, true)
			l := layout(&c, e)
			b := automation_plot(&c, l)
			testing.expect(t, b.h > 48 && l.split >= LANES)
			if size.y == 136 {testing.expect_value(t, l.split, LANES)}
			for pt, i in p.automation[0].points {
				c.mx, c.my =
					min(b.x + b.w - 1, timeline_x(&c, e, pt.tick)), automation_y(b, pt.value, true)
				a: Action
				arrangement(&c, e, l, &a)
				testing.expect_value(t, a, automation_action(.Point, 0, i))
				if i == 0 {
					// A handle directly on the transport line takes priority.
					press(&c, e, a, false)
					release(e)
					testing.expect(t, e.automation.selected && e.automation.tick == 0)
				}
			}
			c.mx, c.my = b.x + b.w, b.y
			a: Action
			arrangement(&c, e, l, &a)
			testing.expect(t, a.op == .None)
			c.mx, c.my = SIDE + 28, LANES - 12
			arrangement(&c, e, l, &a)
			testing.expect_value(t, a, automation_action(.Toggle))
			leave_panel(&c, old, true)
			if surf := s.RenderReadPixels(c.renderer, nil); testing.expect(t, surf != nil) {
				s.DestroySurface(surf)
			}
		}
	}
	// Endpoints can move outside the visible time window. Reveal them
	// without seeking, touching the selection range or losing keyboard focus.
	e.nav.timeline = {0, model.BAR}
	key_event(e, {key = s.K_END})
	testing.expect_value(t, e.automation.tick, 2 * model.BAR)
	testing.expect(t, e.nav.timeline.first > 0 && e.tick == 0)
	key_event(e, {key = s.K_HOME})
	testing.expect(t, e.nav.timeline.first == 0 && e.automation.tick == 0)
	key_event(e, {key = s.K_RIGHT, mod = s.KMOD_ALT})
	testing.expect_value(t, e.automation.tick, model.BAR)
	key_event(e, {key = s.K_LEFT, mod = s.KMOD_ALT})
	testing.expect_value(t, e.automation.tick, 0)
	when #config(SIG_FRAME_BENCH, false) {benchmark_automation(t, e)}
}

@(private)
benchmark_automation :: proc(t: ^testing.T, e: ^Editor) {
	canvas: Canvas
	c := &canvas
	defer close_canvas(c)
	if !testing.expect(
		t,
		open_canvas(c, true) && c.w == 1440 && c.h == 900 && s.GetRenderTarget(c.renderer) == nil,
	) {return}
	points := make([]model.Automation_Point, model.MAX_LANE_POINTS)
	defer delete(points)
	for &pt, i in points {pt = {i * 15, 0.94 if i % 2 == 0 else -0.95, "linear"}}
	e.nav.timeline = {0, 8 * model.BAR}
	e.current.project.automation[0].points = points
	c.mx, c.my = 410, 340
	old := enter_panel(c, .Arrangement, {0, HEADER, c.w, 440}, true)
	defer leave_panel(c, old, true)
	l := layout(c, e)
	b := automation_plot(c, l)
	samples: [120]i64
	for i in -12 ..< len(samples) {
		free_all(context.temp_allocator)
		c.mx, c.my = b.x + (i + 12) * 8, b.y + b.h / 2
		start := time.tick_now()
		a: Action
		arrangement(c, e, l, &a)
		if !testing.expect(t, s.RenderPresent(c.renderer)) {return}
		if i >= 0 {samples[i] = time.duration_nanoseconds(time.tick_since(start))}
		if !testing.expect(t, a.op == .Automation) {return}
	}
	slice.sort(samples[:])
	fmt.printfln(
		"software arrangement 1440x440, 2048 alternating pan points hover, 120 frames (ns) p50 %d p95 %d p99 %d max %d",
		samples[59],
		samples[113],
		samples[118],
		samples[119],
	)
}

@(test)
automation_readout_consistency :: proc(t: ^testing.T) {
	p := model.Project {
		tracks     = []model.Track{{id = "bus", name = "Bus", gain_db = -4}},
		automation = []model.Automation_Lane {
			{
				"bus",
				"gain_db",
				false,
				[]model.Automation_Point{{0, -18, "linear"}, {960, -6, "step"}},
			},
			{
				"bus",
				"pan",
				false,
				[]model.Automation_Point{{0, 0.001, "linear"}, {960, 1, "step"}},
			},
		},
	}
	e := new(Editor)
	defer free(e)
	e.current = &Snapshot{project = &p}
	e.tick = 480
	gain, active, drag := strip_reading(e, 0, false)
	testing.expect(t, gain == -120 && active && !drag)
	testing.expect_value(t, block_value(e, .TrackGain, 0).text, "-12.0 dB")
	testing.expect_value(t, block_value(e, .TrackPan, 0).text, "50 R")
	testing.expect_value(t, automation_level(0.001, true), "C")
	e.drag.action = {
		op  = .Fader,
		row = 0,
	}
	e.drag.value = 35
	gain, active, drag = strip_reading(e, 0, false)
	testing.expect(t, gain == 35 && active && drag)
	testing.expect_value(t, block_value(e, .TrackGain, 0).text, "3.5 dB")
	testing.expect_value(t, block_value(e, .TrackPan, 0).text, "50 R")
	e.drag = {}
	p.automation[0].bypassed = true
	gain, active, drag = strip_reading(e, 0, false)
	testing.expect(t, gain == -40 && !active && !drag)
	testing.expect_value(t, block_value(e, .TrackGain, 0).text, "-4.0 dB")
}
