package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"

@(private)
keys_song :: proc(count := 1) -> model.Project {
	p := model.Project {
		name        = "Keys",
		tempo_milli = 120000,
		tracks      = make([]model.Track, 1),
		samples     = make([]model.Sample, 2),
		patterns    = make([]model.Pattern, 1),
		clips       = make([]model.Clip, 1),
	}
	p.tracks[0] = {
		id   = "src",
		name = "Main",
	}
	p.samples[0] = {
		id   = "k",
		name = "Keyboard",
		kind = model.SOUND_KEYS,
	}
	p.samples[1] = {
		id   = "m",
		name = "MIDI",
		kind = model.SOUND_MIDI,
	}
	p.clips[0] = {
		id      = "clip",
		track   = "src",
		pattern = "p",
	}
	length := 2 * model.PPQ
	p.patterns[0] = {
		id     = "p",
		name   = "Part",
		length = length,
		notes  = make([]model.Note, count),
	}
	for &n, i in p.patterns[0].notes {
		n = {
			id       = fmt.aprintf("n%d", i),
			sample   = "k",
			key      = 69,
			velocity = 127,
			duration = length,
		}
	}
	return p
}

@(test)
keys_live_and_offline :: proc(t: ^testing.T) {
	for rate in ([6]int{8000, 11025, 44100, 48000, 96000, 192000}) {
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		p := keys_song()
		if !testing.expect_value(t, model.validate(&p), "") {return}
		cache: audio.Asset_Cache
		lease := audio.Asset_Lease {
			cache = &cache,
		}
		defer audio.release_assets(&lease)
		plan, why := audio.compile(&p, "", rate, lease = &lease)
		if !testing.expect_value(t, why, "") {return}
		if !testing.expect(
			t,
			plan.frames == rate && plan.length == rate && plan.voices == 1,
		) {return}
		_, wav := audio.plan_waveform(plan, "k")
		testing.expect(
			t,
			!wav && lease.count == 0 && cache.bytes == 0 && !audio.full_recording(plan),
		)
		preview, err := audio.audition("", "k", 69, rate, kind = model.SOUND_KEYS)
		if !testing.expect_value(t, err, "") {return}
		keys, problem := audio.prepare_keyboard("", "k", rate, kind = model.SOUND_KEYS)
		if !testing.expect_value(t, problem, "") {return}
		full, parts, tap, held :=
			make([][2]f32, rate), make([][2]f32, rate), make([][2]f32, rate), make([][2]f32, rate)
		levels := new(audio.Levels)
		cursor, solo: audio.Cursor
		sizes := [?]int{1, 3, 63, 64, 129, 257, 1025}
		gate := rate - rate * 5 / 1000
		stopped := false
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			audio.process(plan, &cursor, full, false)
			short := audio.trigger(keys, 69, 1)
			long := audio.trigger(keys, 69, 1, true)
			for i, j := 0, 0; i < rate; j += 1 {
				end := min(i + sizes[j % len(sizes)], rate)
				audio.process_metered(preview, &solo, parts[i:end], false, levels)
				audio.play_voice(&short, tap[i:end])
				i = end
			}
			audio.play_voice(&long, held[:gate])
			audio.release_voice(&long)
			stopped = !audio.play_voice(&long, held[gate:])
		}
		testing.expect(
			t,
			stopped &&
			slice.equal(full, parts) &&
			slice.equal(tap, held) &&
			slice.equal(full, tap),
		)
		peak: f32
		for s in full {peak = max(peak, abs(s.x), abs(s.y))}
		testing.expect(
			t,
			peak > 0.05 && peak < 0.12 && full[0] == {} && abs(full[rate - 1].x) < 0.001,
		)
		for at in ([5]int{1, 73, rate / 3, gate - 1, rate - 71}) {
			audio.seek(plan, &cursor, at)
			count := min(71, rate - at)
			audio.process(plan, &cursor, parts[:count], false)
			testing.expect(t, slice.equal(parts[:count], full[at:at + count]))
		}
	}
}

