package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:slice"
import "core:testing"
import "core:time"

@(test)
keys_bend_benchmark :: proc(t: ^testing.T) {
	if !#config(SIG_KEYS_BENCH, false) {return}
	for rate in ([3]int{48000, 192000, 8000}) {
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		p := keys_song(64)
		p.tracks[0].gain_db = -24
		if rate == 8000 {p.tempo_milli = 400000}
		part := &p.patterns[0]
		for &n, i in part.notes {n.key, n.velocity = 32 + i, 64 + i}
		for stride in ([2]int{24, 1}) {
			part.expression = make([]model.Expression_Event, part.length / stride)
			for &e, i in part.expression {
				e = {fmt.aprintf("b%d", i), "bend", "before", i * stride, (i * 7411) % 16384}
			}
			benchmark_keys(t, &p, rate, "sparse" if stride == 24 else "dense")
		}
	}
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := keys_song()
	p.tempo_milli = 117543
	part := &p.patterns[0]
	part.length = model.MAX_EXPRESSION_EVENTS + 1
	part.notes[0].duration = part.length
	part.expression = make([]model.Expression_Event, model.MAX_EXPRESSION_EVENTS)
	for &e, i in part.expression {e = {fmt.aprintf("b%d", i), "bend", "attack", i + 1, (i * 123) % 16384}}
	p.clips = make([]model.Clip, model.MAX_CLIPS)
	for &c, i in p.clips {c = {fmt.aprintf("c%d", i), "src", "p", i * part.length, false}}
	if !testing.expect_value(t, model.validate(&p), "") {return}
	start := time.tick_now()
	plan, why := audio.compile(&p, "", 44100)
	elapsed := time.tick_since(start)
	testing.expect(t, why == "" && plan.voices == 1)
	fmt.printfln("Keys bend compile 4096 points x 2048 clips: %v", elapsed)
}

// Independent unit-velocity reference. Integrate in 128 bits, use actual
// sine rather than the instrument's lookup table and evaluate the envelope
// in seconds. The clock follows pitch, envelope and release follow age.
@(private = "file")
bend_reference :: proc(key, rate, age, left, fade: int, elapsed: u128, ratio: f64) -> [2]f32 {
	t := f64(age) / f64(rate)
	amp := min(1.0, 660 * t)
	amp = amp * amp * (3 - 2 * amp)
	if left <= fade {
		r := f64(left) / f64(fade + 1)
		amp *= r * r * (3 - 2 * r)
	}
	decay := (0.65 + f64(key) / 100) * 0.8
	body := 0.16 + 0.84 / math.pow(1 + t * decay, 2)
	bark := 0.08 / math.pow(1 + t * (3 + decay), 2)
	tine := 0.074 / math.pow(1 + t * 10, 2)
	base := 440 * math.pow(2, f64(key - 69) / 12) / f64(rate)
	parts: [6]f64
	for multiple, i in ([6]f64{1, 0.9989, 1.0013, 2.001, 3.005, 6.82}) {
		f := base * multiple * ratio
		if f >= 0.47 {continue}
		step := u128(base * multiple * 4294967296 + 0.5)
		angle := f64(u32((elapsed * step) >> 32)) * (2 * math.PI / 4294967296)
		parts[i] = 0.25 * min(1.0, (0.47 - f) / 0.09) * math.sin(angle)
	}
	x :=
		0.21 * body * parts[0] +
		(0.014 * body + bark) * parts[3] +
		0.56 * bark * parts[4] +
		tine * parts[5]
	return {f32(amp * (x + 0.045 * body * parts[1])), f32(amp * (x + 0.045 * body * parts[2]))}
}

