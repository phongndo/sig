package main

import "../../src/model"
import pref "../../src/preferences"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

// A four-bar window at 240 pixels per bar gives an exact 16 ticks per pixel.
@(test)
arrangement_draw_cancel_history :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-arrange-draw-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	e.bars = 4
	c := Canvas {
		w  = LEFT + PAD + 960,
		h  = 900,
		mx = LEFT + 720,
		my = LANES + 12,
	}
	rev := e.current.revision
	press(&c, &e, {op = .Seek}, false, s.KMOD_SHIFT)
	c.mx -= 240
	motion(&c, &e)
	testing.expect(
		t,
		e.drag.clip.mode == .Draw &&
		e.drag.value == 2 * model.BAR &&
		e.drag.clip.length == model.BAR,
	)
	testing.expect(t, e.current.revision == rev && len(e.current.project.clips) == 1)
	release(&e)
	if !testing.expect(
		t,
		e.current.revision == rev + 1 &&
		e.grid.clip_index == 1 &&
		len(e.current.project.patterns) == 2,
	) {return}
	testing.expect(
		t,
		e.grid.clip.tick == 2 * model.BAR &&
		e.grid.pattern.length == model.BAR &&
		len(e.grid.pattern.notes) == 0,
	)

	// Starting a move of an unselected clip must not modify selection.
	// Keyboard and native Edit menu cannot invalidate a pending gesture.
	c.mx = LEFT + 40
	press(&c, &e, {op = .Move, col = 0}, false)
	c.mx += 235
	motion(&c, &e)
	testing.expect(t, e.drag.value == model.BAR && e.grid.clip_index == 1)
	testing.expect(t, !menu_enabled(&e, command_item(&e, .ClipDelete)))
	key_event(&e, {key = s.K_DELETE})
	key_event(&e, {key = s.K_Z, mod = s.KMOD_CTRL})
	key_event(&e, {key = s.K_Z, mod = s.KMOD_CTRL | s.KMOD_SHIFT})
	testing.expect(t, e.current.revision == rev + 1 && e.drag.clip.mode == .Move)
	key_event(&e, {key = s.K_ESCAPE})
	release(&e)
	testing.expect(
		t,
		e.grid.clip_index == 1 &&
		e.current.revision == rev + 1 &&
		e.current.project.clips[0].tick == 0,
	)
	key_event(&e, {key = s.K_DELETE})
	testing.expect(
		t,
		e.grid.clip_index == 0 &&
		len(e.current.project.clips) == 1 &&
		len(e.current.project.patterns) == 2,
	)
	key_event(&e, {key = s.K_Z, mod = s.KMOD_CTRL})
	testing.expect(t, len(e.current.project.clips) == 2 && e.grid.clip_index == 0)
	key_event(&e, {key = s.K_Z, mod = s.KMOD_CTRL | s.KMOD_SHIFT})
	testing.expect(t, len(e.current.project.clips) == 1 && e.current.revision == rev + 4)

	// Double-click uses the containing bar, including a nonzero origin and
	// a bar boundary that lands between physical pixels.
	e.start = 5
	c.w = LEFT + PAD + 963
	c.mx = timeline_x(&c, &e, 7 * model.BAR)
	press(&c, &e, {op = .Seek}, false, {}, true)
	testing.expect(t, e.drag.clip.mode == .Bar && e.current.revision == rev + 4)
	release(&e)
	testing.expect(t, e.grid.clip.tick == 7 * model.BAR && e.grid.pattern.length == model.BAR)
}

