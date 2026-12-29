package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import s "vendor:sdl3"

// Exercise the exact action boxes in the software renderer at both scales.
signature_hit_targets :: proc(t: ^testing.T, c: ^Canvas) {
	p := model.Project {
		tempo_milli = 120_000,
		meter       = {7, 8},
	}
	e := Editor {
		current = &Snapshot{project = &p},
	}
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		b := signature_box()
		c.mx, c.my = b.x + b.w / 2, b.y + b.h / 2
		a: Action
		header(c, &e, &a)
		testing.expect_value(t, a.op, Operation.Signature)
		panel_press(c, &e, a, false, false, {})
		if !testing.expect(t, e.signature.open) {return}
		c.mx, c.my = b.x + b.w / 2 - 142 + 2 * 72 + 34, HEADER + 91
		signature_draw(c, &e, &a)
		testing.expect(t, a.op == .Signature && Signature_Op(a.row) == .Preset && a.delta == 2)
		c.mx, c.my = b.x + b.w / 2 + 128, HEADER + 181
		signature_draw(c, &e, &a)
		panel_press(c, &e, a, false, false, {})
		testing.expect(t, e.signature.open && e.signature.value == model.Meter{7, 16})
		c.mx, c.my = 10, HEADER + 55
		signature_draw(c, &e, &a)
		panel_press(c, &e, a, false, false, {})
		testing.expect(t, !e.signature.open && project_meter(&e) == model.Meter{7, 8})
	}
	testing.expect(t, configure_snapshot(c, 1060, 680, 1))
}

@(test)
signature_editor :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-meter-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	root := fmt.tprintf("%s/Session.sigproj", dir)
	e := Editor {
		root     = root,
		manifest = fmt.tprintf("%s/project.json", root),
	}
	defer close_editor(&e)
	if !testing.expect(t, request(&e, "new", `{"name":"Writing"}`) && refresh(&e, true)) {return}
	dispatch(&e, {op = .Signature})
	key_event(&e, {key = s.K_7})
	key_event(&e, {key = s.K_SLASH})
	key_event(&e, {key = s.K_3})
	key_event(&e, {key = s.K_RETURN})
	testing.expect(
		t,
		e.signature.open && e.signature.value == model.Meter{7, 3} && e.current.revision == 0,
	)
	key_event(&e, {key = s.K_8})
	testing.expect(t, e.signature.value == model.Meter{7, 8} && e.current.revision == 0)
	key_event(&e, {key = s.K_RETURN})
	testing.expect(t, !e.signature.open && e.current.revision == 1)
	testing.expect(t, bar_ticks(&e) == 3360 && beat_ticks(&e) == 480)
	dispatch(&e, {op = .Signature})
	key_event(&e, {key = s.K_1})
	key_event(&e, {key = s.K_2})
	key_event(&e, {key = s.K_RIGHT})
	key_event(&e, {key = s.K_UP})
	testing.expect(t, e.signature.value == model.Meter{12, 16})
	key_event(&e, {key = s.K_ESCAPE})
	testing.expect(t, !e.signature.open && e.current.revision == 1)
	dispatch(&e, {op = .Signature})
	signature_press(&e, {op = .Signature, row = int(Signature_Op.Preset), delta = 1}, false)
	testing.expect(t, project_meter(&e) == model.Meter{3, 4} && e.current.revision == 2)
	dispatch(&e, {op = .Undo})
	testing.expect(t, project_meter(&e) == model.Meter{7, 8})
	dispatch(&e, {op = .Signature})
	dispatch(&e, {op = .Tempo, delta = 1})
	signature_press(&e, {op = .Signature, row = int(Signature_Op.Preset), delta = 1}, false)
	testing.expect(t, project_meter(&e) == model.Meter{7, 8} && e.error)
}

// The first input timing word and a fully compiled arrangement must play
// identical pulses even when a callback spans the first frame of a downbeat.
@(test)
signature_click :: proc(t: ^testing.T) {
	rt := new(Playback)
	defer free(rt)
	click_set(rt, true, 0)
	tempo :: 137_231
	for m in ([7]model.Meter{{1, 16}, {3, 4}, {7, 8}, {12, 8}, {16, 4}, {16, 16}, {8, 2}}) {
		beat, bar := model.beat_ticks(m), model.bar_ticks(m)
		plan := audio.Plan {
			rate        = RATE,
			tempo_milli = tempo,
			frames      = 2 * model.frame(bar, tempo, RATE),
			beat_ticks  = beat,
			bar_ticks   = bar,
		}
		first, capture, playing: [128][2]f32
		click_span(first[:], 0, tempo, RATE, 1)
		start := model.frame(bar - 1, tempo, RATE)
		on := model.frame(bar, tempo, RATE) - start
		click_arm(&rt.click.anchor, sync.atomic_load(&rt.click.anchor.word), start, tempo, m)
		process(rt, capture[:])
		testing.expect(t, rt.click.beat_ticks == beat && rt.click.bar_ticks == bar)
		testing.expect(t, silent_click_buffer(capture[:on]) && capture[on] == first[0])
		click_record_stop(rt)
		testing.expect(t, mix_click(&rt.click, playing[:], &plan, start, {}))
		testing.expect(t, playing == capture)
		if m.numerator > 1 {
			playing = {}
			_ = mix_click(&rt.click, playing[:], &plan, model.frame(beat, tempo, RATE), {})
			testing.expect(t, !silent_click_buffer(playing[:]) && playing != first)
		}
		playing = {}
		last := model.frame(bar, tempo, RATE)
		_ = mix_click(&rt.click, playing[:], &plan, last - 51, {start = 0, end = last})
		testing.expect(t, silent_click_buffer(playing[:51]) && playing[51] == first[0])
	}
}