@(test)
keys_bend_exact_frames :: proc(t: ^testing.T) {
	for rate in ([4]int{8000, 44100, 48000, 192000}) {
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		p := keys_song()
		p.tempo_milli = 117543
		p.clips = {{"late", "src", "p", 140, false}, {"early", "src", "p", 19, false}}
		part := &p.patterns[0]
		part.length = 121
		n := &part.notes[0]
		n.tick, n.key, n.duration = 7, 69, 20
		// Unsorted points, tied writes in several phases, one before the
		// first attack. The pedal also holds bends beyond the key release.
		part.expression = {
			{"low", "bend", "after", 40, 0},
			{"at", "bend", "attack", 40, 16383},
			{"a", "bend", "before", 0, 16383},
			{"b", "bend", "before", 13, 8192},
			{"c", "bend", "before", 23, 0},
			{"d", "bend", "attack", 31, 8192},
			{"old", "bend", "before", 53, 8192},
			{"new", "bend", "before", 53, 16383},
			{"mid", "bend", "after", 77, 12288},
			{"n", "bend", "attack", 85, 8192},
			{"m", "bend", "before", 93, 4096},
			{"w", "bend", "before", 99, 16383},
			{"center", "bend", "before", 107, 8192},
			{"ignored", "bend", "before", 121, 0},
			{"hold", "sustain", "before", 27, 127},
		}
		if !testing.expect_value(t, model.validate(&p), "") {return}
		plan, why := audio.compile(&p, "", rate)
		if !testing.expect_value(t, why, "") {return}
		for &e in part.expression {e = {}}
		pcm := make([][2]f32, plan.frames)
		actual := make([][2]f32, plan.frames)
		meter := new(audio.Levels)
		varied := [?]int{407, 3, 1, 19, 63, 128, 1031}
		cursor: audio.Cursor
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			audio.process(plan, &cursor, pcm, false)
			for at, j := 0, 0; at < len(pcm); j += 1 {
				end := min(at + varied[j % len(varied)], len(pcm))
				audio.seek(plan, &cursor, at)
				audio.process_metered(plan, &cursor, actual[at:end], false, meter)
				at = end
			}
		}
		testing.expect(t, slice.equal(pcm, actual))
		for clip in p.clips {
			// Independent golden span list, each boundary rounded from
			// absolute ticks. Never carry phase to the next placement.
			ticks := [?]int{7, 13, 23, 31, 40, 53, 77, 85, 93, 99, 107, 121}
			steps := [?]f64{2, 0, -2, 0, -2, 2, 8192.0 / 8191, 0, -1, 2, 0}
			start := model.frame(clip.tick + 7, p.tempo_milli, rate)
			stop := model.frame(clip.tick + 121, p.tempo_milli, rate)
			fade := min(rate * 5 / 1000, (stop - start) / 2)
			clock: u128
			for semis, j in steps {
				ratio := math.pow(2, semis / 12)
				from := model.frame(clip.tick + ticks[j], p.tempo_milli, rate)
				to := model.frame(clip.tick + ticks[j + 1], p.tempo_milli, rate)
				for i in from ..< to {
					expected := bend_reference(69, rate, i - start, stop - i, fade, clock, ratio)
					err := pcm[i] - expected
					if !testing.expectf(
						t,
						max(abs(err.x), abs(err.y)) < 0.0000003,
						"%d Hz at %d got %v expected %v",
						rate,
						i,
						pcm[i],
						expected,
					) {return}
					clock += u128(ratio * 4294967296 + 0.5)
				}
			}
		}
	}
}

// Force repeated Q32.32 clock wraps, including offsets beyond 32 bits and
// a wheel return to center. Use unwrapped 128-bit phase as the oracle.
@(test)
keys_bend_long_hold :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := keys_song()
	rate := 192000
	p.tempo_milli = 20000
	part := &p.patterns[0]
	part.length = model.MAX_TICK
	part.notes[0].duration = model.MAX_TICK
	change := model.MAX_TICK / 3
	part.expression = {
		{"up", "bend", "before", 0, 16383},
		{"center", "bend", "before", change, 8192},
	}
	plan, why := audio.compile(&p, "", rate)
	if !testing.expect_value(t, why, "") {return}
	high := math.pow(2, 2.0 / 12)
	speed := u128(high * 4294967296 + 0.5)
	wrap := int((u128(1) << 64) / speed)
	middle := model.frame(change, p.tempo_milli, rate)
	for at in ([5]int{wrap, 1 << 32, 11 * wrap, middle, plan.frames - 64}) {
		cursor: audio.Cursor
		probe: [128][2]f32
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			audio.seek(plan, &cursor, at - 64)
			audio.process(plan, &cursor, probe[:], false)
		}
		for s, j in probe {
			i := at - 64 + j
			ratio := high if i < middle else 1.0
			clock := u128(min(i, middle)) * speed + (u128(max(i - middle, 0)) << 32)
			want := bend_reference(69, rate, i, plan.frames - i, rate / 200, clock, ratio)
			err := s - want
			if !testing.expectf(
				t,
				max(abs(err.x), abs(err.y)) < 0.0000003,
				"long hold at %d: got %v expected %v",
				i,
				s,
				want,
			) {return}
		}
	}
}

