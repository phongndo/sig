package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"

// Simulate a zero-latency external effect over the transport in irregular
// blocks. Delay and tail compensation here belong to the native graph.
@(private)
returned_signal :: proc(
	t: ^testing.T,
	p: ^model.Project,
	root, track: string,
	rate: int,
	gain: f32,
	impulse_tail := 0,
	preinsert := false,
) -> [][2]f32 {
	s: ^audio.Track_Stream
	why: string
	if preinsert {
		s, why = audio.open_preinsert_stream(p, root, track, rate, in_mix = true)
	} else {s, why = audio.open_track_stream(p, root, track, rate, true)}
	if !testing.expect_value(t, why, "") {return nil}
	m, issue := audio.open_track_mix(s, impulse_tail)
	if !testing.expect_value(t, issue, "") {return nil}
	testing.expect_value(t, m.frames, s.frames + impulse_tail + m.tail)
	pcm := make([][2]f32, m.frames + m.latency)
	wet, mix: [2][1024]f32
	sizes := [?]int{1, 2, 31, 64, 3, 71, 128, 511, 1024, 7}
	for at, turn := 0, 0; at < len(pcm); turn += 1 {
		n := min(sizes[turn % len(sizes)], len(pcm) - at)
		input := [2][]f32{wet[0][:n], wet[1][:n]}
		output := [2][]f32{mix[0][:n], mix[1][:n]}
		ok: bool
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			ok = audio.read_track_stream(s, input)
			for i in 0 ..< n {
				for ch in 0 ..< 2 {input[ch][i] *= gain}
				if impulse_tail > 0 && at + i == s.frames + impulse_tail - 1 {
					input[0][i] = 0.125
				}
			}
			ok = ok && audio.process_track_mix(m, input, output)
		}
		if !testing.expectf(t, ok, "%s at %d", track, at) {return nil}
		for &v, i in pcm[at:at + n] {v = {output[0][i], output[1][i]}}
		at += n
	}
	for v in pcm[:m.latency] {
		if !testing.expect(t, v == {}) {return nil}
	}
	one := [2][]f32{wet[0][:1], wet[1][:1]}
	testing.expect(t, !audio.process_track_mix(m, one, one))
	return pcm[m.latency:]
}

@(test)
track_mix_path_alignment :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root := rack_project(t)
	defer os.remove_all(root)
	p.effects = []model.Effect {
		p.effects[0],
		p.effects[1],
		p.effects[2],
		{
			id = "look_source",
			track = "source",
			kind = "limiter",
			parameters = []model.Parameter{{"lookahead_ms", 1}},
		},
		{
			id = "look_verb",
			track = "verb",
			kind = "limiter",
			parameters = []model.Parameter{{"lookahead_ms", 2}, {"true_peak", 1}},
		},
		{id = "look_dry", track = "dry", kind = "limiter"},
	}
	// Local + inherited latency, wet + dry, and an unrelated track. Source
	// replacement feeds both the main route and the convolver send once.
	for id in ([?]string{"source", "dry", "verb"}) {
		y := returned_signal(t, &p, root, id, 48000, 1)
		if !testing.expect(t, len(y) >= 9049) {return}
		for sample, i in y {
			expected: [2]f32
			switch i {
			case 0:
				expected = {0.125, 0.5}
			case 48:
				expected = {0.0078125, 0}
			case 9048:
				expected = {0.03125, 0}
			}
			if !testing.expectf(
				t,
				rack_close(sample, expected),
				"%s[%d] = %v, expected %v",
				id,
				i,
				sample,
				expected,
			) {return}
		}
	}
	silent := returned_signal(t, &p, root, "source", 48000, 0)
	if !testing.expect(t, len(silent) >= 9049) {return}
	for sample, i in silent {
		want := [2]f32{0, 0.5} if i == 0 else [2]f32{}
		if !testing.expectf(
			t,
			rack_close(sample, want),
			"unexpected dry leak %d: %v",
			i,
			sample,
		) {return}
	}
	// Last frame of the effect tail must still excite the reverb.
	end := returned_signal(t, &p, root, "source", 48000, 0, 19)
	if !testing.expect_value(t, len(end), 9049 + 19 + 9048) {return}
	testing.expect(t, rack_close(end[9049 + 18], {0.125, 0}))
	testing.expect(t, rack_close(end[len(end) - 1], {0.03125, 0}))
}

