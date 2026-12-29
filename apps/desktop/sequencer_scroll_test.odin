package main

import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

@(private = "file")
paint_test_grid :: proc(c: ^Canvas, e: ^Editor) -> Action {
	a: Action
	v := enter_panel(c, .Sequencer, e.space.geometry.panel_rects[.Sequencer], true)
	defer leave_panel(c, v, true)
	detail(c, e, layout(c, e), &a)
	return a
}

@(private)
sequencer_fixture :: proc(e: ^Editor) {
	p := e.current.project
	p.samples = make([]model.Sample, 64, context.temp_allocator)
	for &v, i in p.samples {
		v.id = fmt.tprintf("s-%d", i)
		v.name = fmt.tprintf("Channel %d", i + 1)
	}
	p.samples[0].id = "hat"
	reindex(&e.grid, p)
	g := &e.space.geometry
	g.visible[.Roll], g.visible[.Sequencer] = false, true
	b := g.groups[1].rect
	g.groups[1].active, g.panel_rects[.Sequencer] = .Sequencer, b
	e.view, e.space.focus, e.space.view = .Steps, .Sequencer, .Steps
	e.grid.column = 3
}

// The sound list and its pads use the same Y projection inside the
// clipped sequencer. Render through the live editor's SDL viewport.
@(private)
verify_sequencer_rows :: proc(t: ^testing.T, c: ^Canvas) {
	e := new(Editor)
	defer free(e)
	row_fixture(e)
	defer delete(e.grid.rows)
	sequencer_fixture(e)
	defer c.wheel = {}
	b := e.space.geometry.panel_rects[.Sequencer]


	for scale in 1 ..= 3 {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		e.nav = {}
		e.grid.first, e.grid.row = 0, 0
		c.pressed, c.wheel = false, {}
		r := sequencer_dock_rows(e)
		c.mx, c.my = b.x + GUTTER + 8, r.view.y + 4
		ev := s.MouseWheelEvent {
			mouse_x   = f32(c.mx),
			mouse_y   = f32(c.my),
			integer_y = SCROLL_BEGAN,
			y         = -0.7,
		}
		a := paint_test_grid(c, e)
		testing.expect(t, a.op == .Toggle && a.row == 0)
		navigation_wheel(c, e, ev, {}, .Contact)
		ev.y = -1.8
		navigation_wheel(c, e, ev, {}, .Momentum)
		a = paint_test_grid(c, e)
		if !testing.expect(
			t,
			a.op == .Toggle &&
			a.row == 1 &&
			abs(r.v.painted - 25) < 0.001 &&
			e.grid.row == 0 &&
			e.grid.column == 3,
		) {return}
		c.mx = b.x + 64
		a = paint_test_grid(c, e)
		testing.expect(t, a.op == .Preview && a.row == 1)
		c.mx, c.my = b.x + GUTTER + 8, r.view.y - 1
		a = paint_test_grid(c, e)
		testing.expect(t, a.op == .Seek && a.seek == .Steps)
		c.my = r.view.y + r.view.h
		testing.expect(t, paint_test_grid(c, e).op == .None)
		// A queued flick followed by a press targets the frame on screen.
		c.my = r.view.y + 4
		ev.y = -6
		navigation_wheel(c, e, ev, {}, .Momentum)
		c.pressed = true
		a = paint_test_grid(c, e)
		testing.expect(t, a.op == .Toggle && a.row == 1 && abs(r.v.offset - 25) < 0.001)
		c.pressed = false
		// Keyboard input starts at the first complete visible row.
		dispatch(e, {op = .Row, delta = 1})
		testing.expect_value(t, e.grid.row, 2)
		testing.expect(t, abs(r.v.offset - 25) < 0.001)
		// Cancel unpresented momentum with a resting finger.
		navigation_wheel(c, e, ev, {}, .Momentum)
		ev.y = 0
		navigation_wheel(c, e, ev, {}, .Contact)
		testing.expect(t, abs(r.v.offset - 25) < 0.001)
		// Drag from the rail beyond the panel. Do not hit the last pad,
		// steal a dock splitter or change the sound assigned to live keys.
		bar := rows_bar(r, PAD)
		c.mx, c.my, c.pressed = bar.track.x + 1, bar.track.y + bar.track.h / 2, true
		a = paint_test_grid(c, e)
		testing.expect(t, a.op == .None)
		panel_press(c, e, a, false, false, {})
		testing.expect(t, r.v.dragging && r.v.offset > 25 && e.drag.action.op == .None)
		c.my = r.view.y + r.view.h + 64
		c.pressed = false
		panel_motion(c, e)
		paint_test_grid(c, e)
		testing.expect(
			t,
			!r.v.dragging &&
			r.v.offset == f64(rows_limit(r)) &&
			e.grid.row == 2 &&
			e.current.revision == 17,
		)
		c.mx, c.my = b.x + GUTTER + 8, r.view.y + r.view.h - 4
		a = paint_test_grid(c, e)
		testing.expect(t, a.op == .Toggle && a.row == 63)
		if scale == 2 {
			c.wheel = {}
			navigation_wheel(c, e, {mouse_x = f32(c.mx), mouse_y = f32(c.my), y = 1}, {})
			testing.expect(t, lists_animating(e))
			key_event(e, {key = s.K_UP})
			testing.expect(t, !lists_animating(e) && e.grid.row == 63)
		}
	}

	when #config(SIG_FRAME_BENCH, false) {benchmark_sequencer_rows(t, c, e)}
}

@(private)
benchmark_sequencer_rows :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor) {
	b := e.space.geometry.panel_rects[.Sequencer]
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.temp_allocator = vm.arena_allocator(&arena)
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		e.nav = {}
		c.wheel = {}
		e.grid.row, e.grid.first = 0, 0
		paint_test_grid(c, e)
		ev := s.MouseWheelEvent {
			mouse_x = f32(b.x + 250),
			mouse_y = f32(b.y + 150),
		}
		samples: [360]i64
		for i in -20 ..< len(samples) {
			free_all(context.temp_allocator)
			j := (i + 20) % 60
			ev.y = -0.85 if j < 30 else 0.85
			ev.integer_y = SCROLL_BEGAN if j % 30 == 0 else SCROLL_CHANGED
			start := time.tick_now()
			navigation_wheel(c, e, ev, {}, .Contact)
			paint_test_grid(c, e)
			s.FlushRenderer(c.renderer)
			if i >= 0 {samples[i] = time.duration_nanoseconds(time.tick_since(start))}
			if i == -1 && !testing.expect(t, e.nav.step_motion.offset > 169) {return}
		}
		percentiles(fmt.tprintf("Software sequencer 790x396 @%dx, 64 sounds", scale), samples[:])
	}
}
