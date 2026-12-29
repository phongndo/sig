package core_tests

import "../../src/model"
import "core:mem"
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
