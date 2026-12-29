package main

import "../../src/audio"
import "../../src/model"
import ws "../../src/workspace"
import "core:os"
import "core:testing"
import s "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

@(test)
pointer_keys :: proc(t: ^testing.T) {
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
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		dir, err := os.mkdir_temp("", "sig-gliss-*", context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(dir)
		defer os.remove_all(dir)
		e := new(Editor)
		defer free(e)
		if !init_composer(t, e, dir) {return}
		defer close_editor(e)
		e.space.ready = true
		e.space.tree = ws.single(.Inspector)
		draw(c, e)
		r := panel_bounds(.Inspector, e.space.geometry.panel_rects[.Inspector])
		// C4 under the C#4 overlap. Moving vertically crosses the actual
		// black-key boundary, with no additional note on the button-up.
		c.mx, c.my = r.x + 9 + (r.w - 18) / 15 - 2, r.y + 31 + 72
		c.pressed = true
		hit := draw(c, e)
		if !testing.expect(t, hit.op == .Key && hit.grip && hit.delta == 60) {return}
		panel_press(c, e, hit, false, false, {})
		testing.expect(t, pressed_pitches(e) == {60} && e.take.count == 0)
		buf: [512][2]f32
		for _ in 0 ..< 100 {
			buf = {}
			mix_keys(&e.rt.keys, buf[:])
		}
		testing.expect(t, block_peak(buf[:]) > 0 && active_voice_count(&e.rt.keys) == 1)
		c.my -= 50
		panel_motion(c, e)
		panel_motion(c, e)
		draw(c, e)
		testing.expect(t, pressed_pitches(e) == {61} && e.rt.keys.next_token == 2)
		if image := s.RenderReadPixels(c.renderer, nil); testing.expect(t, image != nil) {
			defer s.DestroySurface(image)
			testing.expect(
				t,
				pixel_matches(image, i32(c.mx * scale), i32(c.my * scale), c.theme.accent),
			)
		}
		c.pressed, c.my = false, c.my + 50
		panel_motion(c, e)
		release(e)
		mix_keys(&e.rt.keys, buf[:])
		testing.expect(t, e.take.count == 0 && active_voice_count(&e.rt.keys) == 0)
		testing.expect(t, e.rt.keys.next_token == 2 && pressed_pitches(e) == {})

		// The blank roll shares the same capture path. Start on a partial
		// top row and cross a separator without lifting or retriggering.
		e.space.tree = ws.single(.Roll)
		e.space.focus, e.space.view, e.view = .Roll, .Roll, .Roll
		e.base = 45
		draw(c, e)
		r = e.space.geometry.panel_rects[.Roll]
		l := detail_layout(e, r.h, .Roll)
		wheel_rows(e, .Roll, -0.75, 10, true)
		draw(c, e)
		rows := key_window(e, l.pad_top, l.height)
		c.mx, c.my, c.pressed = r.x + 23, r.y + l.pad_top + 1, true
		dispatch(e, {op = .Typing})
		hit = draw(c, e)
		first := 127 - rows.first
		if !testing.expect(t, hit.op == .Key && hit.delta == first) {return}
		panel_press(c, e, hit, false, false, {})
		c.my = r.y + row_y(rows, rows.first + 1) - 1
		panel_motion(c, e)
		testing.expect(t, e.take.count == 1 && e.take.notes[0].gated)
		c.my += 1
		panel_motion(c, e)
		draw(c, e)
		testing.expect(t, e.take.count == 2 && e.take.notes[0].duration > 0)
		testing.expect(t, e.take.notes[1].key == first - 1 && e.take.notes[1].gated)
		if image := s.RenderReadPixels(c.renderer, nil); testing.expect(t, image != nil) {
			defer s.DestroySurface(image)
			testing.expect(
				t,
				pixel_matches(image, i32(c.mx * scale), i32((c.my + 4) * scale), c.theme.accent),
			)
		}
		c.my = r.y + l.pad_top - 1
		panel_motion(c, e)
		testing.expect(t, pressed_pitches(e) == {} && e.take.notes[1].duration > 0)
		c.my = r.y + l.velocity - 2
		panel_motion(c, e)
		hit = draw(c, e)
		testing.expect(t, hit.op == .Key && e.take.count == 3 && e.take.notes[2].key == hit.delta)
		key_event(e, {key = s.K_ESCAPE})
		panel_motion(c, e)
		release(e)
		c.pressed = false
		mix_keys(&e.rt.keys, buf[:])
		testing.expect(t, active_voice_count(&e.rt.keys) == 0 && e.take.notes[2].duration > 0)
		testing.expect(t, e.current.revision == 0)
		dispatch(e, {op = .Keep})
		if !testing.expect(t, !e.error && e.current.revision == 1) {return}
		testing.expect(t, len(e.grid.pattern.notes) == 3 && e.take.count == 0)
	}
}