@(test)
keys_bend_bandlimit_and_neutral :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := keys_song()
	part := &p.patterns[0]
	for key in ([3]int{69, 105, 107}) {
		// At 8 kHz key 107 is ordinarily silent. Down two semitones it
		// falls inside the rolloff. The inverse bend silences key 105.
		part.notes[0].key = key
		want, neutral, moved: [8000][2]f32
		for events, i in ([][]model.Expression_Event{nil, {{"ignored", "bend", "before", 0, 0}, {"center", "bend", "attack", 0, 8192}, {"again", "bend", "after", 480, 8192}, {"pressure", "pressure", "before", 1200, 127}}, {{"down", "bend", "before", 480, 0}, {"up", "bend", "before", 960, 16383}, {"reset", "bend", "before", 1440, 8192}}}) {
			part.expression = events
			plan, why := audio.compile(&p, "", 8000)
			if !testing.expect_value(t, why, "") {return}
			cursor: audio.Cursor
			dst := [3][][2]f32{want[:], neutral[:], moved[:]}
			audio.process(plan, &cursor, dst[i], false)
		}
		testing.expect(
			t,
			slice.equal(want[:], neutral[:]) && slice.equal(want[:2000], moved[:2000]),
		)
		testing.expect(t, !slice.equal(want[2000:4000], moved[2000:4000]))
		if key == 69 {
			// The phase at a change is continuous. The new speed affects
			// the interval from that sample to the next.
			testing.expect(t, moved[2000] == want[2000] && moved[2001] != want[2001])
		} else {
			for s in moved[4000:6000] {if !testing.expect(t, s == {}) {return}}
			if key == 107 {for s in want {if !testing.expect(t, s == {}) {return}}}
		}
	}
}

@(test)
keys_bend_dense_loop :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p := keys_song(audio.MAX_VOICES)
	p.tempo_milli = 400000
	part := &p.patterns[0]
	part.length = model.MAX_EXPRESSION_EVENTS
	part.expression = make([]model.Expression_Event, part.length)
	for &e, i in part.expression {e = {fmt.aprintf("e%d", i), "bend", "before", i, (i * 7573) % 16384}}
	for &n, i in part.notes {n.tick, n.duration, n.key, n.velocity = i, part.length - i, i, 96}
	p.tracks[0].gain_db = -24
	if !testing.expect_value(t, model.validate(&p), "") {return}
	plan, why := audio.compile(&p, "", 8000)
	if !testing.expect(t, why == "" && plan.voices == audio.MAX_VOICES) {return}
	// At the minimum separation between bend points (1.25 frames),
	// wrap a live pan ramp through thousands of changes and every key.
	meter := new(audio.Levels)
	region, err := audio.region(plan, 1403, 1590)
	if !testing.expect_value(t, err, "") {return}
	width := region.end - region.start
	pcm := make([][2]f32, plan.frames)
	out := make([][2]f32, width * 3)
	cursor: audio.Cursor
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		audio.process(plan, &cursor, pcm, false)
		audio.preview_mix(meter, plan, 0, {0, plan.balances[0].y})
		audio.process_region(plan, &cursor, out, region, meter)
	}
	peak: f32
	for s, i in out {
		want := pcm[region.start + i % width]
		peak = max(peak, abs(s.y))
		if !testing.expect(t, s.y == want.y && (i < 40 || s.x == 0)) {return}
	}
	testing.expect(t, peak > 0)
}
