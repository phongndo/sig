package main

import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

@(private = "file")
mix_test_draw :: proc(c: ^Canvas, e: ^Editor) -> Action {
	r := e.space.geometry.panel_rects[.Mixer]
	fill(c, box_from_rect(r), c.theme.bg)
	v := enter_panel(c, .Mixer, r, true)
	defer leave_panel(c, v, true)
	a: Action
	mixer(c, e, layout(c, e), &a)
	return a
}

@(private = "file")
mix_test_wheel :: proc(
	c: ^Canvas,
	e: ^Editor,
	x, y: int,
	dx, dy: f32,
	phase: Wheel_Phase,
	began := false,
) {
	ev := s.MouseWheelEvent {
		mouse_x   = f32(x),
		mouse_y   = f32(y),
		x         = dx,
		y         = dy,
		integer_y = SCROLL_BEGAN if began else SCROLL_CHANGED,
	}
	navigation_wheel(c, e, ev, {}, phase)
}

// Run under software_canvas's dummy video lifetime, offset from the
// window origin to exercise real dock transforms and scissor restoration.
verify_mixer_scroll :: proc(t: ^testing.T) {
	c := new(Canvas)
	defer free(c)
	defer close_canvas(c)
	if !testing.expect(t, open_canvas(c, true)) {return}
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1440, 900, scale)) {return}
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		p := model.Project {
			tracks = make([]model.Track, 128),
			routes = make([]model.Route, 36),
		}
		p.samples = make([]model.Sample, 64)
		p.samples[0].kind = model.SOUND_MIDI
		for &track, i in p.tracks {
			id := fmt.aprintf("track%d", i)
			track = {
				id   = id,
				name = fmt.aprintf("A long percussion channel %d", i),
			}
			if i > 0 && i <= len(p.routes) {p.routes[i - 1] = {p.tracks[0].id, id, -12, true}}
		}
		e := new(Editor)
		e.view, e.space.focus = .Mixer, .Mixer
		e.current = new(Snapshot)
		e.current.project = &p
		g := &e.space.geometry
		g.group_count = 1
		g.groups[0] = {
			rect   = {67, HEADER + 21, 1250, 473},
			active = .Mixer,
		}
		g.visible[.Mixer] = true
		g.panel_rects[.Mixer] = g.groups[0].rect
		m := &e.mix
		c.mx, c.my, c.wheel = -1, -1, {}
		mix_test_draw(c, e)
		b := m.bank_area
		v := &m.bank.motion
		x, y := b.x + 50, b.y + 80
		if !testing.expect(t, b.w > 300 && m.list_area.h > 0) {return}
		// A half-point gesture at 2x must move every strip edge by exactly
		// one physical pixel. Master stays fixed beside the clipped bank.
		prev: [380][3]u8
		for frame in 0 ..= 8 {
			if frame != 0 {
				mix_test_wheel(
					c,
					e,
					x,
					y,
					0.1 / f32(scale),
					0,
					.Contact if frame < 5 else .Momentum,
					frame == 1,
				)
				mix_test_draw(c, e)
			}
			r := s.Rect{i32(b.x * scale), i32(b.y * scale), len(prev), 1}
			img := s.RenderReadPixels(c.renderer, &r)
			if !testing.expect(t, img != nil) {return}
			curr: [len(prev)][3]u8
			for &rgb, i in curr {rgb.x, rgb.y, rgb.z = surface_rgb(img, i32(i), 0)}
			s.DestroySurface(img)
			if frame > 0 {
				for i in 1 ..< len(prev) {if !testing.expect(t, prev[i] == curr[i - 1]) {return}}
			}
			testing.expect(t, curr[0] != curr[m.bank.step * scale])
			prev = curr
		}
		testing.expect(t, abs(v.offset - 8 / f64(scale)) < 0.001 && !lists_animating(e))
		// An interrupted native coast drops its unpainted tail. The parked
		// position is also the basis for the next touch.
		shown := v.painted
		mix_test_wheel(c, e, 0, 0, 4, 0, .Momentum)
		mix_test_wheel(c, e, x, y, 0, 0, .Contact, true)
		testing.expect(t, v.offset == shown)
		mix_test_wheel(c, e, x, y, 6, 0, .Contact)
		mix_test_draw(c, e)
		// Both clipped ends hit the bank, never spill under Master. A
		// second wheel packet just before the press must not retarget it.
		c.my = b.y + 70
		c.mx = b.x + 8
		a := mix_test_draw(c, e)
		if !testing.expect(t, a.op == .Pan && a.row == 0) {return}
		mix_test_wheel(c, e, c.mx, c.my, 20, 0, .Contact)
		c.pressed = true
		testing.expect_value(t, mix_test_draw(c, e), a)
		panel_press(c, e, a, false, false, {})
		c.mx += 9
		panel_motion(c, e)
		testing.expect_value(t, e.drag.value, mix_test_draw(c, e).delta)
		c.mx = b.x + b.w + 3
		panel_motion(c, e)
		testing.expect(t, e.drag.row == 0 && e.drag.value == 100)
		cancel_drag(e)
		c.pressed = false
		testing.expect(t, mix_test_draw(c, e).op != .Pan)
		c.mx = b.x + b.w - 3
		a = mix_test_draw(c, e)
		testing.expect(t, a.op == .Pan && a.row == m.visible)
		c.mx = b.x - 1
		testing.expect(t, mix_test_draw(c, e).op != .Pan)
		// Wheel detents animate one strip. A fresh touch arrests the
		// glide, a large swipe clamps immediately, keyboard reveals focus.
		mix_test_wheel(c, e, x, y, 0, -1, .Wheel)
		testing.expect(t, lists_animating(e) && v.goal == v.painted + f64(m.bank.step))
		g.visible[.Mixer] = false
		testing.expect(t, !lists_animating(e))
		g.visible[.Mixer] = true
		mix_test_wheel(c, e, x, y, 0, 0, .Contact, true)
		testing.expect(t, !lists_animating(e) && v.goal == v.painted)
		mix_test_wheel(c, e, x, y, 0, -9999, .Contact)
		mix_test_draw(c, e)
		testing.expect(t, v.offset == f64(m.bank.limit) && m.first == 128 - m.visible)
		testing.expect(t, e.first_track == 0 && mix_channel(e).row == 0)
		testing.expect(t, mixer_key(e, {key = s.K_RIGHT}))
		mix_test_draw(c, e)
		testing.expect(t, mix_channel(e).row == 128 - m.visible && !lists_animating(e))
		mix_test_wheel(c, e, x, y, 0, 1, .Wheel)
		cancel_lists(e)
		mix_test_draw(c, e)
		testing.expect(t, m.first == 128 - m.visible && !lists_animating(e))
		mix_focus(e, 0)
		mix_test_draw(c, e)
		// Several key repeats can cross a whole page before the next draw.
		steps := 2 * m.visible + 1
		for _ in 0 ..< steps {testing.expect(t, mixer_key(e, {key = s.K_RIGHT}))}
		mix_test_draw(c, e)
		testing.expect(t, mix_channel(e).row == steps && m.first + m.visible == steps + 1)
		mix_focus(e, 0)
		mix_test_draw(c, e)
		mix_test_vertical(t, c, e)
		if #config(SIG_FRAME_BENCH, false) {mix_test_cost(c, e)}
		// Dock in a narrow column. The inspector overlays strips here.
		// Neither its blank space nor an external file drop can bank them.
		g.groups[0].rect.w = 580
		g.panel_rects[.Mixer] = g.groups[0].rect
		mix_page(m, .Channel)
		mix_test_draw(c, e)
		left := m.bank_area.x + m.bank_area.w
		testing.expect(t, !m.wide && left < m.list_area.x)
		mix_focus(e, len(p.tracks) - 1)
		mix_test_draw(c, e)
		testing.expect(t, v.offset + f64(m.bank_area.w) == f64(len(p.tracks) * m.bank.step))
		mix_focus(e, 0)
		mix_test_draw(c, e)
		parked := v.offset
		mix_test_wheel(c, e, left + 18, y, 0, -4, .Contact, true)
		testing.expect(t, v.offset == parked && !file_target(e, x, y, true, true).valid)
		mix_test_wheel(c, e, x, y, 3, 0, .Contact, true)
		mix_test_draw(c, e)
		fraction := v.offset / f64(m.bank.step)
		g.groups[0].rect.w = 1010
		g.panel_rects[.Mixer] = g.groups[0].rect
		mix_test_draw(c, e)
		testing.expect(t, fraction > 0 && abs(v.offset / f64(m.bank.step) - fraction) < 0.00001)
	}
}

