package main

import "../../src/audio"
import "../../src/model"
import "core:math"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

@(private = "file")
mix_test_peak :: proc(e: ^Editor) -> f64 {
	if e.current.plan == nil {return -1}
	cur: audio.Cursor
	frames: [512][2]f32
	audio.process(e.current.plan, &cur, frames[:], false)
	peak: f32
	for frame in frames {peak = max(peak, abs(frame.x), abs(frame.y))}
	return f64(peak)
}

@(test)
mixer_serial_bus_undo_and_reload :: proc(t: ^testing.T) {
	dir, why := os.mkdir_temp("", "sig-bus-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	dispatch(&e, {op = .Toggle, row = 0, col = 0})
	e.view = .Mixer
	e.space.focus = .Mixer
	dispatch(&e, mix_button(.Output_Picker, 0))
	mix_write(&e, mix_button(.Output_Level, 0), -4)
	dry := mix_test_peak(&e)
	rev := e.current.revision
	testing.expect(t, dry > 0 && e.mix.page == .Output)
	testing.expect(t, mixer_key(&e, {key = s.K_N}))
	if !testing.expect(
		t,
		e.current.revision == rev + 1 &&
		len(e.current.project.tracks) == 2 &&
		mix_channel(&e).row == 1,
	) {return}
	testing.expect(t, mix_test_peak(&e) == dry && e.current.project.tracks[0].output_gain_db == -4)
	dispatch(&e, mix_button(.Output_Picker, 0))
	dispatch(&e, mix_button(.New_Bus))
	p := e.current.project
	if !testing.expect(
		t,
		e.current.revision == rev + 2 &&
		len(p.tracks) == 3 &&
		len(p.routes) == 2 &&
		len(p.clips) == 1,
	) {return}
	testing.expect(
		t,
		p.tracks[2].name == "Bus 2" && p.tracks[2].gain_db == 0 && p.tracks[2].output_gain_db == 0,
	)
	testing.expect(t, p.routes[0] == model.Route{p.tracks[0].id, p.tracks[2].id, 0, false})
	testing.expect(t, p.routes[1] == model.Route{p.tracks[2].id, p.tracks[1].id, 0, false})
	testing.expect_value(t, mix_test_peak(&e), dry)
	dispatch(&e, {op = .Undo})
	testing.expect(t, len(e.current.project.tracks) == 2 && len(e.current.project.routes) == 1)
	dispatch(&e, {op = .Redo})
	if !testing.expect(t, refresh(&e, true) && len(e.current.project.routes) == 2) {return}
	for row in ([2]int{1, 2}) {
		dispatch(&e, {op = .Mute, row = row})
		testing.expect_value(t, mix_test_peak(&e), 0.0)
		dispatch(&e, {op = .Undo})
		testing.expect_value(t, mix_test_peak(&e), dry)
	}
	dispatch(&e, mix_button(.Output_Picker, 1))
	ch := mix_channel(&e)
	for op in ([3]Mix_Op{.Set_Output, .Set_Send, .Parallel}) {
		testing.expect_value(t, mix_route_status(&e, &ch, 0, op), Route_Status.Feedback)
		testing.expect_value(t, mix_route_status(&e, &ch, 1, op), Route_Status.Source)
	}
	testing.expect_value(
		t,
		mix_route_status(&e, &ch, model.MAX_ITEMS, .Set_Output),
		Route_Status.Invalid,
	)
	rev = e.current.revision
	if !testing.expect(
		t,
		request(
			&e,
			"apply",
			`{"version":1,"commands":[{"op":"project.tempo","tempo_milli":131000}]}`,
		),
	) {return}
	dispatch(&e, mix_button(.New_Bus))
	testing.expect(t, e.error && e.current.revision == rev)
	testing.expect(
		t,
		refresh(&e, true) &&
		len(e.current.project.tracks) == 3 &&
		e.current.project.tempo_milli == 131000,
	)
}

@(test)
mixer_parallel_levels_and_master :: proc(t: ^testing.T) {
	dir, why := os.mkdir_temp("", "sig-output-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	dispatch(&e, {op = .Toggle, row = 0, col = 0})
	edit(
		&e,
		`{"op":"track.create","id":"a","name":"Drums"},{"op":"track.create","id":"b","name":"Echo"}`,
	)
	dry := mix_test_peak(&e)
	if !testing.expect(t, dry > 0) {return}
	dispatch(&e, mix_button(.Output_Picker, 0))
	dispatch(&e, mix_button(.Set_Output, 1))
	dispatch(&e, mix_button(.Parallel, 2))
	ch := mix_channel(&e)
	if !testing.expect(t, ch.output == 1 && ch.send_count == 1 && e.mix.page == .Output) {return}
	testing.expect(t, abs(mix_test_peak(&e) - 2 * dry) < 1e-6)
	testing.expect_value(t, mix_route_status(&e, &ch, 1, .Parallel), Route_Status.In_Use)
	testing.expect_value(t, mix_route_status(&e, &ch, 2, .Set_Output), Route_Status.In_Use)
	mix_write(&e, mix_button(.Send_Level, ch.sends[0]), -9)
	mix_write(&e, mix_button(.Output_Level, 0), -3)
	a, b := dry * math.pow(10.0, -3.0 / 20), dry * math.pow(10.0, -9.0 / 20)
	testing.expect(t, abs(mix_test_peak(&e) - a - b) < 1e-6)
	dispatch(&e, {op = .Mute, row = 1})
	testing.expect(t, abs(mix_test_peak(&e) - b) < 1e-6)
	dispatch(&e, {op = .Undo})
	dispatch(&e, {op = .Mute, row = 2})
	testing.expect(t, abs(mix_test_peak(&e) - a) < 1e-6)
	dispatch(&e, {op = .Undo})
	// Add Master in parallel. The previous main keeps its level.
	rev := e.current.revision
	dispatch(&e, mix_button(.Parallel, -1))
	ch = mix_channel(&e)
	testing.expect(t, e.current.revision == rev + 1 && ch.output == -1 && ch.send_count == 2)
	testing.expect(t, abs(mix_test_peak(&e) - dry - a - b) < 1e-6)
	dispatch(&e, mix_button(.Parallel, 2))
	testing.expect(t, refresh(&e, true) && abs(mix_test_peak(&e) - dry - a) < 1e-6)
	dispatch(&e, mix_button(.Set_Send, 2))
	ch = mix_channel(&e)
	idx := mix_send_index(e.current.project, &ch, 2)
	if !testing.expect(t, idx >= 0) {return}
	testing.expect_value(t, e.current.project.routes[idx].gain_db, -12.0)
	dispatch(&e, mix_button(.Output_Picker, 2))
	ch = mix_channel(&e)
	testing.expect_value(t, mix_route_status(&e, &ch, 0, .Parallel), Route_Status.Feedback)
}

// Exercise the actual strip and output picker targets under dummy video.
verify_mixer_outputs :: proc(t: ^testing.T, c: ^Canvas) {
	dir, why := os.mkdir_temp("", "sig-mix-picker-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	e.view = .Mixer
	e.space.focus = .Mixer
	edit(
		&e,
		`{"op":"track.create","id":"bus","name":"Stereo drums parallel bus west wing reverb"}`,
	)
	saved := c.w
	defer {c.w = saved}
	for width in ([2]int{620, 1130}) {
		c.w = SIDE + width
		e.mix = {}
		l := Layout {
			split  = -16,
			bottom = 445,
		}
		ml, panel, _ := mixer_geometry(c, &e, l)
		out := mixer_strip_parts(ml, 0).output
		c.mx, c.my = out.x + 12, out.y + 10
		a: Action
		mixer(c, &e, l, &a)
		if !testing.expect_value(t, a, mix_button(.Output_Picker, 0)) {return}
		dispatch(&e, a)
		// Master level, then the Feed control for track #2.
		c.mx = panel.x + panel.w - 50
		c.my = panel.y + 69 + 14
		mixer(c, &e, l, &a)
		if !testing.expect(t, a.op == .MixDrag && a.delta == int(Mix_Op.Output_Level)) {return}
		before := e.current.revision
		press(c, &e, a, false)
		c.mx -= 10
		motion(c, &e)
		testing.expect_value(t, before, e.current.revision)
		release(&e)
		testing.expect(t, e.current.project.tracks[0].output_gain_db == -1.5)
		c.mx += 10
		c.my += 2 * 35
		mixer(c, &e, l, &a)
		if !testing.expect_value(t, a, mix_button(.Parallel, 1)) {return}
		dispatch(&e, a)
		mixer(c, &e, l, &a)
		if !testing.expect(t, a.op == .MixDrag && a.delta == int(Mix_Op.Send_Level)) {return}
		before = e.current.revision
		press(c, &e, a, false)
		c.mx -= 30
		motion(c, &e)
		key_event(&e, {key = s.K_ESCAPE})
		release(&e)
		testing.expect_value(t, e.current.revision, before)
		key_event(&e, {key = s.K_LEFT, mod = s.KMOD_SHIFT})
		key_event(&e, {key = s.K_LEFT})
		testing.expect(
			t,
			e.current.project.routes[0].gain_db == -1.1 &&
			e.current.project.tracks[0].output_gain_db == -1.5,
		)
		key_event(&e, {key = s.K_BACKSPACE})
		testing.expect_value(t, e.current.project.routes[0].gain_db, 0.0)
		key_event(&e, {key = s.K_RETURN, mod = s.KMOD_SHIFT})
		testing.expect_value(t, len(e.current.project.routes), 0)
		key_event(&e, {key = s.K_RETURN, mod = s.KMOD_SHIFT})
		testing.expect_value(t, len(e.current.project.routes), 1)
		c.mx = panel.x + panel.w - 120
		mixer(c, &e, l, &a)
		testing.expect_value(t, a, mix_button(.Parallel, 1))
		dispatch(&e, a)
		testing.expect_value(t, len(e.current.project.routes), 0)
		c.mx, c.my = panel.x + panel.w - 120, panel.y + 48
		mixer(c, &e, l, &a)
		testing.expect_value(t, a, mix_button(.New_Bus))
		mix_write(&e, mix_button(.Output_Level, 0), 0)
	}
}

@(test)
mixer_output_fader_curve :: proc(t: ^testing.T) {
	for step in -1200 ..= 0 {
		db := f64(step) / 10
		position := mix_normal(SEND_INFO, db)
		testing.expect(t, position >= 0 && position <= 1)
		testing.expect(t, abs(mix_units(SEND_INFO, position) - db) < 1e-9)
	}
	testing.expect(t, mix_normal(SEND_INFO, -3) - mix_normal(SEND_INFO, -15) > 0.3)
}
