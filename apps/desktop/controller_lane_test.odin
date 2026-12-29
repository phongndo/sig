package main

import "../../src/model"
import ws "../../src/workspace"
import "core:os"
import "core:testing"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(test)
controller_gestures :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-lane-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_composer(t, e, dir) {return}
	defer close_editor(e)
	import_score(e, channel_fixture(t, dir), expression = true)
	if !testing.expect(t, !e.error && active_roll(e)) {return}

	key_event(e, {key = s.K_V})
	if !testing.expect_value(t, e.roll.menu, .Data) {return}
	key_event(e, {key = s.K_DOWN})
	key_event(e, {key = s.K_RETURN})
	if !testing.expect(t, e.roll.menu == .Closed && e.roll.data.lane == .Bend) {return}
	index_lane(e)
	d := &e.roll.data
	if !testing.expect(t, len(d.points) == 1 && d.counts[.Pedal] == 2) {return}
	original := d.points[0]
	if !testing.expect(
		t,
		original.tick == 10 && original.value == 16383 && original.index == 1,
	) {return}
	id := mix_id(e.grid.pattern.expression[original.index].id)
	phase := model.expression_order(e.grid.pattern.expression[original.index].phase)
	c := Canvas {
		w = 1440,
		h = 900,
	}
	l := layout(&c, e)
	c.mx, c.my = roll_x(&c, e, 10), controller_y(l, .Bend, 16383)
	down := Action {
		op  = .ControlPoint,
		row = 1,
	}
	press(&c, e, down, false, s.KMOD_SHIFT)
	c.my += 4
	motion(&c, e)
	testing.expect(t, e.drag.col == 10 && e.drag.value == 16379 && e.current.revision == 1)
	release(e)
	if !testing.expect(t, e.current.revision == 2 && !e.error) {return}
	n := e.grid.pattern.expression[1]
	testing.expect(
		t,
		n.tick == 10 &&
		n.value == 16379 &&
		model.expression_order(n.phase) == phase &&
		n.id == listen_id(&id),
	)

	// Move exactly in time, leaving the original 14-bit amount alone.
	press(&c, e, down, false)
	c.mx = roll_x(&c, e, 970)
	motion(&c, e)
	testing.expect(t, e.drag.value == 16379 && e.drag.col == 960)
	key_event(e, {key = s.K_ESCAPE})
	release(e)
	testing.expect(t, e.current.revision == 2 && e.grid.pattern.expression[1].tick == 10)
	c.mx = roll_x(&c, e, 10)
	press(&c, e, down, false, s.KMOD_ALT)
	c.mx = roll_x(&c, e, 970)
	motion(&c, e)
	at := e.drag.col
	release(e)
	if !testing.expect(
		t,
		e.current.revision == 3 && at != 960 && e.grid.pattern.expression[1].tick == at,
	) {return}
	press(&c, e, down, false, {}, true)
	release(e)
	testing.expect(t, e.current.revision == 4 && e.grid.pattern.expression[1].value == 8192)
	press(&c, e, down, true)
	release(e)
	testing.expect(t, e.current.revision == 5 && len(e.grid.pattern.expression) == 4)
	dispatch(e, {op = .Undo})
	index_lane(e)
	if !testing.expect(
		t,
		len(d.points) == 1 && d.points[0].tick == at && d.points[0].value == 8192,
	) {return}
	dispatch(e, {op = .Redo})
	index_lane(e)
	testing.expect_value(t, len(d.points), 0)

	// New points are pattern-wide. Redrawing the same grid time replaces
	// its effective value, without stacking invisible duplicates.
	c.mx, c.my = roll_x(&c, e, 500), l.velocity + 8
	empty := Action {
		op  = .ControlPoint,
		row = -1,
	}
	press(&c, e, empty, false)
	release(e)
	c.my = l.bottom - 8
	press(&c, e, empty, false)
	release(e)
	index_lane(e)
	if !testing.expect(
		t,
		len(d.points) == 1 && d.points[0].tick == 480 && d.points[0].phase == 2,
	) {return}
	testing.expect(t, d.points[0].value == 0 && e.current.revision == 9)
	c.mx = c.w
	e.writes.enabled = true
	press(&c, e, empty, false)
	release(e)
	if !testing.expect(t, wait_edits(e) && !e.error) {return}
	index_lane(e)
	testing.expect(t, len(d.points) == 2 && d.points[1].tick == e.grid.pattern.length)
	testing.expect(t, e.grid.pattern.notes[0].duration == 282)
	press(&c, e, empty, false)
	e.drag.control.revision -= 1
	release(e)
	testing.expect(t, e.error && !edit_busy(e) && e.current.revision == 10)
}

