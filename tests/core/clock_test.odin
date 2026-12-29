package core_tests

import "../../src/model"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
clock_index_validation :: proc(t: ^testing.T) {
	points := [?]model.Tempo_Point{{1, 80_000, 11}, {2, 140_000, 12}, {3, 190_000, 13}}
	p := model.Project {
		name         = "Clock",
		tempo_milli  = 120_000,
		tempo_points = points[:],
	}
	c := model.clock(&p)
	testing.expect(t, !model.valid_clock(c))
	testing.expect_value(t, model.validate(&p), "invalid or unindexed tempo map")
	invalids := [?]model.Tempo_Point {
		{0, 120_000, 0},
		{1, 120_000, 0},
		{2, 120_000, 0},
		{model.MAX_TICK, 120_000, 0},
		{3, 19_999, 0},
		{3, 400_001, 0},
	}
	for invalid in invalids {
		points[2] = invalid
		before := points
		testing.expect(t, !model.index_tempos(c))
		testing.expect(t, points == before)
	}
	points[2] = {model.MAX_TICK - 1, 20_000, 0}
	testing.expect(t, model.index_tempos(c))
	testing.expect(t, model.valid_clock(c))
	testing.expect_value(t, model.validate(&p), "")
	testing.expect(t, !model.valid_clock({120_001, c.points}))
	points[1].elapsed = max(i128)
	testing.expect(t, !model.valid_clock(c) && model.index_tempos(c) && model.valid_clock(c))
	testing.expect(t, !model.index_tempos({19_999, c.points}))
	many := make([]model.Tempo_Point, model.MAX_TEMPO_POINTS + 1)
	defer delete(many)
	for &pt, i in many {pt = {i + 1, 20_000, 0}}
	testing.expect(t, !model.index_tempos({20_000, many}))
	testing.expect_value(t, many[0].elapsed, i128(0))
	testing.expect_value(t, model.frame(-1, c, 48000), -1)
	testing.expect_value(t, model.frame(model.MAX_TICK + 1, c, 48000), -1)
	testing.expect_value(t, model.frame(0, c, 7999), -1)
	testing.expect_value(t, model.tick_at_frame(-1, c, 48000), -1)
	testing.expect_value(t, model.tick_at_frame(0, c, 192001), -1)
	testing.expect_value(t, model.tempo_at(c, -1), -1)
	testing.expect_value(t, model.tempo_index_at_frame(c, -1, 48000), -1)
}

// Independent exact reference. All tempi here divide 1,200,000. Accumulate
// the rational number of weighted ticks before a single half-up rounding.
@(private = "file")
rational_frame :: proc(c: model.Clock, tick, rate: int) -> int {
	common :: 1_200_000
	prior, milli := 0, c.base_milli
	weighted := i128(0)
	for point in c.points {
		if point.tick > tick {break}
		weighted += i128(point.tick - prior) * i128(common / milli)
		prior, milli = point.tick, point.tempo_milli
	}
	weighted += i128(tick - prior) * i128(common / milli)
	den :: i128(common * model.PPQ)
	return int((weighted * 60_000 * i128(rate) + den / 2) / den)
}

