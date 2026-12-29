package audio_tests

import "../../src/audio"
import "../../src/model"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(test)
prime_and_transfer :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := rack_project(t)
	defer os.remove_all(root)
	effects := p.effects
	previous: audio.Cursor
	for routed in ([2]bool{false, true}) {
		if routed {
			p.effects = []model.Effect {
				effects[0],
				effects[1],
				effects[2],
				{id = "extra", track = "source", kind = "limiter"},
			}
		}
		for track in ([2]string{"", "dry"}) {
			plan, why := audio.compile_live(&p, root, 48000, track)
			if !testing.expect_value(t, why, "") {return}
			fresh, a_err := audio.prepare_cursor(plan)
			reference, b_err := audio.prepare_cursor(plan)
			if !testing.expect(t, a_err == "" && b_err == "") {return}
			testing.expect(t, !audio.prime_cursor(plan, &previous, {}, nil))
			testing.expect(t, !audio.prime_cursor(plan, &fresh, {0, plan.length + 1}, nil))
			previous = fresh
			src: [1025][2]f32
			for &s, i in src {s.y = f32(i + 1) / 16384}
			want, got: [len(src)][2]f32
			m1, m2, worker := new(audio.Levels), new(audio.Levels), new(audio.Levels)
			for window in ([4]audio.Region{{}, {0, 1}, {0, plan.length}, {2, 9}}) {
				for target in ([3]int{0, 3, plan.frames - 1}) {
					audio.seek(plan, &fresh, target)
					audio.seek(plan, &reference, target)
					for meter in ([2]^audio.Levels{m1, worker}) {
						audio.reset_mix(meter)
						audio.preview_mix(meter, plan, 1, {0.21, 0.34})
					}
					ok: bool
					{
						context.allocator, context.temp_allocator =
							mem.panic_allocator(), mem.panic_allocator()
						ok = audio.prime_cursor(plan, &fresh, window, worker)
					}
					start := target
					if window != {} &&
					   (target < window.start || target >= window.end) {start = window.start}
					testing.expect(t, ok && fresh.frame == start && !fresh.reset)
					m2.mix = worker.mix
					for n in ([5]int{1, 31, 256, 1025, 17}) {
						audio.process_live(plan, &reference, want[:n], src[:n], window, true, m1)
						audio.process_live(plan, &fresh, got[:n], src[:n], window, true, m2)
						testing.expect(
							t,
							m1.peaks == m2.peaks &&
							m1.mix == m2.mix &&
							fresh.frame == reference.frame,
						)
						for sample, i in got[:n] {
							if !testing.expectf(
								t,
								sample == want[i],
								"frame %d, target %d, window %v, live=%s",
								i,
								target,
								window,
								track,
							) {return}
						}
					}
				}
			}
		}
	}
}