@(test)
controller_lane_pixels :: proc(t: ^testing.T) {
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO}), string(s.GetError())) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c := new(Canvas)
	defer free(c)
	defer close_canvas(c)
	if !testing.expect(t, open_canvas(c, true)) {return}
	dir, err := os.mkdir_temp("", "sig-lane-pixel-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_composer(t, e, dir) {return}
	defer close_editor(e)
	import_score(e, channel_fixture(t, dir), expression = true)
	if !testing.expect(t, !e.error && active_roll(e)) {return}
	if #config(SIG_CONTROLLER_PROBE, false) {benchmark_controller(t, c, e); return}
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		use_layout(e, ws.preset(.Studio))
		reveal_panel(e, .Roll)
		c.mx, c.my = -1, -1
		draw(c, e)
		r := panel_bounds(.Roll, e.space.geometry.panel_rects[.Roll])
		l := detail_layout(e, r.h, .Roll)
		c.mx, c.my = r.x + 32, r.y + l.velocity + 16
		hit := draw(c, e)
		if !testing.expect(t, hit.op == .RollMenu && hit.delta == int(Roll_Menu.Data)) {return}
		panel_press(c, e, hit, false, false, {})
		c.my = r.y + l.velocity - 16
		hit = draw(c, e)
		if !testing.expect(t, hit.op == .RollOption && hit.delta == int(Data_Lane.Pedal)) {return}
		panel_press(c, e, hit, false, false, {})
		testing.expect(t, e.roll.data.lane == .Pedal && e.roll.menu == .Closed)
		origin := r.x + GUTTER
		w := r.w - GUTTER - PAD
		c.mx, c.my = origin + time_x(roll_window(e), 42, w), r.y + controller_y(l, .Pedal, 127)
		hit = draw(c, e)
		if !testing.expect(
			t,
			hit.op == .ControlPoint && hit.row == 3 && hit.col == 42 && hit.delta == 127,
		) {return}
		if image := s.RenderReadPixels(c.renderer, nil); testing.expect(t, image != nil) {
			defer s.DestroySurface(image)
			testing.expect(
				t,
				pixel_matches(image, i32(c.mx * scale), i32(c.my * scale), c.theme.fg),
			)
		}
		panel_press(c, e, hit, false, false, TEST_PRIMARY)
		if !testing.expect(t, picker_open(e) && e.roll.form.position == 0) {return}
		box := point_form_box(c)
		c.mx, c.my = box.x + 26, box.y + 64
		field := draw(c, e)
		if !testing.expect(
			t,
			field.op == .PointEditor && field.row == int(Point_Field.Tick),
		) {return}
		panel_press(c, e, field, false, false, {})
		testing.expect(t, e.roll.form.field == .Tick)
		key_event(e, {key = s.K_ESCAPE})
		testing.expect(t, !picker_open(e) && e.current.revision == 1)
		c.mx, c.my = origin + time_x(roll_window(e), 42, w), r.y + controller_y(l, .Pedal, 127)
		panel_press(c, e, hit, false, false, {})
		c.mx += 2
		c.my = r.y + controller_y(l, .Pedal, 0)
		panel_motion(c, e)
		draw(c, e)
		testing.expect(t, e.drag.value == 0 && e.drag.col == 42)
		key_event(e, {key = s.K_ESCAPE})
		testing.expect(t, e.current.revision == 1 && e.grid.pattern.expression[3].value == 127)
		for lane in Data_Lane {
			e.roll.data.lane = lane
			draw(c, e)
			testing.expect(t, caption_width(c, .Caption, lane_info(lane).title) <= 97)
		}
	}
}