@(test)
signature_mapped_gestures :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-bars-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)

	// Entering the same meter at a new position intentionally makes a pickup.
	rev := e.current.revision
	e.tick = 240
	dispatch(e, {op = .Signature})
	testing.expect(t, e.signature.open && e.signature.tick == 0)
	key_event(e, {key = s.K_P})
	e.tick = 3300
	key_event(e, {key = s.K_RETURN})
	if !testing.expect(t, e.current.revision == rev + 1 && signature_start(e, 240) == 240) {return}
	testing.expect_value(t, bar_fraction(e, 240), 1.0)

	e.tick = 3300
	c := Canvas {
		w  = LEFT + PAD + 960,
		h  = 740,
		my = LANES - 15,
	}
	press(&c, e, {op = .Signature}, true)
	testing.expect(t, e.signature.open && e.signature.tick == 3300)
	for key in ([4]s.Keycode{s.K_KP_7, s.K_KP_DIVIDE, s.K_KP_8, s.K_KP_ENTER}) {
		key_event(e, {key = key})
	}
	if !testing.expect(
		t,
		e.current.revision == rev + 2 && len(e.current.project.meter_points) == 2,
	) {return}
	testing.expect_value(t, bar_fraction(e, 3300), 2.0)
	testing.expect_value(t, bar_fraction(e, 4980), 2.5)
	e.tick = 3500
	dispatch(e, {op = .Signature})
	testing.expect(t, e.signature.tick == 3300 && e.signature.value == model.Meter{7, 8})
	key_event(e, {key = s.K_LEFTBRACKET})
	testing.expect(t, e.signature.tick == 240 && e.tick == 3500)
	key_event(e, {key = s.K_RIGHTBRACKET})
	testing.expect(t, e.signature.tick == 3300 && e.tick == 3500)
	key_event(e, {key = s.K_DELETE, mod = s.KMOD_GUI})
	testing.expect(t, !e.signature.open && len(e.current.project.meter_points) == 1)
	dispatch(e, {op = .Undo})
	if !testing.expect(t, len(e.current.project.meter_points) == 2) {return}
	rev = e.current.revision

	// One move, even if dozens of motion events arrive. Reject collisions.
	set_timeline(e, {0, 9600})
	c.mx, c.my = timeline_x(&c, e, 3300), LANES - 24
	marker := Action {
		op    = .Signature,
		row   = int(Signature_Op.Marker),
		grip  = true,
		delta = 3300,
	}
	press(&c, e, marker, false, s.KMOD_ALT)
	for _ in 0 ..< 36 {
		c.mx += 1
		motion(&c, e)
	}
	testing.expect(t, e.current.revision == rev && e.drag.value == 3660)
	release(e)
	testing.expect(t, e.current.revision == rev + 1 && signature_start(e, 3660) == 3660)
	dispatch(e, {op = .Undo})
	testing.expect(t, e.current.revision == rev + 2 && signature_start(e, 3660) == 3300)
	c.mx = timeline_x(&c, e, 3300)
	press(&c, e, marker, false, s.KMOD_ALT)
	c.mx = timeline_x(&c, e, 240)
	motion(&c, e)
	release(e)
	testing.expect(t, e.error && e.current.revision == rev + 2 && signature_start(e, 3660) == 3300)
}

signature_marks_at_scale :: proc(t: ^testing.T, c: ^Canvas) {
	dir, err := os.mkdir_temp("", "sig-ruler-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	e.root, e.manifest =
		fmt.aprintf("%s/Test.sigproj", dir), fmt.aprintf("%s/Test.sigproj/project.json", dir)
	e.device, e.owned_root, e.bars = true, true, 8
	defer close_editor(e)
	if !testing.expect(
		t,
		request(e, "studio", `{"name":"Counterpoint"}`) && refresh(e, true),
	) {return}
	edit(
		e,
		`{"op":"meter.set","tick":3840,"numerator":7,"denominator":8},` +
		`{"op":"tempo.set","tick":3840,"tempo_milli":113125},` +
		`{"op":"meter.set","tick":10560,"numerator":3,"denominator":4}`,
	)
	if !testing.expect(t, !e.error && len(e.current.project.meter_points) == 2) {return}
	select_clip(e, 0)
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1060, 680, scale)) {return}
		arrange_panels(c, e)
		set_timeline(e, {0, 17280})
		x := timeline_x(c, e, 3840)
		for target, i in ([3]Operation{.Signature, .Ruler, .TempoMap}) {
			a := Action {
				op = .Ruler,
			}
			c.mx, c.my = x, LANES - 23 + i * 10
			conductor_marks(c, e, 0, 17280, &a)
			testing.expect_value(t, a.op, target)
			if target != .Ruler {testing.expect(t, a.grip && a.delta == 3840)}
			if target == .Signature {
				press(c, e, a, false)
				release(e)
				testing.expect(t, e.signature.open && e.signature.tick == 3840)
				key_event(e, {key = s.K_ESCAPE})
			}
		}
		c.mx, c.my = x, LANES - 13
		press(c, e, {op = .Ruler}, true, s.KMOD_ALT)
		testing.expect(t, e.signature.open && e.signature.tick == 3840)
		c.mx, c.my = 7, HEADER + 1
		draw(c, e)
		when #config(SIG_SIGNATURE_SNAPSHOT, "") != "" {
			testing.expect(
				t,
				screenshot(
					c,
					fmt.tprintf("%s-%d.png", #config(SIG_SIGNATURE_SNAPSHOT, ""), scale),
				),
			)
		}
		key_event(e, {key = s.K_ESCAPE})
	}
	testing.expect(t, configure_snapshot(c, 1060, 680, 1))
}