@(private = "file")
mix_test_vertical :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor) {
	m := &e.mix
	for page in ([4]Mixer_Page{.Channel, .Send, .Impulse, .Output}) {
		mix_page(m, page)
		mix_test_draw(c, e)
		r := mixer_list(m)
		if !testing.expect(t, r.v != nil && rows_limit(r) > 0) {return}
		x, y := r.view.x + 24, r.view.y + 1
		c.mx, c.my = x, y
		bank := m.bank.painted
		mix_test_wheel(c, e, x, y, 0, -0.125, .Contact, true)
		mix_test_wheel(c, e, 0, 0, 0, -0.125, .Momentum)
		testing.expect(t, m.list.offset == 2.5 && m.field == 0)
		mix_test_wheel(c, e, x, y, 0, -7, .Momentum)
		a := mix_test_draw(c, e)
		if page == .Channel {
			testing.expect(t, a.op == .MixDrag && a.row == m.offset)
		}
		if page == .Impulse {testing.expect_value(t, a, mix_button(.Insert, m.offset + 1))}
		mix_test_wheel(c, e, x, y, 0, -10, .Momentum)
		c.pressed = true
		testing.expect_value(t, mix_test_draw(c, e), a)
		if page == .Channel {
			panel_press(c, e, a, false, false, {})
			c.my += 60
			panel_motion(c, e)
			mix_test_wheel(c, e, x, y, 0, -3, .Wheel)
			testing.expect(t, e.drag.action == a && e.drag.moved && !lists_animating(e))
			cancel_drag(e)
		}
		c.pressed = false
		testing.expect(t, m.list.offset == 72.5 && m.bank.painted == bank)
		bar := rows_bar(r)
		c.mx, c.my, c.pressed = bar.thumb.x + 3, bar.thumb.y + 5, true
		a = mix_test_draw(c, e)
		testing.expect(t, a.op == .None)
		panel_press(c, e, a, false, false, {})
		testing.expect(t, m.list.dragging)
		c.mx, c.my = 0, bar.track.y + bar.track.h + 200
		panel_motion(c, e)
		c.pressed = false
		panel_motion(c, e)
		testing.expect(t, !m.list.dragging && m.list.offset == f64(bar.limit))
		mix_test_draw(c, e)
		if page != .Channel {
			mix_test_wheel(c, e, x, y, 0, 1, .Wheel)
			testing.expect(t, lists_animating(e))
			testing.expect(t, mixer_key(e, {key = s.K_DOWN}))
			testing.expect(t, m.field == m.count - m.rows && !lists_animating(e))
		}
		testing.expect(
			t,
			e.current.project.tracks[0].gain_db == 0 && e.current.project.routes[0].gain_db == -12,
		)
	}
}

@(private = "file")
mix_test_cost :: proc(c: ^Canvas, e: ^Editor) {
	m := &e.mix
	for area, i in ([2]Box{m.bank_area, m.list_area}) {
		samples: [256]i64
		for j in -32 ..< len(samples) {
			start := time.tick_now()
			y: f32 = 0.45 if i == 1 else -0.45
			mix_test_wheel(c, e, area.x + 20, area.y + 25, 0, y, .Contact, j == -32)
			mix_test_draw(c, e)
			s.FlushRenderer(c.renderer)
			if j >= 0 {samples[j] = i64(time.tick_since(start))}
		}
		percentiles(
			fmt.tprintf("Mixer %dx %s", int(c.scale), "strips" if i == 0 else "outputs"),
			samples[:],
		)
	}
}
