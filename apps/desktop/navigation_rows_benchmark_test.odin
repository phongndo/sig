package main

import "../../src/model"
import ws "../../src/workspace"
import "core:fmt"
import vm "core:mem/virtual"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

// Replay a fixed point trace through the full hidden editor. Excludes
// window server timing, hardware input, audio and display synchronization.
@(private)
benchmark_row_motion :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor) {
	p := e.current.project
	p.name = "Scroll"
	p.samples[0].name = "Keys"
	p.tracks = make([]model.Track, 24, context.temp_allocator)
	p.clips = make([]model.Clip, 8 * len(p.tracks), context.temp_allocator)
	for &track, i in p.tracks {
		track.id = fmt.tprintf("track-%d", i)
		track.name = fmt.tprintf("Channel %d", i + 1)
		for j in 0 ..< 8 {
			p.clips[i * 8 + j] = {
				id      = fmt.tprintf("c%d-%d", i, j),
				track   = track.id,
				pattern = "p",
				tick    = j * model.BAR,
			}
		}
	}
	p.patterns[0].name = "Chords"
	p.patterns[0].notes = make([]model.Note, 64, context.temp_allocator)
	for &n, i in p.patterns[0].notes {
		n = {
			id       = fmt.tprint(i),
			sample   = "hat",
			tick     = i / 4 * STEP,
			key      = 42 + i % 4 * 7 + i / 4,
			velocity = 100,
		}
	}
	if !testing.expect_value(t, model.validate(p), "") {return}
	reset_marks(&e.marks, p)
	defer delete(e.marks.patterns)
	defer delete(e.marks.storage)
	reindex(&e.grid, p)
	e.nav = {}
	e.first_track = 0
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.temp_allocator = vm.arena_allocator(&scratch)
	for scale in 1 ..= 2 {
		if !testing.expect(t, configure_snapshot(c, 1440, 900, scale)) {return}
		draw(c, e)
		for panel in ([2]ws.Panel{.Arrangement, .Roll}) {
			r := e.space.geometry.panel_rects[panel]
			if !testing.expect(t, e.space.geometry.visible[panel]) {return}
			axis := &e.nav.tracks if panel == .Arrangement else &e.nav.keys
			initial := axis.motion.offset
			ev := s.MouseWheelEvent {
				mouse_x = f32(r.x + 115),
				mouse_y = f32(r.y + 150),
			}
			samples: [360]i64
			for i in -20 ..< len(samples) {
				free_all(context.temp_allocator)
				j := (i + 20) % 60
				ev.y = -0.85 if j < 30 else 0.85
				ev.integer_y = SCROLL_BEGAN if j % 30 == 0 else SCROLL_CHANGED
				start := time.tick_now()
				navigation_wheel(c, e, ev, {}, .Contact)
				draw(c, e)
				s.FlushRenderer(c.renderer)
				if i >= 0 {samples[i] = time.duration_nanoseconds(time.tick_since(start))}
				if i == -1 && !testing.expect(t, axis.motion.offset > initial + 169) {return}
			}
			percentiles(fmt.tprintf("Software scroll 1440x900 @%dx %v", scale, panel), samples[:])
		}
	}
}
