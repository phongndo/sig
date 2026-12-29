package audio_tests

import "../../src/audio"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

// Compare complete and partial laps against one frame per call. The gain
// and pan curves repeat each lap. A preview ramp continues across laps.
@(test)
region_repeated_laps :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := automation_song(t, 48000)
	defer os.remove_all(root)
	plan, err := audio.compile(&p, root, 48000)
	if !testing.expect_value(t, err, "") {return}
	for span in ([4]int{1, 7, 17, 65}) {
		for preview in ([2]bool{false, true}) {
			region := audio.Region{93, 93 + span}
			ref, fast: audio.Cursor
			m, n := new(audio.Levels), new(audio.Levels)
			audio.seek(plan, &ref, region.start + span / 2)
			fast = ref
			if preview {
				audio.preview_mix(m, plan, 0, {0.8, 0.2})
				audio.preview_mix(n, plan, 0, {0.8, 0.2})
			}
			want, got: [257][2]f32
			peaks: [audio.METER_TRACKS][2]f32
			{
				context.allocator, context.temp_allocator =
					mem.panic_allocator(), mem.panic_allocator()
				for _, i in want {
					audio.process_region(plan, &ref, want[i:i + 1], region, m)
					for &peak, k in peaks {
						peak.x = max(peak.x, m.peaks[k].x)
						peak.y = max(peak.y, m.peaks[k].y)
					}
				}
				audio.process_region(plan, &fast, got[:], region, n)
			}
			testing.expect(t, got == want && got[0] != {})
			testing.expect(t, ref == fast && n.peaks == peaks && n.mix == m.mix)
		}
	}
}