@(test)
clock_rational_boundaries :: proc(t: ^testing.T) {
	c := model.Clock {
		400_000,
		[]model.Tempo_Point {
			{2, 120_000, 0},
			{3, 60_000, 0},
			{7, 400_000, 0},
			{67, 20_000, 0},
			{201, 80_000, 0},
			{202, 240_000, 0},
			{model.MAX_TICK - 1, 300_000, 0},
		},
	}
	testing.expect(t, model.index_tempos(c))
	// First change exactly at 2.5 samples, second at 6 2/3 samples.
	testing.expect_value(t, model.frame(2, c, 8000), 3)
	testing.expect_value(t, model.frame(3, c, 8000), 7)
	for rate in ([?]int{8000, 11025, 44100, 48000, 96000, 192000}) {
		for i in 0 ..= 1024 {
			tick := i if i < 1020 else model.MAX_TICK - (1024 - i)
			expected := rational_frame(c, tick, rate)
			if !testing.expect_value(t, model.frame(tick, c, rate), expected) {return}
			if !testing.expect_value(t, model.tick_at_frame(expected, c, rate), tick) {return}
			if !testing.expect_value(
				t,
				model.tick_at_frame(expected - 1, c, rate),
				tick - 1,
			) {return}
		}
		for pt, i in c.points {
			f := rational_frame(c, pt.tick, rate)
			testing.expect_value(t, model.tempo_index_at_frame(c, f, rate), i)
			testing.expect_value(t, model.tempo_index_at_frame(c, f - 1, rate), i - 1)
			testing.expect_value(t, model.tempo_at(c, pt.tick), pt.tempo_milli)
			testing.expect_value(
				t,
				model.tempo_at(c, pt.tick - 1),
				c.base_milli if i == 0 else c.points[i - 1].tempo_milli,
			)
		}
		testing.expect_value(t, model.tick_at_frame(max(int), c, rate), model.MAX_TICK)
	}
}

@(test)
clock_redundant_points :: proc(t: ^testing.T) {
	points := make([]model.Tempo_Point, model.MAX_TEMPO_POINTS)
	defer delete(points)
	for milli in ([?]int{20_000, 31_113, 120_000, 177_767, 399_999, 400_000}) {
		c := model.Clock{milli, points}
		for &pt, i in points {pt = {1 + i * model.MAX_TICK / len(points), milli, 0}}
		testing.expect(t, model.index_tempos(c) && model.valid_clock(c))
		for rate in ([?]int{8000, 44100, 48000, 192000}) {
			for i in 0 ..= 1024 {
				tick := i * model.MAX_TICK / 1024
				f := model.frame(tick, milli, rate)
				if !testing.expect_value(t, model.frame(tick, c, rate), f) {return}
				if !testing.expect_value(t, model.tick_at_frame(f, c, rate), tick) {return}
				if !testing.expect_value(t, model.tick_at_frame(f - 1, c, rate), tick - 1) {return}
				n := (i * 134699) % model.MAX_AUDIO_FRAMES
				if !testing.expect_value(
					t,
					model.recording_ticks(tick / 2, n, c, rate),
					model.tick_at_frame(n, milli, rate),
				) {return}
			}
		}
	}
}

@(test)
clock_recordings_and_blends :: proc(t: ^testing.T) {
	// At 44.1 kHz 16 ticks last exactly 367.5 frames at 120 BPM. Starting
	// on tick 1 gives an absolute anchor difference of just 367 samples.
	c := model.Clock{120_000, []model.Tempo_Point{{8, 120_000, 0}}}
	testing.expect(t, model.index_tempos(c))
	testing.expect_value(t, model.frame(17, c, 44100) - model.frame(1, c, 44100), 367)
	testing.expect_value(t, model.recording_ticks(1, 367, c, 44100), 15)
	testing.expect_value(t, model.recording_ticks(1, 368, c, 44100), 16)
	testing.expect_value(t, model.recording_ticks(1, 367, {base_milli = 120_000}, 44100), 15)
	c = {120_000, []model.Tempo_Point{{48, 60_000, 0}}}
	testing.expect(t, model.index_tempos(c))
	testing.expect_value(t, model.recording_ticks(24, 1799, c, 48000), 47)
	testing.expect_value(t, model.recording_ticks(24, 1800, c, 48000), 48)
	clip := model.Clip {
		id   = "take",
		tick = 24,
	}
	pattern := model.Pattern {
		length = 48,
		notes  = []model.Note{{sample = "vox", key = 60}},
	}
	a, ok := model.initial_audio_clip(clip, pattern, c, 48000, 1800)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, model.source_at_tick(a, c, 48), 600)
	testing.expect_value(t, model.source_at_tick(a, c, 60), 1200)
	testing.expect_value(t, model.tick_at_source(a, c, 1199), 59)
	testing.expect_value(t, model.tick_at_source(a, c, 1200), 60)
	a.start_frame = 1200
	clip.tick = 60
	testing.expect(t, model.valid_audio_clip(a, clip, pattern, c))
	testing.expect(t, !model.valid_audio_clip(a, clip, pattern, 120_000))
	p := model.Project {
		tempo_milli  = c.base_milli,
		tempo_points = c.points,
		audio_clips  = []model.Audio_Clip{a},
	}
	testing.expect_value(t, model.clip_length(&p, clip, pattern.length), 12)
	b := model.Blend {
		start_tick   = 0,
		end_tick     = 72,
		milliseconds = 24,
	}
	testing.expect(t, model.valid_blend_time(b, c))
	testing.expect(t, !model.valid_blend_time(b, 120_000))
	b.start_tick = 1
	testing.expect(t, !model.valid_blend_time(b, c))
}

