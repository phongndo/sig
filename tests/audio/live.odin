package audio_tests

import "../../src/audio"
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
live_wave :: proc(frames: [][2]f32, lead := 0) -> []byte {
	n := lead + len(frames)
	out := make([]byte, 44 + n * 4)
	header := audio.header(48000, 2, n)
	copy(out, header[:])
	for s, i in frames {
		for v, j in s {
			le.unchecked_put_u16le(out[44 + 4 * (lead + i) + 2 * j:], u16(i16(v * 32768)))
		}
	}
	return out
}

@(test)
live_empty_tracks_mute_solo_and_fader :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := model.Project {
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "keys", pan = 0.5}, {id = "other"}},
	}
	_, bad := audio.compile_live(&p, "", 48000, "missing")
	testing.expect(t, bad != "" && audio.live_track(nil) == -1)
	ordinary, _ := audio.compile_live(&p, "", 48000, "")
	testing.expect(t, audio.live_track(ordinary) == -1 && ordinary.routing == nil)
	levels := new(audio.Levels)
	src, dst: [300][2]f32
	for &s in src {s = {0.5, -0.25}}
	for i in 0 ..< 4 {
		p.tracks[0].muted = i == 1
		p.tracks[1].solo = i == 2
		listen: audio.Listen
		if i == 3 {listen.bus = "other"}
		plan, why := audio.compile_live(&p, "", 48000, "keys", listen)
		if !testing.expect_value(t, why, "") {return}
		testing.expect(t, audio.live_track(plan) == 0 && plan.frames == 0 && plan.length == 0)
		cursor, err := audio.prepare_cursor(plan)
		if !testing.expect_value(t, err, "") {return}
		levels^ = {}
		audio.process_live(plan, &cursor, dst[:], src[:], {}, false, levels)
		expected := [2]f32{0.25, -0.25} if i == 0 else [2]f32{}
		testing.expect(t, cursor.frame == 0 && dst[0] == expected && dst[299] == expected)
		testing.expect(t, levels.peaks[0] == [2]f32{abs(expected.x), abs(expected.y)})
		if i == 0 {
			audio.preview_mix(levels, plan, 0, {0.25, 0})
			audio.process_live(plan, &cursor, dst[:], src[:], {}, true, levels)
			testing.expect(t, dst[0].x < 0.25 && dst[0].x > 0.125 && dst[299] == [2]f32{0.125, 0})
			audio.process_live(plan, &cursor, dst[:], nil, {}, false, levels)
			testing.expect(t, dst[0] == {} && levels.peaks[0] == {})
		}
	}
}

// A recorded voice delayed by exactly the master lookahead must produce
// the same mix and delayed track meters as the live feed. Include the
// nonlinear processing of a second voice on the same track.
@(test)
live_input_matches_recorded_signal :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	music := make([][2]f32, 1901)
	input := make([][2]f32, 2061)
	for &s, i in music {s = {f32(i % 29) / 64, -f32(i % 37) / 128}}
	for &s, i in input {s = {f32(100 - i % 25) / 128, f32(32 - i % 100) / 128}}
	p, root := project(t, live_wave(music))
	defer os.remove_all(root)
	ir := make([][2]f32, 701)
	ir[0], ir[700] = {0.125, -0.125}, {0.5, -0.5}
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/assets/ir.wav", root), live_wave(ir)) == nil,
	)
	p.samples = []model.Sample{{id = "pulse"}, {id = "live"}, {id = "ir"}}
	p.tracks = []model.Track {
		{id = "verb", pan = -0.4},
		{id = "source", pan = 0.15, output_gain_db = -3},
		{id = "bus", gain_db = -2},
	}
	p.routes = []model.Route {
		{source = "source", destination = "bus"},
		{source = "source", destination = "verb", send = true, gain_db = -6},
	}
	p.effects = []model.Effect {
		{
			id = "cmp",
			kind = "compressor",
			track = "source",
			parameters = []model.Parameter{{"threshold_db", -20}, {"ratio", 3}},
		},
		{
			id = "rv",
			kind = "convolver",
			track = "verb",
			asset = "ir",
			parameters = []model.Parameter{{"wet", 1}},
		},
		{
			id = "lim",
			kind = "limiter",
			parameters = []model.Parameter{{"true_peak", 1}, {"ceiling_db", -8}},
		},
	}
	notes := []model.Note{{"n", "pulse", 0, 60, 127, 0, ""}, {"l", "live", 0, 60, 127, 0, ""}}
	for playing in ([2]bool{false, true}) {
		p.patterns[0].notes = notes[:1] if playing else nil
		p.patterns[0].length = 100
		plan, why := audio.compile_live(&p, root, 48000, "source")
		if !testing.expect_value(t, why, "") {return}
		testing.expect(t, audio.live_track(plan) == 1 && plan.latency > 0)
		if !playing {testing.expect_value(t, plan.frames, 2500)}
		testing.expect(
			t,
			os.write_entire_file(
				fmt.aprintf("%s/assets/live.wav", root),
				live_wave(input, plan.latency),
			) ==
			nil,
		)
		p.patterns[0].notes = notes if playing else notes[1:]
		reference, err := audio.compile(&p, root, 48000)
		if !testing.expect_value(t, err, "") {return}
		n := reference.frames
		full := make([][2]f32, n)
		copy(full, input)
		want, got := make([][2]f32, n), make([][2]f32, n)
		c1, _ := audio.prepare_cursor(reference)
		c2, _ := audio.prepare_cursor(plan)
		m1, m2 := new(audio.Levels), new(audio.Levels)
		parts := [?]int{1, 19, 64, 253, 65, 2, 513, 71}
		for at, k := 0, 0; at < n; k += 1 {
			end := min(n, at + parts[k % len(parts)])
			{
				context.allocator, context.temp_allocator =
					mem.panic_allocator(), mem.panic_allocator()
				audio.process_metered(reference, &c1, want[at:end], false, m1)
				audio.process_live(plan, &c2, got[at:end], full[at:end], {}, playing, m2)
			}
			if !testing.expectf(
				t,
				m1.peaks == m2.peaks,
				"meter mismatch at %d, playing %v",
				at,
				playing,
			) {return}
			at = end
		}
		for s, i in got {
			if !testing.expectf(
				t,
				s == want[i],
				"frame %d %v != %v, playing %v",
				i,
				s,
				want[i],
				playing,
			) {return}
		}
		testing.expect(
			t,
			c2.frame == (plan.frames if playing else 0) && slice.equal(full[:len(input)], input),
		)
		testing.expect(t, got[plan.latency] != {} && got[n - 1] != {})
	}
}

