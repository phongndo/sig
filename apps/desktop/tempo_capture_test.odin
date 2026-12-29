package main

import "../../src/audio"
import "../../src/model"
import "core:mem"
import "core:testing"
import ma "vendor:miniaudio"
import s "vendor:sdl3"

@(private)
capture_plan :: proc(t: ^testing.T, p: ^model.Project) -> audio.Plan {
	c := model.clock(p)
	testing.expect(t, model.index_tempos(c))
	grid := model.meter_map(p)
	testing.expect(t, model.index_meters(grid))
	return {
		rate = RATE,
		tempo_milli = c.base_milli,
		tempo_points = c.points,
		tempo_id = audio.tempo_id(c),
		meter_id = audio.meter_id(grid),
		meter_points = grid.points,
		length = 192000,
		frames = 192000,
		beat_ticks = model.beat_ticks(p.meter),
		bar_ticks = model.bar_ticks(p.meter),
	}
}

@(test)
tempo_click_loop :: proc(t: ^testing.T) {
	rt := new(Playback)
	defer free(rt)
	var_clock := model.Project {
		tempo_milli  = 120000,
		tempo_points = []model.Tempo_Point{{960, 60000, 0}},
	}
	plan := capture_plan(t, &var_clock)
	original := audio.Plan {
		rate        = RATE,
		tempo_milli = 120000,
		length      = 96000,
		frames      = 96000,
	}
	publish(rt, &Snapshot{plan = &original})
	transport_seek(rt, 24009)
	out: [709][2]f32
	process(rt, out[:])
	// Preserve a fractional position when the active plan changes.
	publish(rt, &Snapshot{plan = &plan})
	process(rt, out[:])
	testing.expect_value(t, rt.frame, 24018)
	// A loop bounded by ticks 959 and 961 has unequal halves.
	rt.loop_ticks = u64(959) << 32 | 961
	click_set(rt, true, 0)
	transport_seek(rt, 23975)
	transport_play(rt)
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		device_output(rt, out[:102])
		device_output(rt, out[102:])
	}
	reference: [75][2]f32
	click_span(reference[:], 23975, 120000, RATE, 1)
	for v, i in out {
		if !testing.expect_value(t, v, reference[i % 75]) {return}
	}
	testing.expect_value(t, rt.frame, 23975 + len(out) % 75)
	// Replace the map nine samples into the slow tick while still looping.
	// The new grid puts the click eighteen samples into that tick.
	changed := model.Project {
		tempo_milli  = 120000,
		tempo_points = []model.Tempo_Point{{960, 30000, 0}},
	}
	new_plan := capture_plan(t, &changed)
	publish(rt, &Snapshot{plan = &new_plan})
	device_output(rt, out[:])
	slow: [125][2]f32
	click_span(slow[:], 23975, 120000, RATE, 1)
	for v, i in out {
		if !testing.expect_value(t, v, slow[(43 + i) % 125]) {return}
	}
	testing.expect_value(t, rt.frame, 23975 + (43 + len(out)) % 125)
}

@(test)
tempo_pickup :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	defer record_close(e)
	p := model.Project {
		tempo_milli  = 120000,
		meter        = {7, 8},
		tempo_points = []model.Tempo_Point{{480, 60000, 0}},
	}
	if !testing.expect(t, model.index_tempos(model.clock(&p))) {return}
	e.current = &Snapshot{project = &p}
	e.device = true
	e.settings.current.recording_count_in_bars = 1
	click_set(&e.rt, true, 0)
	// Tick 1440 + 18/50 of a tick. A bar earlier is tick -1920 + 9/25.
	transport_seek(&e.rt, 60018)
	clock, why := record_prepare(e)
	if !testing.expect_value(t, why, "") {return}
	j := new(Capture_Job)
	defer free(j)
	j.clock = clock
	lead :: 108009
	testing.expect_value(t, int(clock.lead.waiting.left), lead)
	// Replace the source after arm. The metronome has its own copy.
	p.tempo_points[0].tempo_milli = 200000
	d := ma.device {
		pUserData = j,
	}
	d.capture.channels = 1
	input: [241]i16
	for &v in input {v = 1234}
	out := make([][2]f32, lead + 201)
	defer delete(out)
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		for at := 0; at < lead + 31; at += len(input) {
			capture_data(&d, nil, &input[0], u32(min(lead + 31 - at, len(input))))
		}
		for at := 0; at < len(out); at += 397 {
			device_output(&e.rt, out[at:min(at + 397, len(out))])
		}
	}
	testing.expect(t, j.start_frame == 60018 && j.skipped == lead && j.produced == 31)
	testing.expect(t, j.pcm[0] == 1234 && j.pcm[61] == 1234)
	// Compare every sample including a partial beat across the split.
	expect := make([][2]f32, len(out))
	defer delete(expect)
	for beat in ([?]int{-48000, -36000, -24000, -12000, 0, 12000, 36000, 60000}) {
		offset := beat + 47991
		lo, hi := max(0, offset), min(len(out), offset + RATE / 50)
		start := 0 if beat == 0 else 24000
		click_span(expect[lo:hi], start + lo - offset, 120000, RATE, 1)
	}
	for v, i in out {
		if v != expect[i] {testing.expectf(t, false, "mapped pickup differs at %d", i); return}
	}
	first := e.rt.click.anchor.word
	click_record_stop(&e.rt)
	testing.expect(t, !click_acquire(&e.rt.click, first) && !e.rt.click.reading)
}

