package audio_tests

import "../../src/audio"
import "../../src/model"
import le "core:encoding/endian"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(test)
preinsert_source :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	raw: [44 + 73 * 2]byte
	header := audio.header(48000, 1, 73)
	copy(raw[:], header[:])
	for i in 0 ..< 73 {le.unchecked_put_u16le(raw[44 + 2 * i:], u16(24576 + i))}
	p, root := project(t, raw[:])
	defer os.remove_all(root)
	p.tracks = []model.Track {
		{id = "other", solo = true},
		{id = "source", gain_db = -12, pan = -1, output_gain_db = -6, muted = true},
	}
	p.effects = []model.Effect {
		{id = "rack", track = "source", kind = "limiter"},
		{id = "master", kind = "limiter"},
	}
	p.automation = []model.Automation_Lane {
		{track = "source", parameter = "gain_db", points = {{0, -80, "step"}}},
	}
	p.routes = []model.Route{{"source", "other", -3, true}}
	p.samples = []model.Sample{p.samples[0], {id = "missing"}}
	p.patterns = []model.Pattern {
		p.patterns[0],
		{id = "unused", length = 48, notes = {{"x", "missing", 0, 60, 127, 0, ""}}},
	}
	p.clips = []model.Clip {
		{"a", "source", "pattern", 1, false},
		{"b", "source", "pattern", 1, false},
		{"c", "source", "pattern", 2, true},
		{"d", "other", "unused", 1200000, false},
	}
	p.audio_clips = []model.Audio_Clip {
		{"a", "pulse", 48000, 73, 1, 5, 5, 68, 4, 4, 5, 68},
		{"b", "pulse", 48000, 73, 1, 5, 5, 68, 4, 4, 5, 68},
	}
	// Two overlapping cuts with independent ramps. Mixer settings,
	// muted clips and the unrelated missing asset must have no effect.
	before := p.tracks[1]
	s, why := audio.open_preinsert_stream(&p, root, "source", 48000)
	if !testing.expect_value(t, why, "") {return}
	testing.expect_value(t, p.tracks[1], before)
	testing.expect_value(t, s.frames, 25 + 63)
	left, right: [129]f32
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		assert(audio.read_track_stream(s, {left[:27], right[:27]}))
		assert(audio.read_track_stream(s, {left[27:], right[27:]}))
	}
	for x, i in left {
		want: f32
		j := i - 25
		if j >= 0 && j < 63 {
			u := f32(min(j, 62 - j, 4)) / 4
			want = f32(24576 + 5 + j) / 16384 * (u * u * (3 - 2 * u))
		}
		if !testing.expectf(t, x == want && right[i] == want, "frame %d", i) {return}
	}
	for send in ([2]bool{false, true}) {
		p.routes[0] = {"other", "source", -6, send}
		_, why = audio.open_preinsert_stream(&p, root, "source", 48000)
		testing.expect_value(t, why, "choose a source track without incoming routes")
	}
	p.routes = nil
	p.clips[0].muted, p.clips[1].muted = true, true
	_, why = audio.open_preinsert_stream(&p, root, "source", 48000)
	testing.expect_value(t, why, "no unmuted audio on this source track")
	p.clips[2].muted, p.clips[2].tick = false, 1200000
	_, why = audio.open_preinsert_stream(&p, root, "source", 48000)
	testing.expect_value(t, why, "source track exceeds 10 minutes")
}

@(test)
preinsert_keys_release :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, root := project(t, audio.fixture())
	defer os.remove_all(root)
	p.samples[0].kind = model.SOUND_KEYS
	p.patterns[0].length, p.patterns[0].notes[0].duration = 36, 12
	p.patterns[0].expression = []model.Expression_Event{{"pedal", "sustain", "before", 8, 127}}
	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, plan.frames, 900)
	p.tracks[0].pan = 1
	s, why := audio.open_preinsert_stream(&p, root, "source", 48000)
	if !testing.expect_value(t, why, "") ||
	   !testing.expect_value(t, s.frames, plan.frames) {return}
	ref := make([][2]f32, plan.frames)
	cur: audio.Cursor
	audio.process(plan, &cur, ref, false)
	left, right := make([]f32, s.frames), make([]f32, s.frames)
	testing.expect(t, audio.read_track_stream(s, {left, right}))
	for x, i in ref {
		if !testing.expectf(t, x == [2]f32{left[i], right[i]}, "frame %d", i) {return}
	}
}