@(test)
arrangement_copy_link_resize :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-arrange-copy-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	e.bars = 4
	c := Canvas {
		w  = LEFT + PAD + 960,
		h  = 900,
		mx = LEFT + 40,
		my = LANES + 12,
	}
	dispatch(&e, {op = .Toggle, row = 0, col = 12})
	dispatch(&e, {op = .ClipMute})
	edit(&e, `{"op":"track.create","id":"other","name":"Other"}`)
	rev := e.current.revision
	press(&c, &e, {op = .Move, col = 0}, false, s.KMOD_ALT)
	c.mx += 240
	c.my += layout(&c, &e).lane
	motion(&c, &e)
	testing.expect(t, e.drag.clip.mode == .Copy && e.drag.row == 1 && e.current.revision == rev)
	release(&e)
	if !testing.expect(
		t,
		e.grid.clip_index == 1 && e.grid.clip.track == "other" && e.grid.clip.muted,
	) {return}
	testing.expect(
		t,
		e.grid.clip.pattern != e.current.project.clips[0].pattern &&
		len(e.grid.pattern.notes) == 1,
	)
	c.mx, c.my = LEFT + 40, LANES + 12
	press(&c, &e, {op = .Move, col = 0}, false, s.KMOD_ALT | s.KMOD_SHIFT)
	c.mx += 480
	motion(&c, &e)
	release(&e)
	if !testing.expect(
		t,
		e.grid.clip_index == 2 && e.grid.clip.pattern == e.current.project.clips[0].pattern,
	) {return}
	testing.expect(t, len(e.current.project.patterns) == 2 && e.grid.clip.tick == 2 * model.BAR)
	c.mx = LEFT + 715
	press(&c, &e, {op = .Move, col = 2, grip = true}, false)
	c.mx -= 120
	motion(&c, &e)
	testing.expect(t, e.drag.clip.mode == .Resize && e.drag.clip.length < e.drag.clip.minimum)
	release(&e)
	testing.expect(
		t,
		e.error && e.current.revision == rev + 2 && len(e.current.project.patterns) == 2,
	)
	press(&c, &e, {op = .Move, col = 2, grip = true}, false)
	c.mx += 61
	motion(&c, &e)
	testing.expect(
		t,
		e.grid.pattern.length == model.BAR && e.drag.clip.length == model.BAR + model.PPQ,
	)
	release(&e)
	testing.expect(t, e.current.revision == rev + 3 && len(e.current.project.patterns) == 3)
	testing.expect(
		t,
		e.grid.pattern.length == model.BAR + model.PPQ &&
		e.current.project.patterns[0].length == model.BAR,
	)
	testing.expect(
		t,
		e.grid.clip.pattern != e.current.project.clips[0].pattern &&
		len(e.grid.pattern.notes) == 1,
	)
	dispatch(&e, {op = .Undo})
	testing.expect(
		t,
		e.grid.clip_index == 2 && e.grid.clip.pattern == e.current.project.clips[0].pattern,
	)
	dispatch(&e, {op = .Redo})
	testing.expect(t, e.grid.clip_index == 2 && e.grid.pattern.length == model.BAR + model.PPQ)
}

@(test)
arrangement_precision_and_conflict :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-arrange-snap-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	e.bars = 4
	c := Canvas {
		w  = LEFT + PAD + 960,
		h  = 900,
		mx = LEFT + 40,
		my = LANES + 12,
	}
	rev := e.current.revision
	press(&c, &e, {op = .Move}, false)
	c.mx += 21
	motion(&c, &e)
	release(&e)
	testing.expect(t, e.current.revision == rev)
	press(&c, &e, {op = .Move}, false, s.KMOD_CTRL)
	c.mx += 21
	motion(&c, &e)
	release(&e)
	testing.expect(t, e.grid.clip.tick == 336 && e.current.revision == rev + 1)
	e.settings.current = pref.settings_default()
	testing.expect_value(t, pref.change_settings(&e.settings.current, {{"clip_snap", "step"}}), "")
	e.bars = 8
	press(&c, &e, {op = .Move}, false)
	c.mx -= 9
	motion(&c, &e)
	testing.expect(t, e.drag.value == 336 - STEP)
	if !testing.expect(
		t,
		request(
			&e,
			"apply",
			`{"version":1,"commands":[{"op":"project.tempo","tempo_milli":136000}]}`,
		),
	) {return}
	release(&e)
	testing.expect(t, e.error && e.current.revision == rev + 1)
	testing.expect(
		t,
		refresh(&e, false) && e.current.project.tempo_milli == 136000 && e.grid.clip.tick == 336,
	)
}

