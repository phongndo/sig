package main

import "../../src/model"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

@(test)
scrub_drags_on_press_tracks_every_pixel_and_restores_loop :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-scrub-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	e.bars = 4
	dispatch(&e, {op = .Toggle, row = 0, col = 0})
	rev := e.current.revision
	tempo := e.current.project.tempo_milli
	c := Canvas {
		w  = LEFT + PAD + 1024,
		h  = 900,
		mx = LEFT + 65,
		my = LANES - 12,
	}
	if !testing.expect(t, select_section(&e, 0, model.PPQ)) {return}
	original := selection(&e.rt)
	press(&c, &e, {op = .Ruler}, false)
	testing.expect_value(t, display_frame(&e), model.frame(975, tempo, RATE))
	testing.expect(t, selection(&e.rt) == Section{})
	c.mx -= 2
	motion(&c, &e)
	testing.expect_value(t, display_frame(&e), model.frame(945, tempo, RATE))
	testing.expect(t, selection(&e.rt) == original)
	c.mx += 173
	motion(&c, &e)
	key_event(&e, {key = s.K_ESCAPE})
	testing.expect(t, display_frame(&e) == 0 && selection(&e.rt) == original)
	testing.expect(t, !transport_running(&e.rt))
	c.mx = LEFT + 16
	press(&c, &e, {op = .Seek}, false)
	c.mx = c.w + 999
	motion(&c, &e)
	testing.expect_value(t, display_frame(&e), e.current.plan.length - 1)
	c.mx = -200
	motion(&c, &e)
	release(&e)
	testing.expect(t, display_frame(&e) == 0 && selection(&e.rt) == original)

	// Transport stays live. While holding the line, the visible position is
	// the pointer's even after the audio thread has rendered a full block.
	transport_play(&e.rt)
	buf: [128][2]f32
	process(&e.rt, buf[:])
	before := display_frame(&e)
	testing.expect(t, before > 0)
	c.mx = LEFT + 3
	press(&c, &e, {op = .Seek, seek = .Line, col = LEFT}, false)
	testing.expect_value(t, display_frame(&e), before)
	c.mx += 47
	motion(&c, &e)
	process(&e.rt, buf[:])
	testing.expect_value(t, display_frame(&e), model.frame(705, tempo, RATE))
	testing.expect(t, transport_running(&e.rt))
	release(&e)
	testing.expect(t, display_frame(&e) == model.frame(705, tempo, RATE))
	c.mx = LEFT + 256
	press(&c, &e, {op = .Seek, seek = .Piano}, false)
	testing.expect_value(t, display_frame(&e), model.frame(roll_span(&e) / 4, tempo, RATE))
	release(&e)
	c.mx = LEFT + 100
	press(&c, &e, {op = .Seek, seek = .Steps}, false)
	testing.expect_value(t, display_frame(&e), model.frame(STEP, tempo, RATE))
	c.mx = LEFT + 198
	motion(&c, &e)
	release(&e)
	testing.expect_value(t, display_frame(&e), model.frame(3 * STEP, tempo, RATE))
	testing.expect_value(t, e.current.revision, rev)
}

@(test)
scrub_frame_projects_to_pointer_at_arbitrary_zoom :: proc(t: ^testing.T) {
	for tempo in ([3]int{20000, 137531, 400000}) {
		for width in ([4]int{123, 479, 937, 2571}) {
			for span in ([3]int{model.BAR, model.BAR * 8, model.BAR * 64}) {
				first := 123456 * model.BAR
				for x in 0 ..< width {
					d := i128(width) * i128(tempo) * model.PPQ
					n := i128(first) * i128(width) + i128(x) * i128(span)
					f := int((n * 60000 * RATE + d / 2) / d)
					testing.expect_value(t, playhead_x(f, tempo, first, span, width), x)
				}
			}
		}
	}
}
