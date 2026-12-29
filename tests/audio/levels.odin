package audio_tests

import "../../src/audio"
import "../../src/model"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(test)
post_fader_levels :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := project(t, audio.fixture())
	defer os.remove_all(root)
	p.tracks = []model.Track{{id = "source", pan = -0.5}, {id = "right", pan = 1}}
	p.clips = []model.Clip {
		{"a", "source", "pattern", 0, false},
		{"b", "source", "pattern", 0, false},
		{"c", "right", "pattern", 0, false},
	}
	plan, why := audio.compile(&p, root, 48000)
	if !testing.expect(t, why == "", why) {return}
	levels := new(audio.Levels)
	reference, metered: audio.Cursor
	out_a, out_b: [4097][2]f32
	for n in ([7]int{1, 17, 64, 128, 511, 1025, 4097}) {
		audio.process(plan, &reference, out_a[:n], true)
		audio.process_metered(plan, &metered, out_b[:n], true, levels)
		for i in 0 ..< n {testing.expect(t, out_a[i] == out_b[i])}
		if n == 1 {
			testing.expect(t, levels.peaks[0] == [2]f32{1, 0.5})
			testing.expect(t, levels.peaks[1] == [2]f32{0, 0.5})
		}
		testing.expect_value(t, reference.frame, metered.frame)
	}
	audio.seek(plan, &metered, plan.frames)
	audio.process_metered(plan, &metered, out_b[:], false, levels)
	testing.expect(t, levels.peaks[0] == [2]f32{} && levels.peaks[1] == [2]f32{})
}