@(test)
clock_score_and_render_identity :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p := model.Project {
		name           = "Tempo",
		tempo_milli    = 120_000,
		tracks         = []model.Track{{id = "a", name = "Lead"}},
		plugin_presets = []model.Plugin_Preset {
			{
				"fx",
				"Delay",
				"",
				"clap",
				"dev.sig.fx",
				"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
				80,
			},
			{
				"inst",
				"Instrument",
				"",
				"clap",
				"dev.sig.inst",
				"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
				90,
			},
		},
		samples        = []model.Sample {
			{id = "m", name = "Score", kind = model.SOUND_MIDI, preset = "inst"},
			{id = "k", name = "Keys", kind = model.SOUND_KEYS},
		},
		clips          = []model.Clip{{"c", "a", "p", 42, false}},
		patterns       = []model.Pattern {
			{
				id = "p",
				name = "Part",
				length = 96,
				notes = []model.Note {
					{"n", "m", 8, 55, 104, 40, ""},
					{"s", "k", 24, 60, 80, 60, ""},
				},
			},
		},
	}
	if !testing.expect_value(t, model.validate(&p), "") {return}
	old, err := model.clip_score(&p, 3, "c", "m", false)
	testing.expect(t, err == "" && old.version == 2 && len(old.tempo_points) == 0)
	old_text, issue := json.marshal(old, {})
	testing.expect(t, issue == nil)
	legacy ::
		`{"version":2,"revision":3,"clip":"c","sample":"m","whole_pattern":false,"tempo_milli":120000,` +
		`"start_tick":42,"length":96,"notes":[{"tick":8,"duration":40,"key":55,"velocity":104}],` +
		`"meter":{"numerator":4,"denominator":4}}`
	testing.expect_value(t, string(old_text), legacy)
	dry, msg := model.print_source(&p, "a", "fx")
	hash, why := model.freeze_hash(&p, "a", "m")
	if !testing.expect(t, msg == "" && why == "") {return}
	// Independent SHA-256 over little-endian fields and the per-pattern digest.
	testing.expect_value(
		t,
		hash,
		"acffb05ec581e8b41902dfca585f182cfff1a395e5ab15f75469758d367d7200",
	)
	// Even a redundant point changes the document's rendering identity.
	p.tempo_points = []model.Tempo_Point{{20, 120_000, 0}, {66, 120_000, 0}}
	testing.expect(t, model.index_tempos(model.clock(&p)))
	mapped, pe := model.print_source(&p, "a", "fx")
	h, fe := model.freeze_hash(&p, "a", "m")
	testing.expect(t, pe == "" && fe == "" && dry.sha256 != mapped.sha256 && hash != h)
	testing.expect_value(t, h, "3d9dadcd80c76d2ca56e9966325bf7986076c082dc52d9f65c3b5833d4f871fb")
	score, problem := model.clip_score(&p, 3, "c", "m", false)
	if !testing.expect(
		t,
		problem == "" && score.version == 3 && len(score.tempo_points) == 2,
	) {return}
	p.tempo_points[0].tempo_milli = 80_000
	testing.expect_value(t, score.tempo_points[0].tempo_milli, 120_000)
	_, pe = model.print_source(&p, "a", "fx")
	_, fe = model.freeze_hash(&p, "a", "m")
	testing.expect(t, pe != "" && fe != "")
	raw, json_err := json.marshal(score, {})
	testing.expect(t, json_err == nil && !strings.contains(string(raw), "elapsed"))
	decoded: model.Clip_Score
	if !testing.expect(
		t,
		json.unmarshal(
			raw,
			&decoded,
			.JSON,
			flags = {.Disallow_Unknown_Fields, .Disallow_Integer_Wrap},
		) ==
			nil &&
		len(decoded.tempo_points) == 2,
	) {return}
	testing.expect_value(t, model.validate_score(&decoded), "invalid score tempo map")
	testing.expect(t, model.index_tempos({decoded.tempo_milli, decoded.tempo_points}))
	testing.expect_value(t, model.validate_score(&decoded), "")
	decoded.version = 2
	testing.expect_value(t, model.validate_score(&decoded), "invalid score tempo map")
	score.tempo_points = nil
	testing.expect_value(t, model.validate_score(&score), "invalid score tempo map")
}