@(test)
keys_score_and_silent_midi :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := keys_song(audio.MAX_VOICES + 6)
	p.tempo_milli = 117543
	p.clips[0].tick = 27
	part := &p.patterns[0]
	for &n in part.notes {n.sample = "m"}
	plan, why := audio.compile(&p, "", 44100)
	if !testing.expect_value(t, why, "") {return}
	testing.expect(
		t,
		plan.voices == 0 && plan.frames == model.frame(part.length + 27, p.tempo_milli, 44100),
	)
	out := make([][2]f32, plan.frames)
	cursor: audio.Cursor
	audio.process(plan, &cursor, out, false)
	testing.expect(t, cursor.frame == plan.frames)
	for f in out {if f != {} {testing.expect(t, false, "Silent MIDI produced PCM"); return}}
	// A zero duration uses one sixteenth, shortened at the pattern boundary.
	part.notes[0] = {
		id       = "a",
		sample   = "k",
		tick     = 45,
		key      = 51,
		velocity = 95,
	}
	part.notes[1] = {
		id       = "b",
		sample   = "k",
		tick     = part.length - 37,
		key      = 52,
		velocity = 70,
	}
	plan, why = audio.compile(&p, "", 44100)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, plan.voices, 1)
	score, why2 := model.clip_score(&p, 0, "clip", "k", false)
	if !testing.expect(t, why2 == "" && len(score.notes) == 2) {return}
	cursor = {}
	audio.process(plan, &cursor, out, false)
	last := 0
	for n in score.notes {
		start := model.frame(score.start_tick + n.tick, p.tempo_milli, 44100)
		end := model.frame(score.start_tick + n.tick + n.duration, p.tempo_milli, 44100)
		for f in out[last:start] {
			if f != {} {
				testing.expect(t, false, "Keys leaked outside the gate")
				return
			}
		}
		testing.expect(t, out[start] == {} && out[start + 100] != {})
		last = end
	}
	testing.expect_value(t, last, len(out))
	listen := [?]audio.Listen {
		{solo = []audio.Lane_ID{{"src", "m"}}},
		{mute = []audio.Lane_ID{{"src", "k"}}},
	}
	for monitor in listen {
		quiet, problem := audio.compile(&p, "", 44100, monitor)
		testing.expect(t, problem == "" && quiet.voices == 0 && quiet.length == plan.length)
	}
	for &n in part.notes {n.sample = "k"; n.tick = 0; n.duration = part.length}
	_, why = audio.compile(&p, "", 44100)
	testing.expect(t, why != "")
	part.notes = part.notes[:audio.MAX_VOICES]
	plan, why = audio.compile(&p, "", 44100)
	testing.expect(t, why == "" && plan.voices == audio.MAX_VOICES)
}

@(private = "file")
keys_energy :: proc(x: [][2]f32, hz: f64) -> f64 {
	a, b: f64
	for s, i in x {
		phase := 2 * math.PI * hz * f64(i) / 48000
		a += f64(s.x) * math.cos(phase)
		b += f64(s.x) * math.sin(phase)
	}
	return a * a + b * b
}

@(test)
keys_timbre :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	keys, why := audio.prepare_keyboard("", "k", 48000, kind = model.SOUND_KEYS)
	if !testing.expect_value(t, why, "") {return}
	// Compare identical gain to isolate the effect of strike velocity on tone.
	soft, hard := audio.trigger(keys, 69, 1, true, 0.2), audio.trigger(keys, 69, 1, true, 1)
	a, b := make([][2]f32, 96000), make([][2]f32, 96000)
	audio.play_voice(&soft, a)
	audio.play_voice(&hard, b)
	root := keys_energy(b[:4800], 440)
	tine := keys_energy(b[:4800], 440 * 6.82)
	testing.expect(t, root > 10 * keys_energy(b[:4800], 450) && root > 4 * tine)
	testing.expect(t, tine > 25 * keys_energy(a[:4800], 440 * 6.82))
	testing.expect(t, keys_energy(b[24000:28800], 440) > keys_energy(a[24000:28800], 440))
	testing.expect(t, b[3000].x != b[3000].y && keys_energy(b[91200:], 440) < 0.15 * root)
	for rate in ([2]int{8000, 48000}) {
		keys, why = audio.prepare_keyboard("", "k", rate, kind = model.SOUND_KEYS)
		if !testing.expect_value(t, why, "") {return}
		top := audio.trigger(keys, 127, 1)
		out: [4800][2]f32
		audio.play_voice(&top, out[:])
		peak: f32
		for f in out {peak = max(peak, abs(f.x), abs(f.y))}
		if rate == 8000 {testing.expect_value(t, peak, 0)} else {
			testing.expect(
				t,
				peak > 0.0375 &&
				keys_energy(out[:], 12543.85) >
					10000 * keys_energy(out[:], 48000 - 2.001 * 12543.85),
			)
		}
	}
}

