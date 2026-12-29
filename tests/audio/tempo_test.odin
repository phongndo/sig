package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"

// At 240 BPM, each tick of this arrangement lasts 2, 4 or 1 ticks.
// Expand by hand to get a constant-clock oracle, including fractional
// origins at 44.1 kHz. Never sum separately rounded segment lengths.
@(private = "file")
flatten :: proc(tick: int) -> int {
	return 2 * min(17, tick) + 4 * clamp(tick - 17, 0, 76) + max(0, tick - 93)
}

@(test)
tempo_linked_keys :: proc(t: ^testing.T) {
	for rate in ([4]int{8000, 44100, 48000, 192000}) {
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		p := keys_song()
		p.tempo_points = {{tick = 17, tempo_milli = 60000}, {tick = 93, tempo_milli = 240000}}
		p.clips = {{"one", "src", "p", 1, false}, {"two", "src", "p", 69, false}}
		part := &p.patterns[0]
		part.length = 63
		part.notes[0].tick, part.notes[0].duration = 4, 27
		part.expression = {
			{"hold", "sustain", "before", 26, 127},
			{"lift", "sustain", "before", 57, 0},
		}
		points := make([]model.Expression_Event, 22)
		copy(points, part.expression)
		for &e, i in points[2:] {e = {fmt.aprintf("b%d", i), "bend", "attack", 3 * i + 1, (i * 7411) % 16384}}
		part.expression = points
		if !testing.expect(t, model.index_tempos(model.clock(&p))) {return}
		plan, why := audio.compile(&p, "", rate)
		if !testing.expect_value(t, why, "") {return}
		ref := keys_song()
		ref.tempo_milli = 240000
		ref.patterns = make([]model.Pattern, 2)
		ref.clips = slice.clone(p.clips)
		for &c, i in ref.clips {
			start := c.tick
			c.tick, c.pattern = flatten(start), c.id
			dst := &ref.patterns[i]
			dst^ = {
				id         = c.id,
				length     = flatten(start + part.length) - c.tick,
				notes      = slice.clone(part.notes),
				expression = slice.clone(part.expression),
			}
			for &e in dst.expression {e.tick = flatten(start + e.tick) - c.tick}
			for &n in dst.notes {
				n.duration = flatten(start + n.tick + n.duration) - flatten(start + n.tick)
				n.tick = flatten(start + n.tick) - c.tick
			}
		}
		oracle, err := audio.compile(&ref, "", rate)
		if !testing.expect_value(t, err, "") ||
		   !testing.expect_value(t, oracle.frames, plan.frames) {return}
		p.tempo_points[0].elapsed = 0
		p.tempo_points[1].tempo_milli = 0
		invalid, bad := audio.compile(&p, "", rate)
		testing.expect(t, invalid == nil && bad != "" && model.valid_clock(audio.clock(plan)))
		r, problem := audio.region(plan, 16, 94)
		if !testing.expect_value(t, problem, "") {return}
		testing.expect_value(
			t,
			r,
			audio.Region {
				model.frame(flatten(16), 240000, rate),
				model.frame(flatten(94), 240000, rate),
			},
		)
		want, got := make([][2]f32, plan.frames), make([][2]f32, plan.frames)
		varied, regular: audio.Cursor
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			audio.process(oracle, &regular, want, false)
			for at := 0; at < len(got); {
				end := min(at + 1 + (at * 19) % 127, len(got))
				audio.process(plan, &varied, got[at:end], false)
				at = end
			}
		}
		testing.expect(t, slice.equal(got, want))
		for at in ([4]int{r.end - 5, r.start + 1, model.frame(flatten(17), 240000, rate) - 1, model.frame(flatten(93), 240000, rate)}) {
			buf: [97][2]f32
			{
				context.allocator, context.temp_allocator =
					mem.panic_allocator(), mem.panic_allocator()
				audio.seek(plan, &varied, at)
				audio.process_region(plan, &varied, buf[:], r)
			}
			for x, i in buf {
				if !testing.expect_value(
					t,
					x,
					want[r.start + (at + i - r.start) % (r.end - r.start)],
				) {return}
			}
		}
	}
}

