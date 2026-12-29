package audio_tests

import "../../src/audio"
import "../../src/midi"
import "../../src/model"
import le "core:encoding/endian"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"

@(private = "file")
pedal_project :: proc(t: ^testing.T, looped: bool) -> (model.Project, string) {
	// A short asymmetric stereo wave with a real intro and sustain region.
	data := make([]byte, 44 + 4 * 96)
	header := audio.header(48000, 2, 96)
	copy(data, header[:])
	for i in 0 ..< 96 {
		le.unchecked_put_u16le(data[44 + 4 * i:], u16(1000 + 80 * i))
		le.unchecked_put_u16le(data[46 + 4 * i:], u16(12000 - 100 * i))
	}
	p, root := project(t, data)
	p.tempo_milli = 117543
	p.tracks[0].name = "Source"
	p.samples[0].name = "Voice"
	if looped {
		p.samples[0].loop_start, p.samples[0].loop_end = 16, 80
	} else {
		p.samples[0].kind = model.SOUND_KEYS
	}
	// Reversed placement order and a fractional frame origin.
	p.clips = slice.clone(
		[]model.Clip {
			{"later", "source", "pattern", 341, false},
			{"first", "source", "pattern", 17, false},
		},
	)
	p.patterns[0].name = "Phrase"
	p.patterns[0].length = 324
	return p, root
}

@(private = "file")
pedal_fixture :: proc(t: ^testing.T, expression: bool) -> model.Pattern {
	// 960 PPQ. Overlapping held keys and a restrike, then pedal-down
	// before one release and after another. EOT ends the final hold.
	body ::
		"\x00\xb0\x40\x40\x00\x90\x3c\x58\x01\x90\x3c\x51" +
		"\x1f\x80\x3c\x00\x03\x80\x3c\x00\x2b\x90\x3c\x7f" +
		"\x1e\x80\x3c\x00\x00\xb0\x40\x3f\x0c\x90\x40\x68" +
		"\x28\xb0\x40\x7f\x00\x80\x40\x00\x34\xb0\x40\x00" +
		"\x00\x90\x41\x6a\x20\x80\x41\x00\x00\xb0\x40\x7f" +
		"\x20\x90\x43\x61\x10\x80\x43\x00\x20\xff\x2f\x00"
	#assert(len(body) == 72)
	smf :: "MThd\x00\x00\x00\x06\x00\x00\x00\x01\x03\xc0MTrk\x00\x00\x00\x48" + body
	song, why := midi.decode(transmute([]byte)string(smf), expression)
	if !testing.expect_value(t, why, "") ||
	   !testing.expect_value(t, song.end_tick, 324) {return {}}
	lane := song.tracks[0]
	pat := model.Pattern {
		id         = "pattern",
		name       = "Phrase",
		length     = song.end_tick,
		expression = lane.expression,
		notes      = make([]model.Note, len(lane.notes)),
	}
	for n, i in lane.notes {
		pat.notes[i] = {fmt.aprintf("n%d", i), "pulse", n.tick, n.key, n.velocity, n.duration, ""}
	}
	return pat
}

@(test)
pedal_import_and_pcm :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	baked := pedal_fixture(t, false)
	raw := pedal_fixture(t, true)
	if !testing.expect(t, len(raw.notes) == 6 && len(baked.notes) == 6) {return}
	for end, i in ([6]int{78, 78, 108, 212, 244, 324}) {
		testing.expect_value(t, baked.notes[i].tick + baked.notes[i].duration, end)
	}
	original := slice.clone(raw.notes)
	for looped in ([2]bool{false, true}) {
		p, root := pedal_project(t, looped)
		defer os.remove_all(root)
		for rate in ([4]int{8000, 44100, 48000, 192000}) {
			p.patterns[0] = baked
			reference, why := audio.compile(&p, root, rate)
			if !testing.expect_value(t, why, "") {return}
			p.patterns[0] = raw
			if !testing.expect_value(t, model.validate(&p), "") {return}
			plan, err := audio.compile(&p, root, rate)
			if !testing.expect_value(t, err, "") {return}
			testing.expect(
				t,
				slice.equal(raw.notes, original) &&
				plan.voices == 2 &&
				plan.frames == reference.frames,
			)
			expected, actual := make([][2]f32, plan.frames), make([][2]f32, plan.frames)
			size := [?]int{1, 17, 31, 128, 257, 1009}
			probe: [211][2]f32
			window, issue := audio.region(plan, 17 + 174, 17 + 184)
			if !testing.expect_value(t, issue, "") {return}
			loop := make([][2]f32, 3 * (window.end - window.start))
			start := model.frame(341 + 174, p.tempo_milli, rate)
			{
				context.allocator, context.temp_allocator =
					mem.panic_allocator(), mem.panic_allocator()
				ref, cur: audio.Cursor
				audio.process(reference, &ref, expected, false)
				for i, n := 0, 0; i < len(actual); n += 1 {
					end := min(len(actual), i + size[n % len(size)])
					audio.process(plan, &cur, actual[i:end], false)
					i = end
				}
				audio.seek(plan, &cur, start)
				audio.process(plan, &cur, probe[:], false)
				audio.seek(plan, &cur, window.start)
				audio.process_region(plan, &cur, loop, window)
			}
			testing.expectf(
				t,
				slice.equal(actual, expected),
				"PCM mismatch, looped %v at %d Hz",
				looped,
				rate,
			)
			testing.expect(
				t,
				actual[start] != {} && slice.equal(probe[:], expected[start:start + len(probe)]),
			)
			for i in 0 ..< 3 {
				n := window.end - window.start
				testing.expect(
					t,
					slice.equal(loop[i * n:(i + 1) * n], expected[window.start:window.end]),
				)
			}
		}
	}
}