// Called within software_canvas's dummy SDL lifetime. Exercise the real
// hit targets and conversion between dock coordinates and lane coordinates.
verify_arrangement_gestures :: proc(t: ^testing.T, c: ^Canvas) {
	dir, err := os.mkdir_temp("", "sig-arrange-ui-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	e.bars = 4
	dispatch(&e, {op = .Toggle, row = 0, col = 0})
	rev := e.current.revision
	arrange_panels(c, &e)
	r := e.space.geometry.panel_rects[.Arrangement]
	x := r.x + LEFT - SIDE
	w := r.w + SIDE - LEFT - PAD
	c.mx, c.my = x + w / 4 - 4, r.y + LANES - HEADER + 20
	handle := draw(c, &e)
	if !testing.expect(t, handle.op == .Move && handle.grip) {return}
	panel_press(c, &e, handle, false, false, {})
	c.mx += w / 4
	panel_motion(c, &e)
	draw(c, &e)
	testing.expect(t, e.drag.clip.mode == .Resize && e.drag.clip.length == 2 * model.BAR)
	key_event(&e, {key = s.K_ESCAPE})
	release(&e)
	testing.expect(t, e.current.revision == rev && e.grid.pattern.length == model.BAR)

	// The playhead crosses the first clip. Plain drag scrubs. A modified
	// drag still copies and a double click opens that clip in Piano roll.
	c.mx = x + 3
	at_head := draw(c, &e)
	if !testing.expect(t, at_head.op == .Move && at_head.seek == .Line) {return}
	panel_press(c, &e, at_head, false, false, {})
	testing.expect(t, e.drag.action.op == .Seek)
	cancel_drag(&e)
	panel_press(c, &e, at_head, false, false, s.KMOD_ALT)
	testing.expect(t, e.drag.clip.mode == .Copy)
	cancel_drag(&e)
	panel_press(c, &e, at_head, false, true, {})
	release(&e)
	testing.expect(t, e.space.focus == .Roll && e.view == .Roll && e.grid.clip_index == 0)
	draw(c, &e)
	key_event(&e, {key = s.K_DELETE})
	testing.expect(t, e.current.revision == rev)

	// Canceling a clip drag preserves note selection and keyboard focus.
	key_event(&e, {key = s.K_A, mod = s.KMOD_CTRL})
	c.mx = x + w / 8
	body := draw(c, &e)
	panel_press(c, &e, body, false, false, {})
	c.mx += w / 4
	panel_motion(c, &e)
	draw(c, &e)
	key_event(&e, {key = s.K_ESCAPE})
	release(&e)
	testing.expect(
		t,
		e.roll.selection.count == 1 && e.space.focus == .Roll && e.current.revision == rev,
	)
	c.mx = x + w / 8
	panel_press(c, &e, body, false, false, {})
	release(&e)
	testing.expect(t, e.roll.selection.count == 0 && e.space.focus == .Arrangement)
	keys := pref.key_defaults()
	keys[.ClipDelete] = {}
	shortcuts_apply(&e.shortcuts, keys)
	key_event(&e, {key = s.K_DELETE})
	testing.expect(t, e.current.revision == rev)
	shortcuts_apply(&e.shortcuts, pref.key_defaults())
	key_event(&e, {key = s.K_DELETE})
	testing.expect(
		t,
		len(e.current.project.clips) == 0 && len(e.current.project.patterns[0].notes) == 1,
	)

	// An empty track stays editable after deleting its last occurrence.
	blank := draw(c, &e)
	panel_press(c, &e, blank, false, true, {})
	release(&e)
	testing.expect(
		t,
		e.current.revision == rev + 2 &&
		len(e.current.project.clips) == 1 &&
		e.grid.pattern.length == model.BAR,
	)
}