@(test)
tempo_long_seek :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := keys_song()
	p.tempo_milli = 20000
	p.patterns[0].length = model.MAX_TICK
	n := &p.patterns[0].notes[0]
	n.tick, n.duration = model.MAX_TICK - 100, 100
	p.patterns[0].expression = {
		{"lo", "bend", "attack", 4, 0},
		{"hi", "bend", "attack", n.tick + 1, 16383},
	}
	oracle, err := audio.compile(&p, "", 192000)
	if !testing.expect_value(t, err, "") {return}
	p.tempo_points = {{tick = 1, tempo_milli = 20000}}
	testing.expect(t, model.index_tempos(model.clock(&p)))
	plan, why := audio.compile(&p, "", 192000)
	if !testing.expect_value(t, why, "") {return}
	expected, got: [2304][2]f32
	c: audio.Cursor
	start := n.tick * 600
	audio.seek(oracle, &c, start)
	audio.process(oracle, &c, expected[:], false)
	audio.seek(plan, &c, start)
	audio.process(plan, &c, got[:], false)
	testing.expect(t, expected == got && expected != {})
	for sample in ([4]int{start, start + 13, plan.frames, plan.frames + 1024}) {
		testing.expect_value(t, audio.retime_frame(plan, oracle, sample), sample)
	}
}

@(test)
tempo_handoff_inside_tick :: proc(t: ^testing.T) {
	old := audio.Plan {
		rate        = 48000,
		tempo_milli = 120000,
	}
	next := audio.Plan {
		rate        = 48000,
		tempo_milli = 120000,
	}
	old.tempo_points = {{tick = 960, tempo_milli = 20000}}
	next.tempo_points = {{tick = 960, tempo_milli = 400000}}
	testing.expect(t, model.index_tempos(audio.clock(&old)))
	testing.expect(t, model.index_tempos(audio.clock(&next)))
	// One frame before a one-bar loop ends, shortening the tick from 150
	// frames to 7 must not round the playhead up and wrap it to song zero.
	testing.expect_value(t, audio.retime_frame(&old, &next, 455999), 45599)
	testing.expect_value(t, audio.retime_frame(&old, &next, 456000), 45600)
	// At 8 kHz the destination tick is just one sample wide.
	next.rate = 8000
	testing.expect_value(t, audio.retime_frame(&old, &next, 455999), 7599)
	testing.expect_value(t, audio.retime_frame(&old, &next, 456000), 7600)
	// A constant tempo project must not wrap on its last frame either.
	old.tempo_points, next.tempo_points = nil, nil
	old.tempo_milli, next.tempo_milli, next.rate = 20000, 400000, 48000
	testing.expect_value(t, audio.retime_frame(&old, &next, 575999), 28799)
	testing.expect_value(t, audio.retime_frame(&old, &next, 576000), 28800)
	// No sub-tick adjustment may skip the note at the start of the next tick.
	for rate in ([3]int{8000, 44100, 192000}) {
		old.rate, next.rate = rate, rate
		for tick in 1 ..= 4096 {
			f := model.frame(tick, old.tempo_milli, rate)
			to := model.frame(tick, next.tempo_milli, rate)
			if !testing.expect(
				t,
				audio.retime_frame(&old, &next, f - 1) == to - 1 &&
				audio.retime_frame(&old, &next, f) == to,
			) {return}
		}
	}
}

@(test)
tempo_automation_and_handoff :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := automation_song(t, 48000)
	defer os.remove_all(root)
	p.tempo_milli = 120000
	old, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	// Change tempo inside both linear segments at tick 4, and on an
	// existing pan endpoint at tick 9. Interpolate by elapsed frames.
	p.tempo_points = {{tick = 4, tempo_milli = 60000}, {tick = 9, tempo_milli = 120000}}
	testing.expect(t, model.index_tempos(model.clock(&p)))
	plan, why := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, plan.length, 725)
	tap, issue := audio.open_track_stream(&p, root, "source", 48000, true)
	if !testing.expect_value(t, issue, "") {return}
	p.tempo_points[0].tick = 0
	testing.expect(t, model.valid_clock(audio.clock(tap.plan)))
	for pair in ([6][2]int{{99, 99}, {100, 100}, {106, 112}, {200, 300}, {225, 350}, {301, 426}}) {
		testing.expect_value(t, audio.retime_frame(old, plan, pair[0]), pair[1])
		testing.expect_value(t, audio.retime_frame(plan, old, pair[1]), pair[0])
		testing.expect_value(t, audio.retime_frame(plan, tap.plan, pair[1]), pair[1])
	}
	c: audio.Cursor
	buf: [501][2]f32
	audio.process(plan, &c, buf[:], false)
	for x, i in buf[75:350] {
		db := min(0.0, -12.0 + 12 * f64(i + 25) / 150)
		pan := -1.0 + 2 * f64(i) / 275
		want := [2]f32{0.25, 0.125} * audio.balance(db, pan)
		if !testing.expect(t, rack_close(x, want, 1e-7)) {return}
	}
}