@(test)
controller_ties :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	events := [?]model.Expression_Event {
		{"end", "mod", "before", 120, 0},
		{"late", "mod", "after", 96, 70},
		{"first", "mod", "before", 96, 30},
		{"at", "mod", "attack", 96, 55},
		{"other", "bend", "attack", 0, 8192},
		{"second", "mod", "before", 96, 35},
	}
	p := model.Pattern {
		length     = 120,
		expression = events[:],
	}
	e.grid.pattern = &p
	e.roll.data.lane = .Mod
	defer delete(e.roll.data.points)
	index_lane(e)
	if !testing.expect_value(t, len(e.roll.data.points), 5) {return}
	for expected, i in ([5]int{2, 5, 3, 1, 0}) {
		testing.expect_value(t, e.roll.data.points[i].index, expected)
	}
	testing.expect(t, events[0].id == "end" && e.roll.data.counts[.Bend] == 1)
	e.roll.data.lane = .Bend
	index_lane(e)
	testing.expect(t, len(e.roll.data.points) == 1 && e.roll.data.points[0].value == 8192)
	// Short and expanded docks keep both extrema and pitch center exactly reachable.
	for h in 42 ..= 115 {
		l := Layout {
			bottom = h,
		}
		for v in ([3]int{0, 8192, 16383}) {
			testing.expect_value(t, controller_value(l, .Bend, controller_y(l, .Bend, v)), v)
		}
	}
}

@(test)
point_editor_keyboard :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-points-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_composer(t, e, dir) {return}
	defer close_editor(e)
	import_score(e, channel_fixture(t, dir), expression = true)
	if !testing.expect(t, !e.error && active_roll(e)) {return}
	key_event(e, {key = s.K_V})
	key_event(e, {key = s.K_END})
	key_event(e, {key = s.K_RETURN, mod = s.KMOD_SHIFT})
	f := &e.roll.form
	if !testing.expect(
		t,
		f.active && f.field == .Amount && f.tick == 42 && f.value == 127,
	) {return}
	key_event(e, {key = s.K_RIGHTBRACKET})
	testing.expect(t, f.tick == 314 && f.value == 0 && f.row == 4)
	key_event(e, {key = s.K_LEFTBRACKET})
	for key in ([3]s.Keycode{s.K_KP_1, s.K_KP_2, s.K_KP_8}) {key_event(e, {key = key})}
	key_event(e, {key = s.K_RETURN})
	key_event(e, {key = s.K_RIGHTBRACKET})
	testing.expect(t, f.active && f.tick == 42 && f.value == 128 && e.current.revision == 1)
	key_event(e, {key = s.K_BACKSPACE})
	key_event(e, {key = s.K_3})
	key_event(e, {key = s.K_TAB})
	key_event(e, {key = s.K_3})
	key_event(e, {key = s.K_TAB})
	key_event(e, {key = s.K_3})
	key_event(e, {key = s.K_7})
	key_event(e, {key = s.K_KP_ENTER})
	if !testing.expect(t, !f.active && !e.error && e.current.revision == 2) {return}
	p := e.grid.pattern.expression[3]
	testing.expect(t, p.value == 123 && p.tick == 37 && p.phase == "after" && p.kind == "sustain")
	dispatch(e, {op = .Undo})
	testing.expect(t, e.current.revision == 3 && e.grid.pattern.expression[3].tick == 42)
	e.roll.data.lane = .Bend
	point_editor_at_cursor(e)
	// Changing the event phase alone must commit. Keyboard auto-repeat
	// cannot insert a second event after the dialog closes.
	point_action(e, .Phase, 2)
	key_event(e, {key = s.K_RETURN, repeat = true})
	testing.expect(t, e.current.revision == 3 && f.active)
	key_event(e, {key = s.K_RETURN})
	testing.expect(t, e.current.revision == 4 && e.grid.pattern.expression[1].phase == "after")
	point_editor_at_cursor(e)
	dispatch(e, {op = .Undo})
	point_action(e, .Delete)
	testing.expect(t, e.error && e.current.revision == 5 && len(e.grid.pattern.expression) == 5)
}
