package audio_tests

import "../../src/audio"
import "../../src/dsp"
import "../../src/model"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"

@(test)
parallel_impulse :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := rack_project(t)
	defer os.remove_all(root)
	// Source to return takes 48 + 120 frames. Dry takes 192.
	// The master adds 216 to both paths. The IR deliberately starts
	// 48 frames late and ends 9000 frames after that.
	p.effects = []model.Effect {
		p.effects[0],
		p.effects[1],
		p.effects[2],
		{
			id = "src",
			track = "source",
			kind = "limiter",
			parameters = []model.Parameter{{"lookahead_ms", 1}},
		},
		{
			id = "wet",
			track = "verb",
			kind = "limiter",
			parameters = []model.Parameter{{"lookahead_ms", 2}, {"true_peak", 1}},
		},
		{id = "ref", track = "dry", kind = "limiter"},
	}
	plan, why := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, plan.latency, 408)
	testing.expect_value(t, plan.frames, 9049)
	cursor, err := audio.prepare_cursor(plan)
	if !testing.expect_value(t, err, "") {return}
	out := make([][2]f32, plan.frames + 100)
	levels := new(audio.Levels)
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		audio.process_metered(plan, &cursor, out[:1], false, levels)
	}
	testing.expect(
		t,
		levels.peaks[0] == {} &&
		levels.peaks[1] == [2]f32{0, 0.5} &&
		levels.peaks[2] == [2]f32{0.125, 0},
	)
	audio.process_metered(plan, &cursor, out[1:49], false, levels)
	testing.expect_value(t, levels.peaks[0], [2]f32{0.0078125, 0})
	audio.process(plan, &cursor, out[49:], false)
	testing.expect_value(t, cursor.frame, plan.frames)
	mix := fmt.tprintf("%s/full.wav", root)
	_, why = audio.render(&p, root, mix, 48000)
	if !testing.expect_value(t, why, "") {return}
	wav := rack_read(t, mix)
	dir := fmt.tprintf("%s/feeds", root)
	report, issue := audio.stems(&p, root, dir, 48000, tap = .Pre_Master)
	if !testing.expect_value(t, issue, "") {return}
	testing.expect(t, report.frames == plan.frames && report.tracks == 3)
	verb := rack_read(t, fmt.tprintf("%s/verb.wav", dir))
	dry := rack_read(t, fmt.tprintf("%s/dry.wav", dir))
	source := rack_read(t, fmt.tprintf("%s/source.wav", dir))
	isolated := fmt.tprintf("%s/stems", root)
	_, issue = audio.stems(&p, root, isolated, 48000)
	if !testing.expect_value(t, issue, "") {return}
	solo := rack_read(t, fmt.tprintf("%s/source.wav", isolated))
	empty := rack_read(t, fmt.tprintf("%s/verb.wav", isolated))
	for s, i in out {
		want: [2]f32
		switch i {
		case 0:
			want = {0.125, 0.5}
		case 48:
			want = {0.0078125, 0}
		case 9048:
			want = {0.03125, 0}
		}
		if !testing.expectf(
			t,
			rack_close(s, want),
			"frame %d: %v expected %v",
			i,
			s,
			want,
		) {return}
		if i < plan.frames &&
		   !testing.expect(
				   t,
				   wav[i] == want &&
				   wav[i] == verb[i] + dry[i] + source[i] &&
				   solo[i] == verb[i] + source[i] &&
				   empty[i] == {},
			   ) {return}
	}
	// The incoming delay shifts the point at which the verb must reset.
	// A loop shorter than its intentional pre-delay has no wet impulse.
	audio.seek(plan, &cursor, 0)
	audio.process(plan, &cursor, out[:333], true)
	for s, i in out[:333] {
		want := [2]f32{0.125, 0.5} if i % 25 == 0 else [2]f32{}
		if !testing.expectf(t, rack_close(s, want), "short loop at %d: %v", i, s) {return}
	}
	audio.seek(plan, &cursor, 1)
	audio.process(plan, &cursor, out, false)
	for s in out {if !testing.expect(t, s == {}) {return}}
}

