package main

import "../../src/audio"
import "../../src/model"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

@(test)
ruler_and_clip_identity :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-section-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	e.bars = 4
	c := Canvas {
		w  = 1440,
		h  = 900,
		mx = LEFT,
		my = LANES - 12,
	}
	dispatch(&e, {op = .Toggle, row = 0, col = 0})
	rev := e.current.revision
	press(&c, &e, {op = .Ruler}, false, TEST_PRIMARY)
	c.mx = timeline_x(&c, &e, model.BAR)
	motion(&c, &e)
	testing.expect(
		t,
		display_section(&e) == Section{0, model.BAR} && selection(&e.rt) == Section{},
	)
	release(&e)
	testing.expect(t, selection(&e.rt) == Section{0, model.BAR} && e.current.revision == rev)
	key_event(&e, {key = s.K_D, mod = TEST_PRIMARY})
	testing.expect(t, e.current.revision == rev + 1 && len(e.current.project.clips) == 2)
	testing.expect(
		t,
		selection(&e.rt) == Section{model.BAR, 2 * model.BAR} && e.grid.clip_index == 1,
	)
	first_id := e.current.project.clips[0].pattern
	testing.expect_value(t, e.grid.clip.pattern, first_id)
	old_id := e.grid.clip.id
	// Do not borrow an identifier across a subsequent arena retirement.
	saved_id: [64]byte
	n := copy(saved_id[:], old_id)
	press(&c, &e, {op = .Move, col = 1}, true)
	testing.expect(t, e.grid.clip.muted && !e.current.project.clips[0].muted)
	dispatch(&e, {op = .Variation, delta = int(Variation.Unique)})
	testing.expect_value(t, e.grid.clip.id, string(saved_id[:n]))
	testing.expect(
		t,
		e.grid.clip.muted && e.grid.clip.pattern != e.current.project.clips[0].pattern,
	)
	key_event(&e, {key = s.K_M})
	testing.expect(t, !e.grid.clip.muted)
	// A selection may span the seam backwards and in beats.
	c.mx = timeline_x(&c, &e, 2 * model.BAR)
	press(&c, &e, {op = .Ruler}, false, s.KMOD_SHIFT)
	c.mx = timeline_x(&c, &e, model.BAR + model.PPQ)
	motion(&c, &e)
	release(&e)
	testing.expect(t, selection(&e.rt) == Section{model.BAR + model.PPQ, 2 * model.BAR})
	rev = e.current.revision
	dispatch(&e, {op = .RepeatArea})
	testing.expect(t, e.error && rev == e.current.revision)
	press(&c, &e, {op = .Ruler}, true)
	testing.expect_value(t, selection(&e.rt).last, 0)
	key_event(&e, {key = s.K_L, mod = TEST_PRIMARY})
	testing.expect(t, selection(&e.rt) == Section{model.BAR, 2 * model.BAR})
	dispatch(&e, {op = .ExportArea})
	finish_export(&e, true)
	testing.expect(t, !e.error)
	dispatch(&e, {op = .Seek, delta = 0})
	testing.expect_value(t, selection(&e.rt).last, 0)
	for _ in 0 ..< 3 {dispatch(&e, {op = .Undo})}
	dispatch(&e, {op = .LoopClip})
	dispatch(&e, {op = .Undo})
	testing.expect(t, selection(&e.rt) == Section{} && len(e.current.project.clips) == 1)
}

@(test)
live_region_matches_scalar_slices :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-range-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	dispatch(&e, {op = .Toggle, row = 0, col = 0})
	if !testing.expect(t, select_section(&e, 5, 8)) {return}
	key_event(&e, {key = s.K_SPACE})
	plan := e.current.plan
	frames: [300][2]f32
	out: [252][2]f32
	cur: audio.Cursor
	audio.process(plan, &cur, frames[:], false)
	process(&e.rt, out[:])
	for pair, i in out {testing.expect_value(t, pair, frames[125 + i % 75])}
	testing.expect_value(t, e.rt.frame, 125 + len(out) % 75)
	// Changing tempo reinterprets the tick endpoints at a block boundary.
	dispatch(&e, {op = .Tempo, delta = 20})
	process(&e.rt, out[:])
	start := model.frame(5, 140000, RATE)
	end := model.frame(8, 140000, RATE)
	testing.expect(t, e.rt.frame >= start && e.rt.frame < end)
	dispatch(&e, {op = .Loop})
	process(&e.rt, out[:])
	testing.expect(t, e.rt.frame > end)
}