@(test)
keys_silent_capture :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	root, err := os.mkdir_temp("", "sig-keys-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	if !testing.expect(
		t,
		os.make_directory(fmt.aprintf("%s/assets", root)) == nil &&
		os.write_entire_file(fmt.aprintf("%s/assets/k.wav", root), []byte{0}) == nil,
	) {return}
	c := new(audio.Controller)
	defer audio.destroy_controller(c)
	if !testing.expect_value(
		t,
		audio.bind_controller(c, root, "k", 48000, 0, 0, model.SOUND_MIDI),
		"",
	) {return}
	buf, want: [256][2]f32
	ON :: u32(0x90 | 69 << 8 | 88 << 16)
	PEDAL :: u32(0xb0 | 64 << 8)
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		audio.controller_push(c, ON)
		audio.controller_push(c, PEDAL | 127 << 16)
		audio.controller_mix(c, buf[:], 100, true)
		audio.controller_push(c, 0x80 | 69 << 8)
		audio.controller_mix(c, buf[:], 356, true)
		audio.controller_push(c, PEDAL)
		audio.controller_mix(c, buf[:], 612, true)
	}
	on, down := audio.next_performance(c)
	off, up := audio.next_performance(c)
	_, more := audio.next_performance(c)
	testing.expect(
		t,
		down &&
		up &&
		!more &&
		on.key == 69 &&
		on.velocity == 88 &&
		on.frame == 100 &&
		string(on.sample[:on.size]) == "k",
	)
	testing.expect(
		t,
		off.key == 69 &&
		off.velocity == 0 &&
		off.frame == 612 &&
		off.clock - on.clock == 512 &&
		buf == want,
	)
	// The same project and ID can now name a different source. Stale
	// audio on disk is ignored for virtual rows. A failed WAV bind is atomic.
	if !testing.expect_value(
		t,
		audio.bind_controller(c, root, "k", 48000, 0, 0, model.SOUND_KEYS),
		"",
	) {return}
	testing.expect(t, audio.bind_controller(c, root, "k", 48000, 0, 0) != "")
	testing.expect(t, audio.bind_controller(c, root, "k", 48000, 0, 0, "other") != "")
	testing.expect(
		t,
		audio.bind_controller(c, root, "k", 48000, 128, 1024, model.SOUND_KEYS) != "",
	)
	keys, why := audio.prepare_keyboard(root, "k", 48000, kind = model.SOUND_KEYS)
	if !testing.expect_value(t, why, "") {return}
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		audio.controller_push(c, ON)
		audio.controller_mix(c, buf[:], 868, true)
		voice := audio.trigger(keys, 69, f32(88) / 127, true, f32(88) / 127)
		audio.play_voice(&voice, want[:])
	}
	testing.expect(t, buf == want && buf[250] != {})
	audio.controller_panic(c)
	buf = {}
	audio.controller_mix(c, buf[:], 1124, true)
	testing.expect(t, buf[255] == {})
}

@(test)
keys_send_compensation :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := keys_song(2)
	p.patterns[0].notes[1].key = 52
	p.patterns[0].notes[1].velocity = 79
	p.tracks = []model.Track{{id = "src", gain_db = -12}, {id = "return"}}
	p.routes = []model.Route{{source = "src", destination = "return", send = true}}
	dry, why := audio.compile(&p, "", 48000)
	if !testing.expect_value(t, why, "") {return}
	p.effects = []model.Effect{{id = "delay", track = "return", kind = "limiter"}}
	plan, problem := audio.compile(&p, "", 48000)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect(t, plan.latency > 0 && plan.frames == dry.frames)
	cursor, issue := audio.prepare_cursor(plan)
	if !testing.expect_value(t, issue, "") {return}
	ref: audio.Cursor
	want, got: [1069][2]f32
	levels := new(audio.Levels)
	for region in ([3]audio.Region{{}, {73, 119}, {47760, 48000}}) {
		audio.seek(plan, &cursor, region.start)
		audio.seek(dry, &ref, region.start)
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			if region == {} {
				audio.process(dry, &ref, want[:], false)
				audio.process_metered(plan, &cursor, got[:], false, levels)
			} else {
				audio.process_region(dry, &ref, want[:], region)
				audio.process_region(plan, &cursor, got[:17], region, levels)
				audio.process_region(plan, &cursor, got[17:], region, levels)
			}
		}
		testing.expect(
			t,
			got == want && got[100] != {} && cursor.frame == ref.frame && levels.peaks[1].x > 0,
		)
	}
	root, err := os.mkdir_temp("", "sig-stems-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	dir := fmt.aprintf("%s/out", root)
	_, failure := audio.stems(&p, root, dir, 48000, tap = .Pre_Master)
	if !testing.expect_value(t, failure, "") {return}
	left := rack_read(t, fmt.aprintf("%s/src.wav", dir))
	right := rack_read(t, fmt.aprintf("%s/return.wav", dir))
	testing.expect(t, len(left) == 48000 && left[200] != {} && slice.equal(left, right))
}