@(test)
parallel_nested_local_voices :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	data: [733][2]f32
	for &s, i in data {s = {f32(i % 29 - 11) / 1024, f32(13 - i % 17) / 1024}}
	p, root := project(t, rack_make_wav_stereo16(48000, data[:]))
	defer os.remove_all(root)
	p.patterns[0].length = 3
	p.tracks = []model.Track {
		{id = "sub"},
		{id = "fast"},
		{id = "slow"},
		{id = "source"},
		{id = "mix"},
		{id = "empty"},
	}
	p.clips = []model.Clip {
		{id = "a", track = "source", pattern = "pattern"},
		{id = "b", track = "sub", pattern = "pattern", tick = 1},
		{id = "c", track = "mix", pattern = "pattern", tick = 2},
	}
	p.routes = []model.Route {
		{source = "source", destination = "fast"},
		{source = "source", destination = "slow", send = true, gain_db = -6},
		{source = "source", destination = "sub", send = true, gain_db = -12},
		{source = "fast", destination = "sub"},
		{source = "slow", destination = "sub"},
		{source = "sub", destination = "mix"},
	}
	fx := []model.Effect {
		{
			id = "a",
			kind = "limiter",
			track = "fast",
			parameters = []model.Parameter{{"lookahead_ms", 1}},
		},
		{
			id = "b",
			kind = "limiter",
			track = "slow",
			parameters = []model.Parameter{{"lookahead_ms", 5}, {"true_peak", 1}},
		},
		{
			id = "c",
			kind = "limiter",
			track = "sub",
			parameters = []model.Parameter{{"lookahead_ms", 2}},
		},
		{id = "d", kind = "limiter", parameters = []model.Parameter{{"lookahead_ms", 1}}},
		{
			id = "e",
			kind = "limiter",
			track = "empty",
			parameters = []model.Parameter{{"lookahead_ms", 5}},
		},
	}
	for delay, i in ([4]int{408, 192, 192, 0}) {
		p.tracks[2].muted = i == 1
		for &stage, j in fx {stage.bypassed = i == 3 || i == 2 && j == 1}
		p.effects = nil
		dry, err := audio.compile(&p, root, 48000)
		if !testing.expect_value(t, err, "") {return}
		p.effects = fx
		plan, why := audio.compile(&p, root, 48000)
		if !testing.expect_value(t, why, "") {return}
		testing.expect_value(t, plan.latency, delay)
		testing.expect_value(t, plan.frames, dry.frames)
		cursor, problem := audio.prepare_cursor(plan)
		if !testing.expect_value(t, problem, "") {return}
		reference: audio.Cursor
		want, got: [1037][2]f32
		m1, m2 := new(audio.Levels), new(audio.Levels)
		sizes := [?]int{19, 1, 70, 131, 8, 117, 23}
		for region in ([4]audio.Region{{}, {2, 33}, {7, 121}, {9, 10}}) {
			audio.seek(plan, &cursor, region.start)
			audio.seek(dry, &reference, region.start)
			for start, k := 0, 0; start < len(got); k += 1 {
				end := min(len(got), start + sizes[k % len(sizes)])
				{
					context.allocator, context.temp_allocator =
						mem.panic_allocator(), mem.panic_allocator()
					if region == {} {
						audio.process_metered(dry, &reference, want[start:end], false, m1)
						audio.process_metered(plan, &cursor, got[start:end], false, m2)
					} else {
						audio.process_region(dry, &reference, want[start:end], region, m1)
						audio.process_region(plan, &cursor, got[start:end], region, m2)
					}
				}
				if !testing.expectf(
					t,
					m1.peaks == m2.peaks,
					"meters at %d, region %v delay %d",
					start,
					region,
					delay,
				) {return}
				start = end
			}
			testing.expect_value(t, cursor.frame, reference.frame)
			for s, j in got {if !testing.expectf(t, s == want[j], "frame %d delay %d: %v != %v", j, delay, s, want[j]) {return}}
		}
	}
}

