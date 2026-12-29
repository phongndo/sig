package audio_tests

import "../../src/audio"
import "../../src/model"
import vm "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"

@(private = "file")
Tap_State :: struct {
	frames, calls:            int,
	peak:                     f64,
	stop, cancel_after_block: bool,
}

@(private = "file")
read_tap :: proc(data: rawptr, frames: [][2]f32) {
	s := (^Tap_State)(data)
	s.frames += len(frames)
	s.calls += 1
	for frame in frames {
		s.peak = max(s.peak, abs(f64(frame[0])), abs(f64(frame[1])))
	}
	if s.cancel_after_block {sync.atomic_store(&s.stop, true)}
}

@(test)
offline_float_tap_and_cancellation :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	p, root := project(t, audio.fixture())
	defer os.remove_all(root)
	p.patterns[0].length = 240
	p.effects = []model.Effect{{id = "limit", kind = "limiter"}}
	s: Tap_State
	tap := audio.Offline_Tap {
		data    = &s,
		consume = read_tap,
		stop    = &s.stop,
	}
	start, end := 52, 180
	ref, why := audio.render(&p, root, "", 48000, start_tick = start, end_tick = end)
	if !testing.expect_value(t, why, "") {return}
	stats, err := audio.render(&p, root, "", 48000, start_tick = start, end_tick = end, tap = tap)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, stats, ref)
	testing.expect_value(t, s.frames, (end - start) * 25)
	testing.expect_value(t, s.calls, 4)
	testing.expect_value(t, s.peak, stats.peak)
	testing.expect(t, s.peak > 0)

	// Feed no effect preroll into the tap, including on cancellation.
	s = {
		stop = true,
	}
	_, cancelled := audio.render(
		&p,
		root,
		"",
		48000,
		start_tick = start,
		end_tick = end,
		tap = tap,
	)
	testing.expect_value(t, cancelled, "analysis cancelled")
	testing.expect_value(t, s.calls, 0)

	s = {
		cancel_after_block = true,
	}
	_, midway := audio.render(&p, root, "", 48000, start_tick = start, end_tick = end, tap = tap)
	testing.expect_value(t, midway, "analysis cancelled")
	testing.expect_value(t, s.calls, 1)
	testing.expect_value(t, s.frames, 1024)
}
