package core_tests

import "../../src/model"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:testing"

// Embedders may validate many immutable views without a per-request arena.
// Success and early exits must both release local indexes.
@(test)
validation_scratch :: proc(t: ^testing.T) {
	p := model.Project {
		name           = "Embedded",
		tempo_milli    = 120000,
		tracks         = []model.Track{{id = "a", name = "Audio"}, {id = "b", name = "Room"}},
		samples        = []model.Sample{{id = "s", name = "Recording"}},
		patterns       = []model.Pattern {
			{
				"p",
				"Source",
				model.PPQ,
				[]model.Note{{id = "n", sample = "s", key = 60, velocity = 100}},
				nil,
			},
		},
		clips          = []model.Clip{{id = "c", track = "a", pattern = "p"}},
		plugin_presets = []model.Plugin_Preset {
			{
				"warm",
				"Warm",
				"",
				"clap",
				"test.piano",
				"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
				100,
			},
		},
	}
	a, ok := model.initial_audio_clip(p.clips[0], p.patterns[0], p.tempo_milli, 48000, 24000)
	if !testing.expect(t, ok) {return}
	p.audio_clips = []model.Audio_Clip{a}

	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	for i in 0 ..< 4 {
		switch i {
		case 1:
			p.plugin_presets[0].format = "invalid"
		case 2:
			p.clips[0].track = "gone"
		case 3:
			p.tracks[1].id = "a"
		}
		why: string
		{
			context.allocator = mem.tracking_allocator(&tracker)
			why = model.validate(&p)
		}
		testing.expect_value(t, why == "", i == 0)
		testing.expect_value(t, tracker.current_memory_allocated, 0)
	}
}

@(test)
dense_validation_scratch :: proc(t: ^testing.T) {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)

	// The caller owns the score in a separate arena. Indexes built while
	// validating it may borrow IDs but must not survive the call.
	score: vm.Arena
	defer vm.arena_destroy(&score)
	context.allocator = vm.arena_allocator(&score)
	samples := make([]model.Sample, model.MAX_ITEMS)
	for &s, i in samples {s = {
			id   = fmt.aprintf("%064x", i),
			name = "Source",
		}}
	notes := make([]model.Note, model.MAX_NOTES)
	for &n, i in notes {
		n = {fmt.aprintf("m%d", i), samples[i % len(samples)].id, i, 60, 127, 1, ""}
	}
	p := model.Project {
		name        = "Take",
		tempo_milli = 120000,
		samples     = samples,
		patterns    = []model.Pattern{{"p", "Part", len(notes), notes, nil}},
	}

	for i in 0 ..< 3 {
		if i == 1 {notes[len(notes) - 1].sample = "missing"}
		if i == 2 {samples[len(samples) - 1].id = samples[0].id}
		why: string
		{
			context.allocator = mem.tracking_allocator(&tracker)
			why = model.validate(&p)
		}
		expected := [?]string {
			"",
			"note refers to missing sample",
			"invalid or duplicate entity ID",
		}
		testing.expect_value(t, why, expected[i])
		testing.expect_value(t, tracker.current_memory_allocated, 0)
	}
}