@(test)
pointer_unison :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-unison-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_composer(t, e, dir) {return}
	defer close_editor(e)
	dispatch(e, {op = .Typing})
	c := Canvas {
		pressed = true,
	}
	hit := Action {
		op    = .Key,
		grip  = true,
		delta = 60,
	}
	press(&c, e, hit, false)
	key_event(e, {key = s.K_Z})
	key_event(e, {key = s.K_Z, repeat = true})
	if !testing.expect(t, e.take.count == 2 && active_voice_count(&e.rt.keys) == 2) {return}

	// Sustain an independent unison on physical MIDI channel 1. No input
	// device is opened. Feed the controller and drain its capture ring.
	midi_init(e)
	p := e.rt.controller
	if !testing.expect(
		t,
		audio.bind_controller(p, e.root, "", RATE, 0, 0, model.SOUND_KEYS) == "",
	) {return}
	e.midi.input.active = true
	defer e.midi.input.active = false
	buf: [512][2]f32
	audio.controller_push(p, 0x7f40b0)
	audio.controller_push(p, 0x643c90)
	audio.controller_push(p, 0x003c80)
	audio.controller_mix(p, buf[:], 0, false)
	drain_midi(e)
	testing.expect(t, e.take.count == 3 && e.take.notes[2].gated)
	release(e)
	mix_keys(&e.rt.keys, buf[:])
	testing.expect(t, active_voice_count(&e.rt.keys) == 1 && e.take.notes[0].duration > 0)
	testing.expect(t, e.take.notes[1].gated && e.take.notes[2].gated)
	press(&c, e, hit, false)
	end_typing_note(e, s.K_Z)
	mix_keys(&e.rt.keys, buf[:])
	testing.expect(t, active_voice_count(&e.rt.keys) == 1 && e.take.notes[3].gated)
	end_typing(e)
	cancel_drag(e)
	mix_keys(&e.rt.keys, buf[:])
	testing.expect(t, active_voice_count(&e.rt.keys) == 0 && e.drag.action.op == .None)
	testing.expect(t, e.take.notes[2].gated && pressed_pitches(e) == {60})
	audio.controller_push(p, 0x0040b0)
	audio.controller_mix(p, buf[:], 0, false)
	drain_midi(e)
	testing.expect(t, e.take.count == 4 && pressed_pitches(e) == {})
	for h in e.take.notes[:4] {testing.expect(t, !h.gated && h.duration > 0)}
}

@(test)
pointer_wav :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-wav-keys-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir, 128, 1024) {return}
	defer close_editor(e)
	e.typing = true
	c := Canvas {
		pressed = true,
	}
	hit := Action {
		op    = .Key,
		grip  = true,
		delta = 60,
	}
	press(&c, e, hit, false)
	release(e)
	buf: [512][2]f32
	for _ in 0 ..< 3 {mix_keys(&e.rt.keys, buf[:])}
	testing.expect(t, active_voice_count(&e.rt.keys) == 1 && e.take.notes[0].duration == 0)
	for _ in 0 ..< 3 {mix_keys(&e.rt.keys, buf[:])}
	testing.expect(t, active_voice_count(&e.rt.keys) == 0)
	dispatch(e, {op = .Hold})
	press(&c, e, hit, false)
	for _ in 0 ..< 12 {mix_keys(&e.rt.keys, buf[:])}
	testing.expect(t, active_voice_count(&e.rt.keys) == 1 && e.take.notes[1].gated)
	if !testing.expect(t, refresh(e, true)) {return}
	mix_keys(&e.rt.keys, buf[:])
	testing.expect(t, e.drag.action.op == .None && active_voice_count(&e.rt.keys) == 0)
	testing.expect(t, e.take.count == 2 && e.take.notes[1].duration > 0)

	// Fill all slots before the mixer has a chance to retire the previous
	// tap. A refused strike must not latch the pointer or enter the take.
	for _ in 0 ..< len(e.rt.keys.voices) {
		press(&c, e, hit, false)
		release(e)
	}
	before := e.take.count
	press(&c, e, hit, false)
	testing.expect(t, e.error && e.drag.action.op == .None && e.take.count == before)
	mix_keys(&e.rt.keys, buf[:])
	testing.expect(t, active_voice_count(&e.rt.keys) == 0 && pressed_pitches(e) == {})
}