@(test)
track_mix_unity_and_solo :: proc(t: ^testing.T) {
	for rate in ([?]int{11025, 44100, 48000, 96000}) {
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		p, root := automation_song(t, rate)
		defer os.remove_all(root)
		p.tracks = []model.Track {
			p.tracks[0],
			{id = "group", gain_db = 3, pan = 0.1},
			{id = "sum", gain_db = 2},
		}
		p.tracks[0].solo = true
		p.tracks[0].output_gain_db = -3
		p.tracks[1].output_gain_db = -9
		p.routes = []model.Route {
			{source = "source", destination = "group"},
			{source = "group", destination = "sum", send = true, gain_db = -11},
			{source = "source", destination = "sum", send = true, gain_db = -6},
		}
		fx := []model.Effect {
			{id = "main", kind = "limiter", parameters = []model.Parameter{{"true_peak", 1}}},
			{
				id = "src",
				kind = "limiter",
				track = "source",
				parameters = []model.Parameter{{"lookahead_ms", 1}},
			},
			{
				id = "bus",
				kind = "limiter",
				track = "sum",
				parameters = []model.Parameter{{"lookahead_ms", 2}},
			},
		}
		for count in 0 ..= len(fx) {
			p.effects = fx[:count]
			plan, why := audio.compile(&p, root, rate)
			if !testing.expect_value(t, why, "") {return}
			want := make([][2]f32, plan.frames)
			cursor, issue := audio.prepare_cursor(plan)
			if !testing.expect_value(t, issue, "") {return}
			audio.process(plan, &cursor, want, false)
			for tr in p.tracks {
				got := returned_signal(t, &p, root, tr.id, rate, 1)
				if !testing.expect_value(t, len(got), len(want)) {return}
				for sample, i in got {
					if sample != want[i] {
						testing.expectf(
							t,
							false,
							"%d Hz %s %d FX [%d] = %v, expected %v",
							rate,
							tr.id,
							count,
							i,
							sample,
							want[i],
						)
						return
					}
				}
			}
		}
	}
}

@(test)
track_mix_invalid_return :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root := automation_song(t, 48000)
	defer os.remove_all(root)
	plain, err := audio.open_track_stream(&p, root, "source", 48000)
	if !testing.expect_value(t, err, "") {return}
	_, err = audio.open_track_mix(plain, 0)
	testing.expect(t, err != "")
	s, issue := audio.open_track_stream(&p, root, "source", 48000, true)
	if !testing.expect_value(t, issue, "") {return}
	for tail in ([?]int{-1, 480001}) {
		bad, why := audio.open_track_mix(s, tail)
		testing.expect(t, bad == nil && why != "")
	}
	m, why := audio.open_track_mix(s, 0)
	if !testing.expect_value(t, why, "") {return}
	samples := [2]f32{1, math.nan_f32()}
	out: [2]f32
	testing.expect(t, !audio.process_track_mix(m, {samples[:1], samples[:]}, {out[:1], out[1:]}))
	testing.expect(t, !audio.process_track_mix(m, {samples[:1], samples[1:]}, {out[:1], out[1:]}))
}

// Compare the source of both modes with an independent unpruned native
// stem before Master, including the last partial tile and silence at EOF.
@(private = "file")
check_tap :: proc(t: ^testing.T, p: ^model.Project, root, id: string) {
	view := p^
	view.effects = slice.clone(p.effects)
	for &fx in view.effects {if fx.track == "" {fx.bypassed = true}}
	full, why := audio.compile(&view, root, 48000)
	if !testing.expect_value(t, why, "") {return}
	row := model.index(p.tracks, id)
	for in_mix in ([2]bool{false, true}) {
		s, err := audio.open_track_stream(p, root, id, 48000, in_mix)
		if !testing.expect_value(t, err, "") {return}
		testing.expect_value(t, s.frames, full.frames)
		testing.expect_value(t, s.plan.latency, full.latency)
		testing.expect(t, s.plan.voices < full.voices)
		if in_mix {
			m, opening := audio.open_track_mix(s, 0)
			if !testing.expect_value(t, opening, "") {return}
			testing.expect(t, m.plan.voices < full.voices)
			if len(p.routes) > 0 {
				shared := model.index(p.tracks, "source")
				exclusive := model.index(p.tracks, "exclusive")
				testing.expect(t, audio.routed_bus_active(s.plan, exclusive))
				testing.expect(t, !audio.routed_bus_active(m.plan, exclusive))
				testing.expect(t, audio.routed_bus_active(s.plan, shared))
				testing.expect(t, audio.routed_bus_active(m.plan, shared))
			}
			// A second return may discover a different tail. Its duration
			// and cursor must be independent of the first one.
			second, issue := audio.open_track_mix(s, 71)
			if !testing.expect_value(t, issue, "") {return}
			testing.expect_value(t, second.frames, m.frames + 71)
			testing.expect_value(t, m.plan.frames, m.frames + m.latency)
			testing.expect(t, m.cursor.inserts != second.cursor.inserts)
		}
		c, issue := audio.prepare_cursor(full)
		if !testing.expect_value(t, issue, "") {return}
		levels := new(audio.Levels)
		out: [audio.TILE][2]f32
		tap: [2][audio.TILE]f32
		for at := 0; at < full.frames + audio.TILE; {
			n := 1 + at * 17 % audio.TILE
			levels.buses[row] = {}
			audio.process_metered(full, &c, out[:n], false, levels)
			if !testing.expect(t, audio.read_track_stream(s, {tap[0][:n], tap[1][:n]})) {return}
			for want, i in levels.buses[row][:n] {
				got := [2]f32{tap[0][i], tap[1][i]}
				if got != want {
					testing.expectf(
						t,
						false,
						"%s tap at %d: %v, expected %v",
						id,
						at + i,
						got,
						want,
					)
					return
				}
			}
			at += n
		}
	}
}

