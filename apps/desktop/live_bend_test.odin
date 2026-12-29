package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:os"
import "core:testing"

@(test)
wheel_kept_from_controller :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-wheel-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_composer(t, e, dir) {return}
	defer close_editor(e)
	midi_init(e)
	c := e.rt.controller
	if !testing.expect_value(
		t,
		audio.bind_controller(c, "", "", RATE, 0, 0, model.SOUND_KEYS),
		"",
	) {return}
	tempo := e.current.project.tempo_milli
	b := model.bar_ticks(e.current.project.meter)
	buf: [96][2]f32
	// A synthetic consumer drains the actual native controller at exact
	// arrangement frames without touching an audio or MIDI device.
	e.midi.input.active = true
	for i in 0 ..< 5 {
		switch i {
		case 0:
			midi_sink(&e.rt, 0x0000e0) // bent before the retained excerpt
			midi_sink(&e.rt, 0x503990)
		case 1:
			midi_sink(&e.rt, 0x003980)
			midi_sink(&e.rt, 0x7f7fe2)
			midi_sink(&e.rt, 0x703c90)
			midi_sink(&e.rt, 0x504090)
			midi_sink(&e.rt, 0x403c92)
		case 2:
			midi_sink(&e.rt, 0x7f40b0)
			midi_sink(&e.rt, 0x003c80)
			midi_sink(&e.rt, 0x004080)
			midi_sink(&e.rt, 0x3030e0)
			midi_sink(&e.rt, 0x4000e2)
		case 3:
			midi_sink(&e.rt, 0x4000e0)
			midi_sink(&e.rt, 0x003c82)
		case 4:
			midi_sink(&e.rt, 0x0040b0)
		}
		audio.controller_mix(c, buf[:], model.frame(b + 24 * (i - 1), tempo, RATE), true, tempo)
		drain_midi(e)
	}
	e.midi.input.active = false
	remember(&e.take, "", 80, b + 72, tempo, true, 1, .Keys) // typing stays centered
	e.take_size = 0
	keep_take(e)
	if !testing.expect(t, !e.error && e.current.revision == 1 && e.take.count == 0) {return}
	p := e.current.project
	if !testing.expect(
		t,
		len(p.samples) == 1 && len(p.tracks) == 3 && len(p.clips) == 3 && len(p.patterns) == 3,
	) {return}
	for clip in p.clips {testing.expect_value(t, clip.tick, b)}
	testing.expect_value(t, p.tracks[0].midi_channel, 1)
	testing.expect_value(t, p.tracks[1].midi_channel, 3)
	testing.expect_value(t, p.tracks[2].midi_channel, 2)
	a, d, plain := &p.patterns[0], &p.patterns[1], &p.patterns[2]
	if !testing.expect(
		t,
		len(a.expression) == 3 && len(d.expression) == 2 && len(plain.expression) == 0,
	) {return}
	testing.expect(t, len(a.notes) == 2 && a.notes[0].duration == 72 && a.notes[1].duration == 72)
	testing.expect(t, a.expression[0].value == 0 && a.expression[0].tick == 0)
	testing.expect(t, a.expression[1].value == (48 << 7 | 48) && a.expression[1].tick == 24)
	testing.expect(t, a.expression[2].value == 8192 && a.expression[2].tick == 48)
	testing.expect(t, d.expression[0].value == 16383 && d.expression[1].value == 8192)
	dispatch(e, {op = .Undo})
	testing.expect(t, len(e.current.project.samples) == 0 && e.current.revision == 2)
	dispatch(e, {op = .Redo})
	if !testing.expect(t, len(e.current.project.patterns) == 3 && e.current.revision == 3) {return}
	testing.expect_value(t, len(e.current.project.patterns[0].expression), 3)
}

@(test)
wheel_channel_ownership :: proc(t: ^testing.T) {
	log := new(Take_Wheel)
	defer free(log)
	take: Take
	p := model.Project {
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "other", midi_channel = 4}},
		patterns    = []model.Pattern{{id = "prev", notes = []model.Note{{id = "n"}}}},
		clips       = []model.Clip{{track = "other", pattern = "prev", muted = true}},
	}
	for id, i in ([3]string{"a", "b", "b"}) {
		ch := u8(5 if i == 2 else 4)
		remember_held(&take, 1, id, 60, i * 50, 120000, true, 0, 100, .Keys, log, ch, -4096)
		release_held_hit(&take, 1, i * 50 + 40, 120000, true, 0)
	}
	plan, why := take_wheels(&take, &p, 0, 200, false)
	if !testing.expect(t, why == "" && len(plan.points) == 3) {return}
	testing.expect(t, plan.channels[2] == 1 && plan.channels[3] == 2 && plan.channels[4] == 5)
	testing.expect(t, plan.groups[0] != plan.groups[1] && plan.groups[1] != plan.groups[2])
	// All channels occupied by existing parts. Refuse to double-assign.
	tracks: [16]model.Track
	clips: [16]model.Clip
	for &track, i in tracks {
		track.id = fmt.tprintf("t%d", i)
		track.midi_channel = i + 1
		clips[i] = {
			track   = track.id,
			pattern = "prev",
		}
	}
	p.tracks, p.clips = tracks[:], clips[:]
	_, _, why = take_batch(&take, &p, 0, 1)
	testing.expect_value(t, why, "No free MIDI channel for wheel · Free a channel and retry")
}

