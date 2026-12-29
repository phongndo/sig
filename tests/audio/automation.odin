package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"
import "core:time"

@(private)
automation_song :: proc(t: ^testing.T, rate: int, silent := false) -> (model.Project, string) {
	data := make([][2]f32, 3072)
	if !silent {for &s in data {s = {0.25, 0.125}}}
	p, root := project(t, rack_make_wav_stereo16(rate, data))
	p.patterns[0].length = 24
	p.tempo_milli = 137231
	p.tracks[0].gain_db = -1
	p.tracks[0].pan = 0.5
	p.automation = make([]model.Automation_Lane, 2)
	p.automation[0] = {"source", "gain_db", false, make([]model.Automation_Point, 4)}
	p.automation[1] = {"source", "pan", false, make([]model.Automation_Point, 3)}
	copy(
		p.automation[0].points,
		[]model.Automation_Point {
			{2, -12, "linear"},
			{6, 0, "step"},
			{12, -6, "step"},
			{model.MAX_TICK, 12, "step"},
		},
	)
	copy(
		p.automation[1].points,
		[]model.Automation_Point{{3, -1, "linear"}, {9, 1, "step"}, {14, 0, "step"}},
	)
	return p, root
}

// Independent sample oracle, including the off-integer points at 137.231 BPM.
@(private)
automation_value :: proc(frame, rate: int) -> (db, pan: f64) {
	at := proc(tick, hz: int) -> int {return model.frame(tick, 137231, hz)}
	db, pan = -1, 0.5
	if frame >=
	   at(
		   12,
		   rate,
	   ) {db = -6} else if frame >= at(6, rate) {db = 0} else if frame >= at(2, rate) {db = -12 + 12 * f64(frame - at(2, rate)) / f64(at(6, rate) - at(2, rate))}
	if frame >=
	   at(
		   14,
		   rate,
	   ) {pan = 0} else if frame >= at(9, rate) {pan = 1} else if frame >= at(3, rate) {pan = -1 + 2 * f64(frame - at(3, rate)) / f64(at(9, rate) - at(3, rate))}
	return
}

@(test)
automation_precision :: proc(t: ^testing.T) {
	for rate in ([5]int{8000, 11025, 44100, 48000, 192000}) {
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		p, root := automation_song(t, rate)
		defer os.remove_all(root)
		plan, why := audio.compile(&p, root, rate)
		if !testing.expect_value(t, why, "") {return}
		testing.expect(t, plan.frames == 3072 && plan.length == model.frame(24, 137231, rate))
		// An immutable plan must not borrow document slices.
		p.automation[0].points[0].value = 12
		p.automation[1].points[1].shape = "linear"
		for &lane in p.automation {lane.bypassed = true}
		plain, issue := audio.compile(&p, root, rate)
		if !testing.expect_value(t, issue, "") {return}
		p.automation[0].points[0].tick = 9
		bad, problem := audio.compile(&p, root, rate)
		testing.expect(t, bad == nil && problem != "")
		whole, chunked, static: [3100][2]f32
		c, c2, c3: audio.Cursor
		levels := new(audio.Levels)
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			audio.process(plan, &c, whole[:], false)
			audio.process(plain, &c3, static[:], false)
			for at := 0; at < len(chunked); {
				end := min(len(chunked), at + 1 + at * 17 % 127)
				audio.process_metered(plan, &c2, chunked[at:end], false, levels)
				at = end
			}
		}
		testing.expect(t, whole == chunked)
		src := [2]f32{0.25, 0.125}
		for s, i in whole {
			if i >= plan.frames {testing.expect(t, s == {}); continue}
			db, pan := automation_value(i, rate)
			level := math.pow(10.0, db / 20)
			want :=
				src * [2]f32{f32(level * (1 - max(pan, 0.0))), f32(level * (1 + min(pan, 0.0)))}
			if !testing.expectf(
				t,
				rack_close(s, want, 1e-7) && static[i] == src * audio.balance(-1, 0.5),
				"rate %d, frame %d: %v != %v",
				rate,
				i,
				s,
				want,
			) {return}
		}
		for tick in ([5]int{2, 3, 6, 12, 14}) {
			pos := model.frame(tick, 137231, rate) - 1
			audio.seek(plan, &c, pos)
			out: [3][2]f32
			audio.process(plan, &c, out[:], false)
			testing.expect(
				t,
				out[0] == whole[pos] && out[1] == whole[pos + 1] && out[2] == whole[pos + 2],
			)
		}
	}
}

