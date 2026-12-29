package main

import "../../src/audio"
import "../../src/model"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

@(test)
mixer_insert_edits_and_undo :: proc(t: ^testing.T) {
	dir, why := os.mkdir_temp("", "sig-rack-ui-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	e.view = .Mixer
	e.space.focus = .Mixer
	dispatch(e, {op = .Toggle, row = 0, col = 0})
	dispatch(e, mix_button(.Inspect, 0))
	dispatch(e, mix_button(.Insert, 0))
	p := e.current.project
	if !testing.expect(t, len(p.effects) == 1 && !e.error, string(e.hint[:e.hint_size])) {return}
	testing.expect(t, p.effects[0].track == p.tracks[0].id && p.effects[0].kind == "compressor")
	rev := e.current.revision
	c := new(Canvas)
	defer free(c)
	d := Drag {
		action = {op = .MixDrag, delta = int(Mix_Op.Parameter), row = 0, col = 7},
	}
	if !testing.expect(t, mix_begin(c, e, &d, false)) {return}
	d.moved = true
	c.my = 40
	mix_motion(c, e, &d)
	mix_finish(e, d, true)
	testing.expect_value(t, e.current.revision, rev)
	mix_finish(e, d, false)
	testing.expect_value(t, e.current.revision, rev + 1)
	testing.expect(
		t,
		math.abs(model.effect_value(&e.current.project.effects[0], "threshold_db") + 28) < 1e-6,
	)
	testing.expect(t, !mix_begin(c, e, &d, true))
	testing.expect_value(
		t,
		model.effect_value(&e.current.project.effects[0], "threshold_db"),
		-18.0,
	)
	testing.expect(t, mixer_key(e, {key = s.K_B}))
	testing.expect(t, e.current.project.effects[0].bypassed)
	dispatch(e, {op = .Undo})
	testing.expect(t, !e.current.project.effects[0].bypassed)
	dispatch(e, mix_button(.Inspect, -1))
	dispatch(e, mix_button(.Insert, 5))
	dispatch(e, mix_button(.Insert, 0))
	p = e.current.project
	if !testing.expect(t, len(p.effects) == 3 && !e.error, string(e.hint[:e.hint_size])) {return}
	testing.expect(t, p.effects[1].kind == "compressor" && p.effects[2].kind == "limiter")
	testing.expect(t, p.effects[0].track == p.tracks[0].id && p.effects[1].track == "")
	testing.expect(t, e.current.plan != nil && e.current.plan.latency == 192)
	dispatch(e, mix_button(.Remove, 1))
	testing.expect(
		t,
		len(e.current.project.effects) == 2 && e.current.project.effects[1].kind == "limiter",
	)
	// Master and track can each end with a limiter. Undo, redo and
	// bypass compile the corresponding latency without changing duration.
	end := e.current.plan.frames
	dispatch(e, mix_button(.Inspect, 0))
	mix_page(&e.mix, .Add)
	ch := mix_channel(e)
	add, _, enabled, _ := mix_choice(e, &ch, 5)
	if !testing.expect(t, enabled) {return}
	dispatch(e, add)
	if !testing.expect(t, !e.error && e.current.plan != nil, string(e.hint[:e.hint_size])) {return}
	testing.expect(t, e.current.plan.latency == 384 && e.current.plan.frames == end)
	mix_page(&e.mix, .Add)
	_, _, enabled, _ = mix_choice(e, &ch, 5)
	testing.expect(t, !enabled)
	dispatch(e, {op = .Undo})
	testing.expect_value(t, e.current.plan.latency, 192)
	dispatch(e, {op = .Redo})
	testing.expect_value(t, e.current.plan.latency, 384)
	ch = mix_channel(e)
	dispatch(e, mix_button(.Power, ch.stages[1]))
	testing.expect_value(t, e.current.plan.latency, 192)
}

@(test)
mixer_send_route_and_isolated_scroll :: proc(t: ^testing.T) {
	dir, why := os.mkdir_temp("", "sig-rack-routes-*", context.allocator)
	if !testing.expect(t, why == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	dispatch(e, {op = .Variation, delta = int(Variation.New)})
	p := e.current.project
	if !testing.expect(t, len(p.tracks) == 2 && !e.error, string(e.hint[:e.hint_size])) {return}
	e.view = .Mixer
	e.space.focus = .Mixer
	old := e.first_track
	e.mix.visible = 1
	testing.expect(t, mixer_wheel(e, -1))
	testing.expect(t, e.mix.first == 1 && e.first_track == old)
	mix_focus(e, 0)
	dispatch(e, mix_button(.Set_Send, 1))
	p = e.current.project
	if !testing.expect(t, len(p.routes) == 1 && p.routes[0].send) {return}
	testing.expect_value(t, p.routes[0].gain_db, -12.0)
	mix_write(e, mix_button(.Send_Level, 0), -5.0)
	testing.expect_value(t, e.current.project.routes[0].gain_db, -5.0)
	dispatch(e, mix_button(.Remove_Send, 0))
	testing.expect_value(t, len(e.current.project.routes), 0)
	dispatch(e, mix_button(.Set_Output, 1))
	p = e.current.project
	if !testing.expect(t, len(p.routes) == 1 && !p.routes[0].send) {return}
	testing.expect(
		t,
		p.routes[0].source == p.tracks[0].id && p.routes[0].destination == p.tracks[1].id,
	)
	// The same guarded command boundary rejects a feedback cycle from the UI.
	mix_focus(e, 1)
	before := e.current.revision
	dispatch(e, mix_button(.Set_Output, 0))
	testing.expect(t, e.error && e.current.revision == before)
	mix_focus(e, 0)
	dispatch(e, mix_button(.Set_Output, -1))
	testing.expect_value(t, len(e.current.project.routes), 0)
}

@(test)
mixer_inspector_geometry :: proc(t: ^testing.T) {
	c := new(Canvas)
	e := new(Editor)
	defer free(c)
	defer free(e)
	p := model.Project {
		tracks = make([]model.Track, 16),
	}
	defer delete(p.tracks)
	slot := Snapshot {
		project = &p,
	}
	e.current = &slot
	for width in ([?]int{495, 680, 829, 830, 1194, 1570}) {
		c.w = SIDE + width
		for h in ([?]int{294, 420, 740}) {
			l := Layout {
				split  = -16,
				bottom = h,
			}
			ml, panel, wide := mixer_geometry(c, e, l)
			testing.expect(t, ml.y >= 32 && ml.y + ml.h <= h)
			testing.expect(
				t,
				panel.x >= SIDE && panel.x + panel.w <= c.w && panel.y + panel.h <= h,
			)
			if wide {testing.expect(t, ml.master_x + ml.master_w < panel.x)}
			for i in 0 ..< ml.count {
				part := mixer_strip_parts(ml, i)
				testing.expect(t, part.strip.x + part.strip.w <= ml.master_x)
				testing.expect(t, part.readout.y + part.readout.h < ml.y + ml.h)
			}
		}
	}
}

// Drive the actual callback without opening a device. Match an independent
// stream exactly across handoffs, including the old side of the crossfade.
@(test)
mixer_playback_snapshot_handoff :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-insert-handoff-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	e.view = .Mixer
	e.space.focus = .Mixer
	dispatch(e, {op = .Toggle, row = 0, col = 0})
	dispatch(e, mix_button(.Inspect, 0))
	dispatch(e, mix_button(.Insert, 1))
	dispatch(e, mix_button(.Inspect, -1))
	dispatch(e, mix_button(.Insert, 5))
	active := e.current
	if !testing.expect(t, active.plan != nil && active.plan.latency > 0 && !e.error) {return}
	a: vm.Arena
	defer vm.arena_destroy(&a)
	alloc := vm.arena_allocator(&a)
	reference, why := audio.prepare_cursor(active.plan, alloc)
	if !testing.expect_value(t, why, "") {return}
	testing.expect(t, reference.inserts != active.seed.inserts)
	got, want: [257][2]f32
	rt := &e.rt
	transport_play(rt)
	for i in 0 ..< 4 {
		if i == 2 {publish(rt, active)}
		process(rt, got[:])
		audio.process(active.plan, &reference, want[:], true)
		testing.expect(t, got == want && got != [257][2]f32{})
		testing.expect(t, rt.active == active && active.borrows == 1)
	}
	for trial in 0 ..< 3 {
		old: [FADE][2]f32
		audio.process(active.plan, &reference, old[:], true)
		if trial == 0 {
			transport_seek(rt, 37)
			audio.seek(active.plan, &reference, 37)
		} else {
			// Rapid producer updates retire all pending snapshots except
			// the last. The original stream is still held for its fade.
			for _ in 0 ..< 3 {dispatch(e, mix_button(.Power, 1))}
			if !testing.expect(t, active != e.current && active.borrows == 1 && !e.error) {return}
			frame := rt.cursor.frame
			reference, why = audio.prepare_cursor(e.current.plan, alloc)
			if !testing.expect_value(t, why, "") {return}
			audio.seek(e.current.plan, &reference, frame)
		}
		audio.process(e.current.plan, &reference, want[:], true)
		for &s, i in want[:FADE] {s = old[i] + (s - old[i]) * (f32(i + 1) / FADE)}
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			process(rt, got[:])
		}
		testing.expect(t, got == want)
		if trial > 0 {testing.expect(t, active.borrows == 0)}
		active = e.current
		testing.expect(
			t,
			rt.active == active && active.borrows == 1 && rt.cursor.frame == reference.frame,
		)
	}
	retained := rt.cursor.frame
	transport_pause(rt)
	process(rt, got[:])
	testing.expect(t, !rt.playing && rt.cursor.frame == retained)
	transport_play(rt)
	process(rt, got[:])
	audio.seek(active.plan, &reference, retained)
	audio.process(active.plan, &reference, want[:], true)
	testing.expect(t, got == want)
	rt.once = true
	transport_seek(rt, active.plan.frames - 17)
	process(rt, got[:])
	testing.expect(t, !rt.playing && rt.cursor.frame == 0)
	transport_play(rt)
	process(rt, got[:])
	audio.seek(active.plan, &reference, 0)
	audio.process(active.plan, &reference, want[:], false)
	testing.expect(t, got == want && rt.playing)
}
