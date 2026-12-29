package main

import "../../src/audio"
import "../../src/model"
import "core:mem"
import "core:os"
import "core:testing"
import ma "vendor:miniaudio"
import s "vendor:sdl3"

@(test)
meter_click_wrap :: proc(t: ^testing.T) {
	p := model.Project {
		tempo_milli  = 120000,
		tempo_points = {{960, 60000, 0}},
		meter_points = {{480, 3, 8, 0}, {961, 5, 16, 0}},
	}
	plan := capture_plan(t, &p)
	rt := new(Playback)
	defer free(rt)
	publish(rt, &Snapshot{plan = &plan})
	click_set(rt, true, 0)
	transport_play(rt)
	out := make([][2]f32, 85010)
	defer delete(out)
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		for at := 0; at < len(out); at += 97 {
			device_output(rt, out[at:min(len(out), at + 97)])
		}
	}
	// The old eighth at tick 960 lasts just 50 frames. At tick 961
	// a new bar starts immediately, with sixteenths every 12000 frames.
	ref := make([][2]f32, len(out))
	defer delete(ref)
	for at in ([?]int{0, 12000, 24050, 36050, 48050, 60050, 72050, 84050}) {
		weak := at > 24050 && at < 84050
		click_span(ref[at:min(at + 960, len(ref))], 24000 if weak else 0, 120000, RATE, 1)
	}
	testing.expect(t, out[24000].x > 0 && out[24049].x == 0)
	for x, i in out {
		if i >= 24000 && i < 24050 {continue}
		if x != ref[i] {testing.expectf(t, false, "pulse differs at %d", i); return}
	}
	// Seek into that shortened beat. Wrap both inside the callback
	// and between callbacks and compare against the uninterrupted pass.
	rt.loop_ticks = u64(960) << 32 | 962
	transport_seek(rt, 24017)
	loop: [410][2]f32
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		device_output(rt, loop[:33])
		device_output(rt, loop[33:])
	}
	for x, i in loop {
		if !testing.expect_value(t, x, out[24000 + (17 + i) % 100]) {return}
	}
}

@(test)
meter_pickup :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	defer record_close(e)
	p := model.Project {
		tempo_milli  = 120000,
		tempo_points = {{5280, 60000, 0}},
		meter_points = {{3840, 3, 8, 0}, {5280, 5, 4, 0}},
	}
	if !testing.expect(
		t,
		model.index_meters(model.meter_map(&p)) && model.index_tempos(model.clock(&p)),
	) {return}
	e.current = &Snapshot{project = &p}
	e.device = true
	click_set(&e.rt, true, 0)
	// Tick 7200 + 18/50 in 5/4. The offset of 1920 ticks does not fit
	// in 3/8, so use its final eighth at tick 4800 + 9/25.
	transport_seek(&e.rt, 228018)
	e.settings.current.recording_count_in_bars = 1
	one, why := record_prepare(e)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, one.lead.waiting.left, u64(108009))
	count_cancel(one.lead)
	count_reset(&e.rt)
	// Two bars earlier the original offset fits in 4/4. Preserve it.
	e.settings.current.recording_count_in_bars = 2
	clock, err := record_prepare(e)
	if !testing.expect_value(t, err, "") {return}
	lead :: 180009
	testing.expect_value(t, clock.lead.waiting.left, u64(lead))
	testing.expect_value(t, e.rt.click.count.second, 72000)
	p.meter_points[0].numerator = 1
	p.meter_points[1].denominator = 8
	j := new(Capture_Job)
	defer free(j)
	j.clock = clock
	d := ma.device {
		pUserData = j,
	}
	d.capture.channels = 1
	input: [353]i16
	for &x in input {x = 777}
	out := make([][2]f32, lead + 250)
	defer delete(out)
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		for at := 0; at < lead + 21; at += len(input) {
			capture_data(&d, nil, &input[0], u32(min(lead + 21 - at, len(input))))
		}
		for at := 0; at < len(out); at += 257 {
			device_output(&e.rt, out[at:min(len(out), at + 257)])
		}
	}
	testing.expect(
		t,
		j.start_frame == 228018 && j.skipped == lead && j.produced == 21 && j.pcm[0] == 777,
	)
	ref := make([][2]f32, len(out))
	defer delete(ref)
	for at in ([?]int{48000, 72000, 96000, 108000, 120000, 132000, 180000, 228000}) {
		offset := at - 48009
		lo, hi := max(offset, 0), min(offset + 960, len(ref))
		source := 0 if at == 96000 || at == 132000 else 24000
		click_span(ref[lo:hi], source + lo - offset, 120000, RATE, 1)
	}
	for v, i in out {
		if v != ref[i] {testing.expectf(t, false, "mixed count differs at %d", i); return}
	}
}

