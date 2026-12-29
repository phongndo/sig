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
		c.mx, c.my = b.x + b.w / 2 - 124 + 2 * 63 + 27, HEADER + 51
		signature_draw(c, &e, &a)
		testing.expect(t, a.op == .Signature && Signature_Op(a.row) == .Preset && a.delta == 2)
		c.mx, c.my = b.x + b.w / 2 + 110, HEADER + 139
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
