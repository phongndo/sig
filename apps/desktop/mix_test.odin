package main

import "../../src/audio"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

// The null driver and this test call exactly the same render path as the device.
@(test)
mix_live_then_commit :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-mix-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	e.view = .Mixer
	e.bars = 4
	dispatch(&e, {op = .Toggle, row = 0, col = 0})
	c := Canvas {
		w = 1440,
		h = 900,
	}
	before := e.current
	rev := before.revision
	variation, reference: [257][2]f32
	cursor: audio.Cursor
	transport_play(&e.rt)
	process(&e.rt, variation[:])
	audio.process(before.plan, &cursor, reference[:], true)
	testing.expect(t, variation == reference)
	press(&c, &e, {op = .Pan, row = 0, delta = 100}, false)
	process(&e.rt, variation[:])
	audio.process(before.plan, &cursor, reference[:], true)
	testing.expect_value(t, e.current.revision, rev)
	testing.expect_value(t, e.current.project.tracks[0].pan, 0.0)
	for value, i in variation {
		testing.expect_value(t, value.y, reference[i].y)
		if i >= 239 {testing.expect_value(t, value.x, 0)}
	}
	key_event(&e, {key = s.K_ESCAPE})
	process(&e.rt, variation[:])
	audio.process(before.plan, &cursor, reference[:], true)
	for i in 239 ..< len(variation) {testing.expect_value(t, variation[i], reference[i])}
	testing.expect(t, e.current == before && before.mix_row == 0)

	// Drag through a series of positions and settle hard left.
	press(&c, &e, {op = .Pan, row = 0, delta = 25}, false)
	for x in ([5]int{417, 327, 390, 278, 232}) {
		c.mx = x
		motion(&c, &e)
		process(&e.rt, variation[:33])
	}
	process(&e.rt, variation[:])
	testing.expect_value(t, e.drag.value, -100)
	testing.expect_value(t, e.current.revision, rev)
	start := e.rt.cursor.frame
	release(&e)
	testing.expect_value(t, e.current.revision, rev + 1)
	testing.expect_value(t, e.current.project.tracks[0].pan, -1.0)
	testing.expect(t, e.current != before && e.current.mix_row == 0)
	// A stale pre-drag pan in the crossfade would leak into the right
	// channel for the first 128 frames after a successful release.
	audio.seek(e.current.plan, &cursor, start)
	audio.process(e.current.plan, &cursor, reference[:], true)
	process(&e.rt, variation[:])
	testing.expect(t, variation == reference && variation != [257][2]f32{})
	dispatch(&e, {op = .Undo})
	testing.expect_value(t, e.current.project.tracks[0].pan, 0.0)

	press(&c, &e, {op = .Fader, row = 0, delta = -180}, false)
	testing.expect_value(t, e.current.mix_row, i32(1))
	cancel_drag(&e)
	testing.expect_value(t, e.current.mix_row, i32(0))
	testing.expect_value(t, e.current.revision, rev + 2)
}