@(test)
tempo_recording_free_runs :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	data := make([][2]f32, 3200)
	for &s, i in data {s = {f32(i % 17) / 24, -f32(i % 7) / 13}}
	p, root := project(t, rack_make_wav_stereo16(44100, data))
	defer os.remove_all(root)
	p.clips[0].tick = 4
	p.tempo_points = {{tick = 2, tempo_milli = 60000}, {tick = 5, tempo_milli = 240000}}
	testing.expect(t, model.index_tempos(model.clock(&p)))
	p.patterns[0].length = model.recording_ticks(4, len(data), model.clock(&p), 44100)
	recording, ok := model.initial_audio_clip(
		p.clips[0],
		p.patterns[0],
		model.clock(&p),
		44100,
		len(data),
	)
	if !testing.expect(t, ok) {return}
	recording.fade_in, recording.fade_out = 500, 400
	p.audio_clips = {recording}
	whole, why := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, why, "") {return}
	p.audio_clips = {recording, recording}
	cut := model.source_at_tick(recording, model.clock(&p), 20)
	p.audio_clips[0].end_frame = cut
	p.audio_clips[1].start_frame, p.audio_clips[1].id = cut, "d"
	p.clips = {p.clips[0], {"d", "source", "pattern", 20, false}}
	split, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	// 2 ticks at 25 and 2 ticks at 50 -> 150 frames. Tempo changes
	// again 50 frames into the recording without stretching it.
	p.tempo_points = nil
	p.clips = {{"c", "source", "pattern", 6, false}}
	recording.origin_tick = 6
	p.audio_clips = {recording}
	plain, issue := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, issue, "") {return}
	want: [3840][2]f32
	c: audio.Cursor
	audio.process(plain, &c, want[:], false)
	testing.expect(t, want[149] == {} && want[151] != {})
	for plan in ([2]^audio.Plan{whole, split}) {
		got: [3840][2]f32
		audio.seek(plan, &c, 0)
		audio.process(plan, &c, got[:], false)
		testing.expect(t, got == want)
	}
}

@(test)
tempo_dense_compile :: proc(t: ^testing.T) {
	if !#config(SIG_KEYS_BENCH, false) {return}
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := keys_song()
	part := &p.patterns[0]
	part.length = model.MAX_EXPRESSION_EVENTS + 1
	part.notes[0].duration = part.length
	part.expression = make([]model.Expression_Event, model.MAX_EXPRESSION_EVENTS)
	for &e, i in part.expression {e = {fmt.aprintf("b%d", i), "bend", "attack", i + 1, (i * 123) % 16384}}
	p.clips = make([]model.Clip, model.MAX_CLIPS)
	for &c, i in p.clips {c = {fmt.aprintf("c%d", i), "src", "p", i * part.length, false}}
	p.tempo_points = make([]model.Tempo_Point, model.MAX_TEMPO_POINTS)
	for &x, i in p.tempo_points {
		x = {
			tick        = i * 2011 + 1,
			tempo_milli = 66666 + (i * 7411) % 240000,
		}
	}
	testing.expect(t, model.index_tempos(model.clock(&p)))
	if !testing.expect_value(t, model.validate(&p), "") {return}
	start := time.tick_now()
	plan, why := audio.compile(&p, "", 44100)
	elapsed := time.tick_since(start)
	if !testing.expect(t, why == "" && plan.voices == 1) {return}
	fmt.printfln("Keys bend compile 4096 points x 2048 clips with 4096 tempos: %v", elapsed)
}