@(test)
keys_long_seek_and_preview :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := keys_song()
	p.patterns[0].length = model.MAX_TICK
	p.patterns[0].notes[0].duration = model.MAX_TICK
	p.patterns[0].notes[0].velocity = 73
	plan, why := audio.compile(&p, "", 48000)
	if !testing.expect_value(t, why, "") {return}
	cursor: audio.Cursor
	block, part: [512][2]f32
	at := (1 << 32) - 256
	audio.seek(plan, &cursor, at)
	audio.process(plan, &cursor, block[:], false)
	audio.seek(plan, &cursor, at + 71)
	audio.process(plan, &cursor, part[:], false)
	testing.expect(t, block[257] != {} && slice.equal(part[:441], block[71:]))
	for i in 1 ..< len(block) {
		if !testing.expect(t, abs(block[i].x - block[i - 1].x) < 0.005) {return}
	}
	audio.seek(plan, &cursor, at)
	m := new(audio.Levels)
	audio.preview_mix(m, plan, 0, {0, 1})
	audio.process_metered(plan, &cursor, part[:], false, m)
	for f, i in part {
		if !testing.expect(t, f.y == block[i].y && (i < 240 || f.x == 0)) {return}
	}
}

@(test)
keys_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_KEYS_BENCH, false) {return}
	for rate in ([2]int{48000, 192000}) {
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		p := keys_song(64)
		p.tracks[0].gain_db = -24
		for &n, i in p.patterns[0].notes {n.key, n.velocity = 32 + i, 64 + i}
		benchmark_keys(t, &p, rate, "plain")
	}
}

@(private)
benchmark_keys :: proc(t: ^testing.T, p: ^model.Project, rate: int, mode: string) {
	plan, why := audio.compile(p, "", rate)
	if !testing.expect(t, why == "" && plan.voices == 64) {return}
	cursor: audio.Cursor
	m := new(audio.Levels)
	out: [64][2]f32
	N :: 4096
	times: [N]i64
	check: f64
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		for i in -128 ..< N {
			start := time.tick_now()
			audio.process_metered(plan, &cursor, out[:], true, m)
			stop := time.tick_now()
			if i >= 0 {times[i] = i64(time.tick_diff(start, stop))}
			for s in out {check += f64(abs(s.x) + abs(s.y))}
		}
	}
	testing.expect(t, check > 0)
	slice.sort(times[:])
	fmt.printfln(
		"%s %d Hz 64 Keys voices, 64 frames metered, ns p50/p95/p99/max %d/%d/%d/%d checksum %.8f",
		mode,
		rate,
		times[N / 2],
		times[N * 95 / 100],
		times[N * 99 / 100],
		times[N - 1],
		check,
	)
}

@(test)
keys_linked_midi :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := keys_song(model.MAX_NOTES)
	for &n in p.patterns[0].notes {n.sample = "m"}
	p.patterns[0].notes[17].sample = "k"
	p.clips = make([]model.Clip, model.MAX_CLIPS)
	for &c, i in p.clips {
		c = {
			id      = fmt.aprintf("c%d", i),
			track   = "src",
			pattern = "p",
			tick    = i * p.patterns[0].length,
		}
	}
	start := time.tick_now()
	plan, why := audio.compile(&p, "", 48000)
	if #config(SIG_KEYS_BENCH, false) {
		fmt.printfln("keys linked MIDI compile %v", time.tick_since(start))
	}
	if !testing.expect_value(t, why, "") {return}
	testing.expect(
		t,
		plan.voices == 1 &&
		plan.frames == 48000 * len(p.clips) &&
		p.patterns[0].notes[0].sample == "m",
	)
	cursor: audio.Cursor
	audio.seek(plan, &cursor, plan.frames - 100)
	out: [100][2]f32
	audio.process(plan, &cursor, out[:], false)
	testing.expect(t, out[17] != {} && cursor.frame == plan.frames)
	p.patterns[0].notes[0].key = 128
	_, why = audio.compile(&p, "", 48000)
	testing.expect(t, why != "")
}

@(test)
keys_polyphonic_headroom :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := keys_song(8)
	out := make([][2]f32, 48000)
	for pitches in ([3][8]int{{36, 37, 38, 39, 40, 41, 42, 43}, {60, 60, 60, 60, 60, 60, 60, 60}, {43, 48, 52, 55, 62, 65, -1, -1}}) {
		for &note, i in p.patterns[0].notes {
			if pitches[i] < 0 {p.patterns[0].notes = p.patterns[0].notes[:i]; break}
			note.key = pitches[i]
		}
		plan, why := audio.compile(&p, "", 48000)
		if !testing.expect_value(t, why, "") {return}
		cursor: audio.Cursor
		audio.process(plan, &cursor, out, false)
		peak: f32
		energy: f64
		for f in out {
			peak = max(peak, abs(f.x), abs(f.y))
			energy += f64(f.x) * f64(f.x)
		}
		rms := math.sqrt(energy / f64(len(out)))
		if #config(
			SIG_KEYS_BENCH,
			false,
		) {fmt.printf("keys-v1 pitches=%v peak=%.6f rms=%.6f\n", pitches, peak, rms)}
		testing.expect(t, peak > 0.25 && peak < 0.94 && rms > 0.01)
	}
}