@(test)
automation_compensated_sends :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := automation_song(t, 48000)
	defer os.remove_all(root)
	// Both the sender and its receiving bus have moving faders. They
	// arrive at Master through different limiter delays.
	p.tracks = []model.Track{{id = "verb"}, p.tracks[0]}
	p.routes = []model.Route{{source = "source", destination = "verb", send = true}}
	p.automation = []model.Automation_Lane {
		p.automation[0],
		p.automation[1],
		{"verb", "gain_db", false, []model.Automation_Point{{1, -8, "linear"}, {19, 0, "step"}}},
		{"verb", "pan", false, []model.Automation_Point{{4, 0.5, "step"}, {10, -1, "step"}}},
	}
	dry, why := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, why, "") {return}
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
			track = "verb",
			parameters = []model.Parameter{{"true_peak", 1}},
		},
		{id = "c", kind = "limiter"},
	}
	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, plan.latency == 456)
	wet, problem := audio.prepare_cursor(plan)
	if !testing.expect_value(t, problem, "") {return}
	ref: audio.Cursor
	m1, m2 := new(audio.Levels), new(audio.Levels)
	whole, got: [3111][2]f32
	for window in ([5]audio.Region{{0, plan.length}, {44, 45}, {111, 118}, {43, 314}, {}}) {
		pos := (window.start + window.end) / 2
		audio.seek(plan, &wet, pos)
		audio.seek(dry, &ref, pos)
		testing.expect(t, audio.prime_cursor(plan, &wet, window, nil))
		for at := 0; at < len(got); {
			end := min(len(got), at + 1 + at * 19 % 176)
			{
				context.allocator, context.temp_allocator =
					mem.panic_allocator(), mem.panic_allocator()
				audio.process_live(plan, &wet, got[at:end], nil, window, true, m1)
				audio.process_live(dry, &ref, whole[at:end], nil, window, true, m2)
			}
			if !testing.expectf(
				t,
				m1.peaks == m2.peaks,
				"meter at %d window %v",
				at,
				window,
			) {return}
			at = end
		}
		for s, i in got {if !testing.expectf(t, s == whole[i], "frame %d, window %v: %v != %v", i, window, s, whole[i]) {return}}
	}
	render := fmt.aprintf("%s/range.wav", root)
	_, issue := audio.render(&p, root, render, 48000, start_tick = 3, end_tick = 19)
	if !testing.expect_value(t, issue, "") {return}
	feeds, isolated := fmt.aprintf("%s/feeds", root), fmt.aprintf("%s/isolated", root)
	_, issue = audio.stems(&p, root, feeds, 48000, 3, 19, tap = .Pre_Master)
	if !testing.expect_value(t, issue, "") {return}
	_, issue = audio.stems(&p, root, isolated, 48000, 3, 19)
	if !testing.expect_value(t, issue, "") {return}
	mix := rack_read(t, render)
	src := rack_read(t, fmt.aprintf("%s/source.wav", feeds))
	verb := rack_read(t, fmt.aprintf("%s/verb.wav", feeds))
	solo := rack_read(t, fmt.aprintf("%s/source.wav", isolated))
	start := model.frame(3, p.tempo_milli, 48000)
	testing.expect_value(t, len(mix), model.frame(19, p.tempo_milli, 48000) - start)
	for s, i in mix {
		db, pan := automation_value(start + i, 48000)
		want := [2]f32{0.25, 0.125} * audio.balance(db, pan)
		if !testing.expectf(
			t,
			s == solo[i] &&
			rack_close(src[i], want, 0.501 / 32768.0) &&
			rack_close(s, whole[start + i], 0.501 / 32768.0) &&
			rack_close(s, src[i] + verb[i], 1.001 / 32768.0),
			"stem frame %d",
			i,
		) {return}
	}
}