@(test)
pedal_pattern_scope :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := pedal_project(t, true)
	defer os.remove_all(root)
	p.clips = p.clips[:1]
	p.samples = []model.Sample {
		p.samples[0],
		{id = "keys", name = "Keys", kind = model.SOUND_KEYS},
		{id = "silent", name = "MIDI", kind = model.SOUND_MIDI},
	}
	pat := &p.patterns[0]
	pat.length = 510
	// A default Keys gate releases at 240. The same pitch on another
	// sound must not steal the sustained tail. Linked MIDI is silent.
	pat.notes = []model.Note {
		{"next", "keys", 420, 60, 90, 37, ""},
		{"sample", "pulse", 270, 60, 90, 40, ""},
		{"silent", "silent", 250, 60, 80, 51, ""},
		{"first", "keys", 0, 60, 90, 0, ""},
	}
	pat.expression = []model.Expression_Event {
		{"repress", "sustain", "after", 400, 127},
		{"off", "sustain", "attack", 400, 0},
		{"start", "sustain", "before", 240, 64},
		{"repeat", "sustain", "attack", 286, 127},
		{"wheel", "bend", "before", 27, 1024},
		{"pressure", "pressure", "after", 410, 112},
		{"mod", "mod", "before", 490, 65},
	}
	rate := 44100
	plan, why := audio.compile(&p, root, rate)
	if !testing.expect_value(t, why, "") || !testing.expect_value(t, plan.voices, 2) {return}
	at := p.clips[0].tick
	end := model.frame(at + 400, p.tempo_milli, rate)
	testing.expect_value(t, plan.lanes[0][0].end, end)
	testing.expect_value(t, plan.lanes[1][0].end, end)
	testing.expect_value(
		t,
		plan.lanes[0][1].end,
		model.frame(at + pat.length, p.tempo_milli, rate),
	)
	testing.expect_value(t, pat.notes[3].duration, 0)
	// Neither a one-shot sampler nor a positive gate on an unlooped
	// WAV is lengthened. Use a one-tick gate shorter than the WAV.
	pat.notes = pat.notes[1:2]
	pat.notes[0].duration = 0
	for looped in ([2]bool{true, false}) {
		if !looped {
			p.samples[0].loop_start, p.samples[0].loop_end = 0, 0
			pat.notes[0].duration = 1
		}
		controls := pat.expression
		with, err := audio.compile(&p, root, rate)
		if !testing.expect_value(t, err, "") {return}
		pat.expression = nil
		without, plain := audio.compile(&p, root, rate)
		if !testing.expect_value(t, plain, "") {return}
		pat.expression = controls
		testing.expect_value(t, with.lanes[0][0].end, without.lanes[0][0].end)
		testing.expect(t, with.lanes[0][0].end < end)
	}
}

@(test)
pedal_clip_reset :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := pedal_project(t, false)
	defer os.remove_all(root)
	pat := &p.patterns[0]
	pat.length = 100
	p.clips[0].tick, p.clips[1].tick = 100, 0
	pat.notes = []model.Note {
		{"first", "pulse", 0, 60, 90, 10, ""},
		{"middle", "pulse", 18, 62, 90, 10, ""},
		{"last", "pulse", 80, 60, 90, 10, ""},
	}
	// Pedal pressed just after the first release, lifted mid-pattern,
	// then left down at the seam. Each linked clip starts unpedaled.
	pat.expression = []model.Expression_Event {
		{"late", "sustain", "attack", 10, 64},
		{"off", "sustain", "after", 64, 63},
		{"on", "sustain", "before", 70, 127},
	}
	plan, why := audio.compile(&p, root, 48000)
	if !testing.expect(t, why == "" && plan.voices == 1 && len(plan.lanes[0]) == 6) {return}
	for end, i in ([6]int{10, 64, 100, 110, 164, 200}) {
		testing.expect_value(t, plan.lanes[0][i].end, model.frame(end, p.tempo_milli, 48000))
	}
}