@(test)
track_split_shared_sends :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := automation_song(t, 48000)
	defer os.remove_all(root)
	p.tracks = []model.Track {
		{id = "focus"},
		p.tracks[0],
		{id = "exclusive", gain_db = -5},
		{id = "other", pan = -0.4},
		{id = "room"},
		{id = "mid", gain_db = -2},
	}
	// The same voice lanes hold different tracks after the gap.
	p.clips = []model.Clip {
		{"a", "source", "pattern", 0, false},
		{"b", "exclusive", "pattern", 0, false},
		{"c", "other", "pattern", 0, false},
		{"d", "focus", "pattern", 0, false},
		{"e", "room", "pattern", 0, false},
		{"f", "other", "pattern", 151, false},
		{"g", "source", "pattern", 151, false},
		{"h", "exclusive", "pattern", 151, false},
	}
	curves := p.automation
	p.automation = nil
	check_tap(t, &p, root, "focus")
	p.automation = curves
	p.tracks[0].output_gain_db = -4
	p.tracks[1].output_gain_db = -1
	p.tracks[4].output_gain_db = -3
	p.tracks[5].output_gain_db = -3
	p.routes = []model.Route {
		{"exclusive", "mid", 0, false},
		{"mid", "focus", 0, false},
		{"source", "focus", 0, false},
		{"source", "room", -6, true},
		{"other", "room", -2, true},
		{"focus", "room", -5, true},
	}
	effects := []model.Effect {
		{
			id = "a",
			kind = "limiter",
			track = "source",
			parameters = []model.Parameter{{"lookahead_ms", 1}},
		},
		{id = "b", kind = "limiter", track = "exclusive"},
		{
			id = "c",
			kind = "limiter",
			track = "focus",
			parameters = []model.Parameter{{"lookahead_ms", 2}},
		},
		{id = "d", kind = "limiter", track = "room"},
		{id = "e", kind = "limiter", parameters = []model.Parameter{{"true_peak", 1}}},
	}
	for count in ([2]int{0, len(effects)}) {
		p.effects = effects[:count]
		check_tap(t, &p, root, "focus")
		for gain in ([2]f32{1, 0.5}) {
			got := returned_signal(t, &p, root, "focus", 48000, gain)
			// An exact halving of this post-fader return must equal a
			// fader change in the complete mix, even on the parallel send.
			p.tracks[0].gain_db = 20 * math.log10(f64(gain))
			full, why := audio.compile(&p, root, 48000)
			p.tracks[0].gain_db = 0
			if !testing.expect_value(t, why, "") {return}
			if !testing.expect_value(t, len(got), full.frames) {return}
			want := make([][2]f32, full.frames)
			c, issue := audio.prepare_cursor(full)
			if !testing.expect_value(t, issue, "") {return}
			audio.process(full, &c, want, false)
			for sample, i in got {
				if sample != want[i] {
					testing.expectf(
						t,
						false,
						"%d effects gain %v at %d: %v, expected %v",
						count,
						gain,
						i,
						sample,
						want[i],
					)
					return
				}
			}
		}
	}
}