@(test)
automation_touch :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := automation_song(t, 48000)
	defer os.remove_all(root)
	p.tempo_milli = 120000
	p.automation[0].points = []model.Automation_Point{{0, -24, "linear"}, {40, 0, "step"}}
	p.automation[1].points = []model.Automation_Point{{0, -1, "linear"}, {40, 1, "step"}}
	for delayed in ([2]bool{false, true}) {
		if delayed {p.effects = []model.Effect{{id = "guard", kind = "limiter", track = "source"}}}
		plan, err := audio.compile(&p, root, 48000)
		if !testing.expect_value(t, err, "") {return}
		for moving_pan in ([2]bool{true, false}) {
			target := audio.mix_target(plan, 0, -6, 0.75, moving_pan)
			whole, chunked: [900][2]f32
			levels := new(audio.Levels)
			for part in ([2]bool{false, true}) {
				cursor, issue := audio.prepare_cursor(plan)
				if !testing.expect_value(t, issue, "") {return}
				out := chunked[:] if part else whole[:]
				audio.reset_mix(levels)
				for at := 0; at < len(out); {
					next := 360 if at < 360 else len(out)
					if part {next = min(next, at + 1 + at % 37)}
					context.allocator, context.temp_allocator =
						mem.panic_allocator(), mem.panic_allocator()
					audio.preview_target(levels, plan, 0 if at < 360 else -1, target)
					if at == 0 &&
					   part &&
					   delayed {_ = audio.prime_cursor(plan, &cursor, {}, levels)}
					audio.process_metered(plan, &cursor, out[at:next], false, levels)
					at = next
				}
			}
			testing.expect(t, whole == chunked)
			for s, i in whole {
				db := -24 + 24 * f64(i) / 1000
				gain, pan := math.pow(10.0, db / 20), -1 + 2 * f64(i) / 1000
				blend := clamp(f64(min(i + 1, 599 - i)) / 240, 0, 1)
				if moving_pan {pan += (0.75 - pan) * blend} else {gain += (math.pow(10.0, -0.3) - gain) * blend}
				want := [2]f32 {
					f32(0.25 * gain * min(1.0, 1 - pan)),
					f32(0.125 * gain * min(1.0, 1 + pan)),
				}
				if !testing.expectf(
					t,
					rack_close(s, want, 1e-7),
					"touch pan=%v at %d: %v vs %v",
					moving_pan,
					i,
					s,
					want,
				) {return}
			}
		}
	}
}

@(test)
automation_live_park :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := automation_song(t, 48000, true)
	defer os.remove_all(root)
	for delayed in ([2]bool{false, true}) {
		if delayed {p.effects = []model.Effect{{id = "guard", kind = "limiter", track = "source"}}}
		plan, why := audio.compile_live(&p, root, 48000, "source")
		if !testing.expect_value(t, why, "") {return}
		c, problem := audio.prepare_cursor(plan)
		if !testing.expect_value(t, problem, "") {return}
		input, out: [1573][2]f32
		for &s in input {s = {0.125, 0.125}}
		for parked in ([3]int{0, 83, plan.frames}) {
			audio.seek(plan, &c, parked)
			for pass in 0 ..< 2 {
				audio.process_live(plan, &c, out[:], input[:], {50, 260}, false, nil)
				testing.expect_value(t, c.frame, parked)
				db, pan := automation_value(parked, 48000)
				for s, i in out {
					expected :=
						input[i] * audio.balance(db, pan) if pass > 0 || i >= plan.latency else [2]f32{}
					if !testing.expectf(
						t,
						rack_close(s, expected, 1e-7),
						"parked at %d, live frame %d: %v vs %v",
						parked,
						i,
						s,
						expected,
					) {return}
				}
			}
		}
		audio.seek(plan, &c, 100)
		audio.process_live(plan, &c, out[:], input[:], {55, 199}, true, nil)
		for s, i in out {
			pos := 55 + (100 + i - 55) % 144
			db, pan := automation_value(pos, 48000)
			want := input[i] * audio.balance(db, pan) if i >= plan.latency else [2]f32{}
			if !testing.expectf(
				t,
				rack_close(s, want, 1e-7),
				"live frame %d latency %d pos %d: %v vs %v",
				i,
				plan.latency,
				pos,
				s,
				want,
			) {return}
		}
	}
}