@(test)
parallel_live :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	music: [1000][2]f32
	for &s, i in music {s.x = f32(i + 1) / 4096}
	p, root := project(t, rack_make_wav_stereo16(48000, music[:]))
	defer os.remove_all(root)
	p.patterns[0].length = 40
	p.tracks = []model.Track{{id = "source"}, {id = "bus"}}
	p.routes = []model.Route{{source = "source", destination = "bus", send = true}}
	p.effects = []model.Effect {
		{
			id = "a",
			kind = "limiter",
			track = "source",
			parameters = []model.Parameter{{"lookahead_ms", 1}},
		},
		{
			id = "b",
			kind = "limiter",
			track = "bus",
			parameters = []model.Parameter{{"lookahead_ms", 2}},
		},
		{id = "c", kind = "limiter", parameters = []model.Parameter{{"lookahead_ms", 1}}},
	}
	plan, err := audio.compile_live(&p, root, 48000, "bus")
	if !testing.expect_value(t, err, "") {return}
	delay := plan.latency
	testing.expect_value(t, delay, 192)
	c, why := audio.prepare_cursor(plan)
	if !testing.expect_value(t, why, "") {return}
	levels := new(audio.Levels)
	input, got: [601][2]f32
	for &s, i in input {s.y = -f32(i + 1) / 4096}
	window := audio.Region{11, 28}
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		audio.process_live(plan, &c, got[:], input[:], window, true, levels)
	}
	for s, i in got {
		want := music[11 + i % 17] * 2
		if i >= delay {want.y = input[i - delay].y}
		if !testing.expectf(t, s == want, "live at %d: %v vs %v", i, s, want) {return}
	}
	held := c.frame
	audio.process_live(plan, &c, got[:], input[:], window, false, levels)
	testing.expect_value(t, c.frame, held)
	for s, i in got {
		want := input[i - delay] if i >= delay else [2]f32{}
		if !testing.expectf(t, s == want, "paused at %d: %v vs %v", i, s, want) {return}
	}
	audio.process_live(plan, &c, got[:1], nil, window, true, levels)
	testing.expect_value(t, got[0], music[held] * 2)
	audio.seek(plan, &c, 997)
	audio.process_live(plan, &c, got[:7], input[:7], {}, true, levels)
	testing.expect(t, c.frame == plan.frames && got[2] == music[999] * 2 && got[3] == {})
	audio.process_live(plan, &c, got[:], nil, {}, false, levels)
	testing.expect(t, got[delay - 7] == input[0] && got[delay - 1] == input[6])
	// A live-only route with no backing must retain its own limiter delay.
	p.clips = nil
	only, problem := audio.compile_live(&p, root, 48000, "bus")
	if !testing.expect_value(t, problem, "") {return}
	testing.expect(t, only.frames == 0 && only.latency == 144)
	vc, _ := audio.prepare_cursor(only)
	audio.process_live(only, &vc, got[:], input[:], {}, false, levels)
	testing.expect(t, got[143] == {} && got[144] == input[0] && levels.peaks[0] == {})
}