@(test)
clock_dense_map :: proc(t: ^testing.T) {
	points := make([]model.Tempo_Point, model.MAX_TEMPO_POINTS)
	defer delete(points)
	for &pt, i in points {pt = {1 + i * model.MAX_TICK / len(points), 20_000 + (i * 19_997) % 380_001, 0}}
	clock := model.Clock{117_500, points}
	if !testing.expect(t, model.index_tempos(clock) && model.valid_clock(clock)) {return}
	// Independent exact sum of 4,097 rational intervals, rounded only at the end.
	testing.expect_value(t, model.frame(model.MAX_TICK, clock, 8000), 3_715_629_817)
	testing.expect_value(t, model.frame(model.MAX_TICK, clock, 44100), 20_482_409_366)
	testing.expect_value(t, model.frame(model.MAX_TICK, clock, 48000), 22_293_778_901)
	testing.expect_value(t, model.frame(model.MAX_TICK, clock, 192000), 89_175_115_605)
	for pt, i in points {
		f := model.frame(pt.tick, clock, 48000)
		if !testing.expect_value(
			t,
			model.tempo_index_at_frame(clock, f - 1, 48000),
			i - 1,
		) {return}
		if !testing.expect_value(t, model.tick_at_frame(f, clock, 48000), pt.tick) {return}
		if !testing.expect_value(t, model.tick_at_frame(f - 1, clock, 48000), pt.tick - 1) {return}
	}
	if !#config(SIG_TEMPO_BENCH, false) {return}
	N :: 100_000
	for c in ([?]model.Clock{{base_milli = clock.base_milli}, clock}) {
		timings: [11]i64
		checksum: int
		for i in -2 ..< len(timings) {
			sum := 0
			start := time.tick_now()
			for j in 0 ..< N {
				tick := (j * 15_485_863) % model.MAX_TICK
				frame := model.frame(tick, c, 48000)
				sum += model.tick_at_frame(frame, c, 48000) - tick
			}
			elapsed := time.tick_since(start)
			if i >= 0 {timings[i] = i64(elapsed) / N}
			checksum += sum
		}
		testing.expect_value(t, checksum, 0)
		slice.sort(timings[:])
		fmt.printfln(
			"Clock %d points 48k, %d seeks per pass (2 warmups, 11 timed), ns per frame+tick min/median/max %d/%d/%d",
			len(c.points),
			N,
			timings[0],
			timings[5],
			timings[10],
		)
	}
}