@(test)
automation_gain_limit :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := automation_song(t, 48000)
	defer os.remove_all(root)
	p.tracks = []model.Track {
		{id = "source"},
		{id = "t1", gain_db = 12},
		{id = "t2", gain_db = 12},
		{id = "t3", gain_db = 12},
		{id = "t4", gain_db = 6},
	}
	p.routes = []model.Route {
		{"source", "t1", 0, false},
		{"t1", "t2", 0, false},
		{"t2", "t3", 0, false},
		{"t3", "t4", 0, false},
	}
	bad, problem := audio.compile(&p, root, 48000)
	testing.expect(t, bad == nil && problem != "")
	p.automation[0].points = []model.Automation_Point{{0, 0, "step"}}
	p.automation = p.automation[:1]
	for bypassed in ([2]bool{false, true}) {
		p.automation[0].bypassed = bypassed
		plan, why := audio.compile(&p, root, 48000)
		if !testing.expect_value(t, why, "") {return}
		testing.expect(t, abs(audio.preview_max_db(plan, 0) - 6) < 1e-6)
		target := audio.mix_target(plan, 0, 12, 0, false)
		m := new(audio.Levels)
		c: audio.Cursor
		out: [512][2]f32
		audio.preview_target(m, plan, 0, target)
		audio.process_metered(plan, &c, out[:], false, m)
		expected := [2]f32{0.25, 0.125} * audio.balance(48, 0)
		testing.expect(t, rack_close(out[511], expected, 1e-5))
		audio.preview_mix(m, plan, 0, {99, 99})
		audio.process_metered(plan, &c, out[:], false, m)
		testing.expect(t, rack_close(out[511], expected, 1e-5))
	}
}

// 64 simultaneous voices and one return apiece drive all 128 moving rows
// with 4096 adjacent-tick points. Compare with identical static routing.
@(test)
automation_capacity :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := automation_song(t, 48000)
	defer os.remove_all(root)
	p.tempo_milli = 120000
	p.patterns[0].length = 15
	for voices in ([2]int{8, 64}) {
		p.tracks = make([]model.Track, 2 * voices)
		p.routes = make([]model.Route, voices)
		p.clips = make([]model.Clip, voices)
		lanes := make([]model.Automation_Lane, 4 * voices)
		for &track, i in p.tracks {
			track.id = fmt.aprintf("row-%03d", i)
			track.gain_db = -12
			if i < voices {
				p.clips[i] = {
					id      = track.id,
					track   = track.id,
					pattern = "pattern",
				}
			} else {
				p.routes[i - voices] = {
					source      = p.tracks[i - voices].id,
					destination = track.id,
					send        = true,
				}
			}
			for param, j in ([2]string{"gain_db", "pan"}) {
				pts := make([]model.Automation_Point, 16)
				for &pt, k in pts {
					v := f64(k % 2)
					pt = {k, (-18 + 12 * v) if j == 0 else (v - 0.5), "linear"}
				}
				lanes[2 * i + j] = {track.id, param, false, pts}
			}
		}
		for rate in ([2]int{48000, 192000}) {
			for enabled in ([2]bool{false, true}) {
				p.automation = lanes if enabled else nil
				start := time.tick_now()
				plan, problem := audio.compile(&p, root, rate)
				compile_ns := i64(time.tick_since(start))
				if !testing.expect_value(t, problem, "") {return}
				levels := new(audio.Levels)
				cursor: audio.Cursor
				out: [64][2]f32
				audio.process_metered(plan, &cursor, out[:], true, levels)
				testing.expect(t, out[0].x > 0 && out[0].y > 0 && plan.voices == voices)
				when #config(SIG_AUTOMATION_BENCH, false) {
					samples: [1000]i64
					for &elapsed in samples {
						context.allocator, context.temp_allocator =
							mem.panic_allocator(), mem.panic_allocator()
						t0 := time.tick_now()
						audio.process_metered(plan, &cursor, out[:], true, levels)
						elapsed = i64(time.tick_since(t0))
					}
					fmt.printfln(
						"%d rows, %d Hz, automation=%v, compile=%d ns",
						len(p.tracks),
						rate,
						enabled,
						compile_ns,
					)
					report_compensation("64 frames", samples[:], 64_000_000_000 / i64(rate))
				} else {_ = compile_ns}
			}
		}
	}
}