@(test)
parallel_maximum :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := project(t, rack_make_wav_stereo16(48000, [][2]f32{{0.125, -0.0625}}))
	defer os.remove_all(root)
	p.patterns[0].length = 300
	p.tracks = make([]model.Track, model.MAX_ITEMS)
	p.clips = make([]model.Clip, model.MAX_ITEMS)
	p.effects = make([]model.Effect, audio.MAX_SERIAL_LIMITERS)
	p.routes = make([]model.Route, audio.MAX_SERIAL_LIMITERS - 1)
	params := []model.Parameter{{"lookahead_ms", 5}, {"true_peak", 1}}
	for &track, i in p.tracks {
		id := fmt.aprintf("lane-%d", i)
		track.id = id
		p.clips[i] = {
			id      = id,
			track   = id,
			pattern = "pattern",
			tick    = i,
		}
		if i < len(p.effects) {
			p.effects[i] = {
				id         = id,
				track      = id,
				kind       = "limiter",
				parameters = params,
			}
			if i > 0 {p.routes[i - 1] = {
					source      = p.tracks[i - 1].id,
					destination = id,
				}}
		}
	}
	for rate in ([2]int{48000, 192000}) {
		plan, why := audio.compile(&p, root, rate)
		if !testing.expect_value(t, why, "") {return}
		expected := audio.MAX_SERIAL_LIMITERS * (rate * 5 / 1000 + dsp.LIM_TP_DELAY)
		testing.expect_value(t, plan.latency, expected)
		if rate == 192000 {testing.expect_value(t, plan.latency, audio.MAX_COMPENSATION_FRAMES)}
		tr: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tr, context.allocator)
		defer mem.tracking_allocator_destroy(&tr)
		c, err := audio.prepare_cursor(plan, mem.tracking_allocator(&tr))
		if !testing.expect_value(t, err, "") {return}
		// Every row has local audio. Each limiter's internal delay replaces
		// exactly its own lookahead in the shared history allocation.
		bytes := i64((len(p.tracks) - 1) * expected * size_of([2]f32))
		testing.expect(
			t,
			tr.total_memory_allocated >= bytes && tr.total_memory_allocated < bytes + 2 << 20,
		)
		levels := new(audio.Levels)
		out: [256][2]f32
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			audio.process_metered(plan, &c, out[:], false, levels)
		}
		testing.expect_value(t, out[0], [2]f32{0.125, -0.0625})
		testing.expect_value(t, levels.peaks[0], [2]f32{0.125, 0.0625})
		if #config(SIG_COMPENSATION_BENCH, false) {
			fmt.printfln(
				"PDC %d Hz, %d frames, %d B history, %d B cursor",
				rate,
				expected,
				bytes,
				tr.total_memory_allocated,
			)
			benchmark_compensation(t, plan, &c, rate)
		}
	}
}

benchmark_compensation :: proc(t: ^testing.T, plan: ^audio.Plan, c: ^audio.Cursor, rate: int) {
	levels := new(audio.Levels)
	buffer: [256][2]f32
	for size in ([2]int{64, 256}) {
		out := buffer[:size]
		deadline := i64(size) * 1_000_000_000 / i64(rate)
		fmt.printfln("%d frames, %d ns deadline", size, deadline)
		prepare, first, cold, short: [128]i64
		steady: [1000]i64
		// A new arena exposes first writes to the history pages. Time
		// preparation and the initial callback independently of teardown.
		for &elapsed, i in prepare {
			arena: vm.Arena
			defer vm.arena_destroy(&arena)
			allocator := vm.arena_allocator(&arena)
			start := time.tick_now()
			fresh, err := audio.prepare_cursor(plan, allocator)
			elapsed = i64(time.tick_since(start))
			if !testing.expect_value(t, err, "") {return}
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			start = time.tick_now()
			audio.process_metered(plan, &fresh, out, true, levels)
			first[i] = i64(time.tick_since(start))
		}
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			for &elapsed in cold {
				start := time.tick_now()
				audio.seek(plan, c, 0)
				audio.process_metered(plan, c, out, true, levels)
				elapsed = i64(time.tick_since(start))
			}
			for &elapsed in steady {
				start := time.tick_now()
				audio.process_metered(plan, c, out, true, levels)
				elapsed = i64(time.tick_since(start))
			}
			for &elapsed in short {
				start := time.tick_now()
				audio.seek(plan, c, 0)
				audio.process_region(plan, c, out, {0, 1}, levels)
				elapsed = i64(time.tick_since(start))
			}
		}
		testing.expect(t, out[0] == out[len(out) - 1] && out[0].x > 0)
		report_compensation("prepare", prepare[:])
		report_compensation("first callback", first[:], deadline)
		report_compensation("steady", steady[:], deadline)
		report_compensation("seek", cold[:], deadline)
		report_compensation("one-frame loop seek", short[:], deadline)
	}
}

report_compensation :: proc(label: string, samples: []i64, deadline: i64 = 0) {
	slice.sort(samples)
	n := len(samples)
	fmt.printf(
		"%s, %d samples ns p50/p99/max %d/%d/%d",
		label,
		n,
		samples[n / 2],
		samples[(99 * n - 1) / 100],
		samples[n - 1],
	)
	if deadline > 0 {
		late := 0
		for elapsed in samples {
			if elapsed > deadline {late += 1}
		}
		fmt.printf(", %d over budget", late)
	}
	fmt.println()
}