@(test)
meter_count_before_zero :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	defer record_close(e)
	p := model.Project {
		tempo_milli  = 120000,
		meter_points = {{1, 7, 8, 0}},
	}
	plan := capture_plan(t, &p)
	e.current = &Snapshot{project = &p, plan = &plan}
	e.settings.current.recording_count_in_bars = 2
	e.device = true
	transport_seek(&e.rt, 25)
	clock, why := record_prepare(e)
	if !testing.expect_value(t, why, "") {return}
	// One 4/4 bar before zero, then the one-tick pickup.
	testing.expect_value(t, clock.lead.waiting.left, u64(96025))
	testing.expect_value(t, e.rt.click.count.pickup, -96000)
	testing.expect_value(t, e.rt.click.count.second, 96000)
	// The backing plan changes before the first output callback.
	p.meter_points = []model.Meter_Point{{1, 5, 8, 0}}
	stale := capture_plan(t, &p)
	publish(&e.rt, &Snapshot{plan = &stale})
	click_arm(clock.anchor, clock.before, clock.lead.frame, clock.tempo, clock.meter)
	testing.expect(t, count_activate(clock.lead))
	out: [128][2]f32
	device_output(&e.rt, out[:])
	testing.expect(t, e.rt.click.count.state.phase == .Failed && !transport_running(&e.rt))
}

// Recording preserves absolute ticks. Choose actual bars at Keep, even
// when the grid was edited after the physical and typing notes arrived.
@(test)
meter_keep_take :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-meter-take-*", context.allocator)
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
	remember(&e.take, "", 40, 959, tempo, true, 0, .Keys)
	e.midi.input.active = true
	block: [128][2]f32
	messages := [?]u32{0x703c90, 0x6000e0, 0x003c80}
	for tick, i in ([?]int{2390, 2400, 2480}) {
		midi_sink(&e.rt, messages[i])
		audio.controller_mix(c, block[:], model.frame(tick, tempo, RATE), true, tempo)
		drain_midi(e)
	}
	e.midi.input.active = false
	remember_held(&e.take, s.K_X, "", 65, 2490, tempo, true, 1, source = .Keys)
	release_held_hit(&e.take, s.K_X, 3500, tempo, true, 2)
	if !testing.expect_value(t, e.take.count, 3) {return}
	if !testing.expect(
		t,
		edit(
			e,
			`{"op":"meter.set","tick":960,"numerator":3,"denominator":8},` +
			`{"op":"meter.set","tick":2400,"numerator":5,"denominator":16},` +
			`{"op":"meter.set","tick":3333,"numerator":7,"denominator":8}`,
		),
	) {return}
	// Keep two bars. Exclude the attack at 959 and cap the typing
	// gate at the short 5/16 bar's exclusive end at 3333.
	e.take_size = 1
	keep_take(e)
	p := e.current.project
	if !testing.expect(
		t,
		!e.error && len(p.patterns) == 2 && len(p.clips) == 2 && e.take.count == 0,
	) {return}
	for clip in p.clips {testing.expect_value(t, clip.tick, 960)}
	for pat in p.patterns {
		if !testing.expect(t, pat.length == 2373 && len(pat.notes) == 1) {return}
		n := pat.notes[0]
		if n.key == 60 {
			testing.expect(t, n.tick == 1430 && n.duration == 90)
			if !testing.expect_value(t, len(pat.expression), 1) {return}
			testing.expect(t, pat.expression[0].tick == 1440 && pat.expression[0].value == 12288)
		} else {
			testing.expect(
				t,
				n.key == 65 && n.tick == 1530 && n.duration == 843 && len(pat.expression) == 0,
			)
		}
	}
	dispatch(e, {op = .Undo})
	testing.expect(
		t,
		len(e.current.project.clips) == 0 && len(e.current.project.meter_points) == 3,
	)
	dispatch(e, {op = .Redo})
	testing.expect_value(t, len(e.current.project.clips), 2)
}