@(test)
wheel_same_tick_release :: proc(t: ^testing.T) {
	log := new(Take_Wheel)
	defer free(log)
	take: Take
	remember_held(&take, 1, "", 60, 0, 120000, true, 0, 127, .Keys, log, 4, 0)
	remember_held(&take, 2, "", 61, 50, 120000, true, 0, 127, .Keys, log, 4, 0)
	remember_wheel(&take, 4, 10, 100, 120000, true, 50_000_000)
	release_held_hit(&take, 1, 100, 120000, true, 51_000_000)
	release_held_hit(&take, 2, 130, 120000, true, 80_000_000)
	plan, why := take_wheels(&take, &model.Project{}, 0, 3840, false)
	if !testing.expect(t, why == "" && len(plan.points) == 1) {return}
	testing.expect(t, plan.points[0].tick == 100 && plan.points[0].value == 10)
}

@(test)
wheel_saved_prefix :: proc(t: ^testing.T) {
	log := new(Take_Wheel)
	defer free(log)
	take: Take
	remember_held(&take, 1, "", 60, 0, 120000, false, 0, 127, .Keys, log, 1, 0)
	remember_wheel(&take, 1, 10, 0, 120000, false, 50_000_000)
	release_held_hit(&take, 1, 0, 120000, false, 90_000_000)
	through := take.next_seq
	remember_held(&take, 1, "", 61, 0, 120000, false, 100_000_000, 127, .Keys, log, 1, 10)
	remember_wheel(&take, 1, 11, 0, 120000, false, 150_000_000)
	remember_wheel(&take, 1, 12, 0, 120000, false, 150_000_001)
	take_saved(&take, through)
	release_held_hit(&take, 1, 0, 120000, false, 200_000_000)
	plan, why := take_wheels(&take, &model.Project{}, 0, 3840, false)
	if !testing.expect(t, why == "" && len(plan.points) == 2) {return}
	testing.expect(t, plan.points[0].tick == 0 && plan.points[0].value == 10)
	testing.expect(t, plan.points[1].tick == 96 && plan.points[1].value == 12)
}

@(test)
wheel_log_overflow :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-wheel-full-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := new(Editor)
	defer free(e)
	if !init_composer(t, e, dir) {return}
	defer close_editor(e)
	log := new(Take_Wheel)
	e.midi.wheel = log
	tempo := e.current.project.tempo_milli
	remember_held(&e.take, 1, "", 60, 0, tempo, true, 0, 127, .Keys, log, 1, 1)
	for i in 0 ..= model.MAX_EXPRESSION_EVENTS {
		remember_wheel(&e.take, 1, i16(i), i, tempo, true, u64(i))
	}
	release_held_hit(&e.take, 1, 5000, tempo, true, 5000)
	keep_take(e)
	testing.expect(t, e.error && e.current.revision == 0 && e.take.count == 1)
	// A new note invalidates the pending confirmation.
	remember(&e.take, "", 65, 4, tempo, true, 5001, .Keys)
	keep_take(e)
	testing.expect(t, e.error && e.current.revision == 0 && e.take.count == 2)
	keep_take(e)
	if !testing.expect(
		t,
		!e.error && e.current.revision == 1 && len(e.current.project.patterns) == 1,
	) {return}
	pat := &e.current.project.patterns[0]
	testing.expect(t, len(pat.notes) == 2 && len(pat.expression) == 0)
	remember_held(&e.take, 1, "", 60, 0, tempo, true, 0, 127, .Keys, log, 1, 0)
	take_wheel_gap(&e.take)
	release_held_hit(&e.take, 1, 5, tempo, true, 5)
	_, _, why := take_batch(&e.take, e.current.project, 1, 1)
	testing.expect_value(t, why, TAKE_WHEEL_GAP)
	if #config(SIG_KEYS_BENCH, false) {
		fmt.printfln(
			"Live wheel log %d bytes, capture record %d, Editor %d",
			size_of(Take_Wheel),
			size_of(audio.Performance),
			size_of(Editor),
		)
	}
}

@(test)
wheel_edit_budget :: proc(t: ^testing.T) {
	log := new(Take_Wheel)
	defer free(log)
	take: Take
	p := model.Project {
		tempo_milli = 120000,
	}
	remember_held(&take, 1, "", 60, 0, 120000, true, 0, 127, .Keys, log, 1, 0)
	for i in 0 ..< model.MAX_EXPRESSION_EVENTS {
		remember_wheel(&take, 1, i16(i + 1), i, 120000, true, u64(i))
	}
	release_held_hit(&take, 1, 4200, 120000, true, 4200)
	cmds, _, why := take_batch(&take, &p, 0, 2)
	testing.expect(
		t,
		len(cmds) == 0 && why == "Too many wheel movements for one edit · Keep fewer bars",
	)
	// A one-bar window still fits. Only the retained moves count.
	events := make([]model.Expression_Event, model.MAX_EXPRESSION_EVENTS - model.BAR)
	defer delete(events)
	p.patterns = []model.Pattern{{id = "p", expression = events}}
	plan, err := take_wheels(&take, &p, 0, model.BAR, false)
	testing.expect(t, err == "" && len(plan.points) == model.BAR)
	_, _, why = take_batch(&take, &p, 0, 2)
	testing.expect(
		t,
		why == "Too many wheel movements · Free project expression space or keep fewer bars",
	)
}