@(test)
tempo_count_changed_plan :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	defer record_close(e)
	p := model.Project {
		tempo_milli  = 120000,
		tempo_points = []model.Tempo_Point{{960, 60000, 0}},
	}
	plan := capture_plan(t, &p)
	e.current = &Snapshot{project = &p, plan = &plan}
	e.device = true
	e.settings.current.recording_count_in_bars = 1
	clock, why := record_prepare(e)
	if !testing.expect_value(t, why, "") {return}
	// Same base, meter and parked frame, different future tempo.
	other := model.Project {
		tempo_milli  = 120000,
		tempo_points = []model.Tempo_Point{{960, 90000, 0}},
	}
	wrong := capture_plan(t, &other)
	publish(&e.rt, &Snapshot{plan = &wrong})
	click_arm(clock.anchor, clock.before, clock.lead.frame, clock.tempo, clock.meter)
	testing.expect(t, count_activate(clock.lead))
	out: [128][2]f32
	device_output(&e.rt, out[:])
	testing.expect(t, e.rt.click.count.state.phase == .Failed && !transport_running(&e.rt))
}

@(test)
tempo_typing_take :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	defer midi_close(e)
	defer close_keys(&e.rt.keys)
	p := model.Project {
		tempo_milli  = 120000,
		tempo_points = []model.Tempo_Point{{960, 60000, 0}},
	}
	plan := capture_plan(t, &p)
	e.current = &Snapshot{project = &p, plan = &plan}
	e.device, e.typing = true, true
	e.rt.control = CTRL_PLAY
	e.rt.frame = 22500
	if !testing.expect(t, play_typing(e, s.K_Z, 60)) {return}
	e.rt.frame = 48000
	end_typing_note(e, s.K_Z)
	testing.expect(
		t,
		e.take.count == 1 && e.take.notes[0].tick == 900 && e.take.notes[0].duration == 540,
	)
	// Stopped notes run from zero. If a save consumes the first note,
	// rebase the remaining attack and release on the map as a pair.
	take := &e.take
	remember(take, "", 62, 0, 120000, false, 0, .Keys)
	through := take.next_seq
	remember_held(take, s.K_X, "", 64, 0, 120000, false, 500_000_000, source = .Keys)
	release_held_hit(take, s.K_X, 0, 120000, false, 1_000_000_000)
	testing.expect(t, take.notes[1].tick == 960 && take.notes[1].duration == 480)
	take_saved(take, through)
	testing.expect(t, take.notes[1].tick == 0 && take.notes[1].duration == 960)
	// A loop wrap during a hold uses elapsed time from the note's attack.
	remember_held(take, s.K_X, "", 64, 960, 120000, true, 1_000_000_000, source = .Keys)
	release_held_hit(take, s.K_X, 0, 120000, true, 1_500_000_000)
	testing.expect_value(t, take.notes[0].duration, 480)
	p.tempo_points[0].tempo_milli = 130000
	_, _, why := take_batch(take, &p, 3, 1)
	testing.expect_value(t, why, "Tempo changed since this take")
}

@(test)
tempo_midi_take :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	midi_init(e)
	defer midi_close(e)
	e.midi.input.active = true
	defer e.midi.input.active = false
	p := model.Project {
		tempo_milli  = 120000,
		tempo_points = []model.Tempo_Point{{960, 60000, 0}},
	}
	plan := capture_plan(t, &p)
	e.current = &Snapshot{project = &p, plan = &plan}
	rt := &e.rt
	if !testing.expect_value(
		t,
		audio.bind_controller(rt.controller, "", "", RATE, 0, 0, model.SOUND_KEYS),
		"",
	) {return}
	publish(rt, e.current)
	transport_play(rt)
	transport_seek(rt, 23750)
	// Wheel and release are dispatched at +384 and +480 frames.
	midi_sink(rt, 0x503c90, 1000)
	midi_sink(rt, 0x6000e0, 1008)
	midi_sink(rt, 0x003c80, 1010)
	block: [128][2]f32
	for _ in 0 ..< 4 {device_output(rt, block[:])}
	if !testing.expect(t, drain_midi(e) && e.take.count == 1 && e.take.wheel != nil) {return}
	h := e.take.notes[0]
	testing.expect(t, h.tick == 950 && h.duration == 14 && !h.gated)
	testing.expect_value(t, e.take.wheel.events[0].tick, i32(962))
	// A pending attack from the old map cannot start a new take under
	// a plan with the same base tempo and different future timing.
	midi_sink(rt, 0x503d90, 2000)
	device_output(rt, block[:])
	if !testing.expect(t, drain_midi(e) && e.take.count == 2 && e.take.notes[1].gated) {return}
	midi_sink(rt, 0x003d80, 2010)
	midi_sink(rt, 0x503e90, 2010)
	device_output(rt, block[:])
	other := model.Project {
		tempo_milli  = 120000,
		tempo_points = []model.Tempo_Point{{960, 90000, 0}},
	}
	fresh := capture_plan(t, &other)
	e.current = &Snapshot{project = &other, plan = &fresh}
	publish(rt, e.current)
	device_output(rt, block[:])
	testing.expect(t, drain_midi(e) && e.take.count == 2 && e.error)
	testing.expect(t, !e.take.notes[1].gated && e.take.notes[1].duration == 2)
}