@(test)
live_pause_loop_seek_and_eof :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	music := make([][2]f32, 1000)
	for &s, i in music {s.x = f32(i + 1) / 4096}
	p, root := project(t, live_wave(music))
	defer os.remove_all(root)
	p.patterns[0].length = 40
	p.effects = []model.Effect{{id = "lim", kind = "limiter"}}
	plan, err := audio.compile_live(&p, root, 48000, "source")
	if !testing.expect_value(t, err, "") {return}
	cursor, _ := audio.prepare_cursor(plan)
	levels := new(audio.Levels)
	input, output: [601][2]f32
	for &s, i in input {s.y = -f32(i + 1) / 4096}
	delay := plan.latency
	window := audio.Region{11, 28}
	audio.process_live(plan, &cursor, output[:], input[:], window, true, levels)
	for s, i in output {
		want := music[11 + i % 17]
		if i >= delay {want.y = input[i - delay].y}
		if !testing.expectf(t, s == want, "loop frame %d %v != %v", i, s, want) {return}
	}
	held := cursor.frame
	audio.process_live(plan, &cursor, output[:], input[:], window, false, levels)
	testing.expect_value(t, cursor.frame, held)
	for s, i in output {
		want := [2]f32{}
		if i >= delay {want = input[i - delay]}
		if !testing.expectf(t, s == want, "paused frame %d %v != %v", i, s, want) {return}
	}
	audio.process_live(plan, &cursor, output[:4], nil, window, true, levels)
	testing.expect(t, output[0] == music[held])
	audio.seek(plan, &cursor, 997)
	audio.process_live(plan, &cursor, output[:7], input[:7], {}, true, levels)
	testing.expect(t, cursor.frame == plan.frames && output[2] == music[999] && output[3] == {})
	// Natural EOF stops the transport, retaining queued instrument audio.
	audio.process_live(plan, &cursor, output[:], nil, {}, false, levels)
	testing.expect(
		t,
		cursor.frame == plan.frames &&
		output[delay - 7] == input[0] &&
		output[delay - 1] == input[6],
	)
	audio.seek(plan, &cursor, 457)
	audio.process_live(plan, &cursor, output[:1], nil, {}, true, levels)
	testing.expect(t, output[0] == music[457])
	stale: audio.Cursor
	audio.process_live(plan, &stale, output[:1], input[:1], {}, true, levels)
	testing.expect(t, output[0] == {} && levels.peaks[0] == {})
}

@(test)
live_mixer_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_LIVE_BENCH, false) {return}
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	block := make([][2]f32, 2500)
	for &s, i in block {s = {f32(i % 41) / 128, -f32(i % 29) / 64}}
	p, root := project(t, live_wave(block))
	defer os.remove_all(root)
	p.tracks = []model.Track{{id = "source"}, {id = "aux"}}
	p.routes = []model.Route{{source = "source", destination = "aux", gain_db = -6, send = true}}
	p.effects = []model.Effect {
		{id = "cmp", kind = "compressor", track = "source"},
		{id = "lim", kind = "limiter"},
	}
	for size in ([3]int{64, 256, 1024}) {
		for armed in ([2]bool{false, true}) {
			plan, why := audio.compile_live(&p, root, 48000, "source" if armed else "")
			if !testing.expect_value(t, why, "") {return}
			cursor, _ := audio.prepare_cursor(plan)
			out := make([][2]f32, size)
			levels := new(audio.Levels)
			times: [2000]i64
			checksum: f64
			for i in -200 ..< len(times) {
				start := time.tick_now()
				if armed {
					audio.process_live(
						plan,
						&cursor,
						out,
						block[:size],
						{0, plan.length},
						true,
						levels,
					)
				} else {
					audio.process_metered(plan, &cursor, out, true, levels)
				}
				elapsed := i64(time.tick_since(start))
				if i >= 0 {times[i] = elapsed}
				checksum += f64(abs(out[0].x))
			}
			testing.expect(t, checksum > 0)
			slice.sort(times[:])
			fmt.printfln(
				"frames %d live %v median %d ns p99 %d ns",
				size,
				armed,
				times[1000],
				times[1980],
			)
		}
	}
}