@(test)
pedal_voice_limit_and_validation :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := pedal_project(t, false)
	defer os.remove_all(root)
	p.clips = p.clips[:1]
	p.samples = []model.Sample {
		p.samples[0],
		{id = "next", name = "Second", kind = model.SOUND_KEYS},
	}
	pat := &p.patterns[0]
	pat.notes = make([]model.Note, audio.MAX_VOICES + 1)
	for &n, i in pat.notes {
		n = {fmt.aprintf("v%d", i), "pulse", i, i % 128, 50, 1, ""}
	}
	pat.notes[audio.MAX_VOICES].sample = "next"
	pat.expression = []model.Expression_Event {
		{"on", "sustain", "before", 0, 127},
		{"up", "sustain", "before", 0, 0},
	}
	// Last value at this tick wins. Swap the two rows, and 129 distinct
	// held keys are rejected by the ordinary compile-time polyphony guard.
	dry, why := audio.compile(&p, root, 48000)
	if !testing.expect(t, why == "" && dry.voices == 1) {return}
	pat.expression[0], pat.expression[1] = pat.expression[1], pat.expression[0]
	over, issue := audio.compile(&p, root, 48000)
	testing.expect(t, over == nil && issue != "")
	pat.notes[audio.MAX_VOICES].sample = "pulse"
	fit, err := audio.compile(&p, root, 48000)
	testing.expect(t, err == "" && fit.voices == audio.MAX_VOICES)
	invalid := [?]model.Expression_Event {
		{"a", "sustain", "unknown", 0, 64},
		{"a", "sustain", "before", 0, 128},
		{"a", "sustain", "after", pat.length + 1, 64},
	}
	for bad in invalid {
		pat.expression[1] = bad
		_, issue = audio.compile(&p, root, 48000)
		testing.expect(t, issue != "")
	}
	pat.expression = make([]model.Expression_Event, model.MAX_EXPRESSION_EVENTS + 1)
	_, issue = audio.compile(&p, root, 48000)
	testing.expect(t, issue != "")
}

// Exercise both extremes at the same output event count. Paired trials
// alternate the compile order. Benchmark time is diagnostic only.
@(test)
pedal_compile_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_KEYS_BENCH, false) {return}
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := model.Project {
		name        = "Held",
		tempo_milli = 120000,
		tracks      = {{id = "t", name = "Keys"}},
		samples     = {{id = "k", name = "Keys", kind = model.SOUND_KEYS}},
		patterns    = {{id = "p", name = "Part", length = 16384}},
	}
	pat := &p.patterns[0]
	events := make([]model.Expression_Event, model.MAX_EXPRESSION_EVENTS)
	for &e, i in events {
		e = {
			fmt.aprintf("e%d", i),
			"sustain",
			"before",
			8 * (i / 2) + 6 * (i % 2),
			127 if i % 2 == 0 else 0,
		}
	}
	for copies in ([2]int{1, model.MAX_CLIPS}) {
		p.clips = make([]model.Clip, copies)
		for &c, i in p.clips {c = {fmt.aprintf("c%d", i), "t", "p", i * pat.length, false}}
		pat.notes = make([]model.Note, model.MAX_NOTES / copies)
		for &n, i in pat.notes {n = {fmt.aprintf("n%d", i), "k", 8 * (i / 16), 48 + i % 16, 60, 2, ""}}
		N :: 21
		times: [2][N]i64
		for trial in -3 ..< N {
			for j in 0 ..< 2 {
				index := (j + trial + 3) % 2
				pat.expression = events if index == 1 else nil
				for &n in pat.notes {n.duration = 2 if index == 1 else 6}
				arena: vm.Arena
				defer vm.arena_destroy(&arena)
				context.allocator = vm.arena_allocator(&arena)
				start := time.tick_now()
				plan, why := audio.compile(&p, "", 48000)
				elapsed := time.tick_since(start)
				if !testing.expect(
					t,
					why == "" && plan.voices == 16 && plan.lanes[0][0].end == 150,
				) {return}
				if trial >= 0 {times[index][trial] = i64(elapsed)}
			}
		}
		for &series, i in times {
			slice.sort(series[:])
			fmt.printfln(
				"compile %d notes x %d clips, %s: ns p50/p95 %d/%d",
				len(pat.notes),
				copies,
				"pedal" if i == 1 else "baked",
				series[N / 2],
				series[N * 95 / 100],
			)
		}
	}
}