@(test)
tempo_retrospective_capture :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := keys_song()
	p.tempo_points = {{tick = 3, tempo_milli = 60000}, {tick = 9, tempo_milli = 150000}}
	if !testing.expect(t, model.index_tempos(model.clock(&p))) {return}
	plan, err := audio.compile(&p, "", 48000)
	if !testing.expect_value(t, err, "") {return}
	id := audio.tempo_id(model.clock(&p))
	testing.expect(t, id != 0 && plan.tempo_id == id)
	c := new(audio.Controller)
	defer audio.destroy_controller(c)
	if !testing.expect_value(
		t,
		audio.bind_controller(c, "", "k", 48000, 0, 0, model.SOUND_KEYS),
		"",
	) {return}
	// Start at frame 27. Cross the change at +48 and wrap a 96-frame
	// loop at +94. The performance clock itself advances monotonically.
	buf: [128][2]f32
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		audio.controller_push_at(c, 0x7f3c90, 0, 100)
		audio.controller_push_at(c, wheel_message(0, 16383), 0, 101)
		audio.controller_push_at(c, 0x003c80, 0, 102)
		audio.controller_mix(c, buf[:], 27, true, p.tempo_milli, {25, 121}, plan.length, plan)
	}
	p.tempo_points[0].tick = 4
	testing.expect(t, audio.tempo_id(model.clock(&p)) != id)
	for expected, i in ([3][2]int{{27, 1}, {75, 3}, {27, 1}}) {
		ev, ok := audio.next_performance(c)
		if !testing.expect(t, ok && ev.mapped && ev.tempo_id == id && ev.playing) {return}
		testing.expect_value(t, ev.frame, expected[0])
		testing.expect_value(t, ev.tick, expected[1])
		testing.expect_value(t, ev.clock, 48 * i)
	}
	audio.controller_push(c, 0x7f3c90)
	audio.controller_mix(c, buf[:], 0, false, 120000)
	plain, ok := audio.next_performance(c)
	testing.expect(t, ok && !plain.mapped && plain.tempo_id == 0)
}

@(test)
tempo_loop_render_stems :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	data := make([][2]f32, 256)
	for &x in data {x = {0.25, -0.25}}
	p, root := project(t, rack_make_wav_stereo16(48000, data))
	defer os.remove_all(root)
	p.samples[0].loop_start, p.samples[0].loop_end = 32, 224
	p.tempo_points = {{tick = 4, tempo_milli = 60000}, {tick = 16, tempo_milli = 150000}}
	testing.expect(t, model.index_tempos(model.clock(&p)))
	p.patterns[0].notes[0].tick, p.patterns[0].notes[0].duration = 3, 13
	// 3..16 occupies [75,700). Export [100,800) so a seek must
	// restore the gate and preserve the release and trailing silence.
	render := fmt.aprintf("%s/range.wav", root)
	stats, issue := audio.render(&p, root, render, 48000, start_tick = 4, end_tick = 21)
	if !testing.expect_value(t, issue, "") {return}
	testing.expect_value(t, stats.frames, 700)
	stems := fmt.aprintf("%s/stems", root)
	report, problem := audio.stems(&p, root, stems, 48000, 4, 21)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect_value(t, report.frames, 700)
	want, io := os.read_entire_file(render, context.allocator)
	got, err := os.read_entire_file(fmt.aprintf("%s/source.wav", stems), context.allocator)
	if !testing.expect(t, io == nil && err == nil && len(want) == 2844) {return}
	testing.expect(t, slice.equal(want, got))
	testing.expect(t, want[44 + 4 * 400 + 1] != 0)
	for b in want[44 + 4 * 600:] {if !testing.expect_value(t, b, u8(0)) {return}}
	tap, why := audio.open_preinsert_stream(&p, root, "source", 48000, true)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, tap.frames, 700)
	testing.expect_value(t, tap.plan.tempo_id, audio.tempo_id(model.clock(&p)))
}

@(test)
tempo_keys_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_KEYS_BENCH, false) {return}
	for rate in ([3]int{48000, 192000, 8000}) {
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		p := keys_song(64)
		p.tracks[0].gain_db = -24
		part := &p.patterns[0]
		for &n, i in part.notes {n.key, n.velocity = 32 + i, 64 + i}
		part.expression = make([]model.Expression_Event, part.length)
		milli := 400000 if rate == 8000 else 120000
		p.tempo_milli = milli
		p.tempo_points = make([]model.Tempo_Point, part.length)
		for &e, i in part.expression {
			e = {fmt.aprintf("b%d", i), "bend", "before", i, (i * 7411) % 16384}
			p.tempo_points[i] = {
				tick        = i + 1,
				tempo_milli = milli - 100 * (i % 2),
			}
		}
		if !testing.expect(t, model.index_tempos(model.clock(&p))) {return}
		benchmark_keys(t, &p, rate, "mapped")
	}
}
