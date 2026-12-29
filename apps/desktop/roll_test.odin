package main

import "../../src/model"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

@(private = "file")
roll_setup :: proc(t: ^testing.T, e: ^Editor, dir: string) -> (Canvas, Layout, bool) {
	if !init_held_editor(t, e, dir) {return {}, {}, false}
	dispatch(e, {op = .View, delta = int(View.Roll)})
	c := Canvas {
		w = 1440,
		h = 900,
	}
	l := layout(&c, e)
	e.visible_keys = l.keys
	e.base = clamp(e.base, 0, 128 - l.keys)
	e.roll.bounds = {LEFT, l.pad_top, c.w - LEFT - PAD, l.keys * l.height}
	return c, l, true
}

@(private = "file")
roll_y :: proc(e: ^Editor, l: Layout, key: int) -> int {
	return l.pad_top + (e.base + l.keys - 1 - key) * l.height + l.height / 2
}

@(private = "file")
roll_put :: proc(c: ^Canvas, e: ^Editor, l: Layout, col, key: int) {
	c.mx, c.my = roll_x(c, e, col * snap_ticks(e)) + 4, roll_y(e, l, key)
	press(c, e, {op = .Pitch, row = key, col = col, delta = -1}, false)
	release(e)
}

@(private = "file")
roll_opt :: proc(e: ^Editor, menu: Roll_Menu, option: int) {
	dispatch(e, {op = .RollMenu, delta = int(menu)})
	dispatch(e, {op = .RollOption, delta = option})
}

@(private = "file")
has_note_at :: proc(notes: []model.Note, tick, key, dur: int, vel := -1) -> bool {
	for n in notes {
		if n.tick == tick && n.key == key && n.duration == dur && (vel < 0 || n.velocity == vel) {
			return true
		}
	}
	return false
}

@(test)
roll_selection_move_duplicate_and_undo :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-roll-sel-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	c, l, ok := roll_setup(t, &e, dir)
	if !ok {return}
	defer close_editor(&e)

	// Draw simultaneous chord at tick 0 (C4, E4) plus a note at tick 480 (G4).
	roll_put(&c, &e, l, 0, 60)
	roll_put(&c, &e, l, 0, 64)
	roll_put(&c, &e, l, 2, 67)
	if !testing.expect(t, len(e.grid.pattern.notes) == 3) {return}

	// Click selects note 0; Cmd-click adds and toggles note 1.
	c.mx, c.my = roll_x(&c, &e, 0) + 4, roll_y(&e, l, 60)
	press(&c, &e, {op = .Pitch, row = 60, col = 0, delta = 0}, false)
	release(&e)
	c.mx, c.my = roll_x(&c, &e, 0) + 4, roll_y(&e, l, 64)
	press(&c, &e, {op = .Pitch, row = 64, col = 0, delta = 1}, false, TEST_PRIMARY)
	release(&e)
	testing.expect(
		t,
		e.roll.selection.count == 2 &&
		has_note(&e.roll.selection, 0) &&
		has_note(&e.roll.selection, 1),
	)
	press(&c, &e, {op = .Pitch, row = 64, col = 0, delta = 1}, false, TEST_PRIMARY)
	release(&e)
	testing.expect(t, e.roll.selection.count == 1 && !has_note(&e.roll.selection, 1))

	// Cmd-marquee selects the simultaneous chord; Shift-marquee adds the third note.
	c.mx, c.my = roll_x(&c, &e, 0) + 1, roll_y(&e, l, 65)
	press(&c, &e, {op = .Pitch, row = 65, col = 0, delta = -1}, false, TEST_PRIMARY)
	c.mx, c.my = roll_x(&c, &e, 240) - 4, roll_y(&e, l, 59)
	motion(&c, &e)
	release(&e)
	testing.expect(
		t,
		e.roll.selection.count == 2 &&
		has_note(&e.roll.selection, 0) &&
		has_note(&e.roll.selection, 1),
	)

	c.mx, c.my = roll_x(&c, &e, 480) + 1, roll_y(&e, l, 68)
	press(&c, &e, {op = .Pitch, row = 68, col = 2, delta = -1}, false, s.KMOD_SHIFT)
	c.mx, c.my = roll_x(&c, &e, 720) - 4, roll_y(&e, l, 66)
	motion(&c, &e)
	release(&e)
	testing.expect(t, e.roll.selection.count == 3)

	// Shift-drag duplicates the simultaneous chord (+960 ticks = +252px, +2 semitones).
	e.roll.selection = {}
	mark_note(&e.roll.selection, 0)
	mark_note(&e.roll.selection, 1)
	c.mx, c.my = roll_x(&c, &e, 0) + 4, roll_y(&e, l, 60)
	press(&c, &e, {op = .Pitch, row = 60, col = 0, delta = 0}, false, s.KMOD_SHIFT)
	c.mx += 252
	c.my -= 2 * l.height
	motion(&c, &e)
	release(&e)
	notes := e.grid.pattern.notes
	testing.expect(
		t,
		len(notes) == 5 && has_note_at(notes, 0, 60, 240) && has_note_at(notes, 0, 64, 240),
	)
	testing.expect(t, has_note_at(notes, 960, 62, 240) && has_note_at(notes, 960, 66, 240))

	// Multi-move the duplicated chord (+240 ticks = +63px, -1 semitone) and undo/redo via API.
	c.mx, c.my = roll_x(&c, &e, 960) + 4, roll_y(&e, l, 62)
	press(&c, &e, {op = .Pitch, row = 62, col = 4, delta = 3}, false)
	c.mx += 63
	c.my += l.height
	motion(&c, &e)
	release(&e)
	notes = e.grid.pattern.notes
	testing.expect(t, has_note_at(notes, 1200, 61, 240) && has_note_at(notes, 1200, 65, 240))

	dispatch(&e, {op = .Undo})
	notes = e.grid.pattern.notes
	testing.expect(t, has_note_at(notes, 960, 62, 240) && has_note_at(notes, 960, 66, 240))
	dispatch(&e, {op = .Redo})
	notes = e.grid.pattern.notes
	testing.expect(t, has_note_at(notes, 1200, 61, 240) && has_note_at(notes, 1200, 65, 240))
}

@(test)
roll_resize_snap_and_last_length :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-roll-res-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	c, l, ok := roll_setup(t, &e, dir)
	if !ok {return}
	defer close_editor(&e)

	roll_put(&c, &e, l, 0, 60)
	if !testing.expect(t, len(e.grid.pattern.notes) == 1) {return}

	// Explicit Length choice (1/4 = index 6) is preserved across resize click and drag.
	roll_opt(&e, .Length, 6)
	c.mx, c.my = roll_x(&c, &e, 240) - 2, roll_y(&e, l, 60)
	press(&c, &e, {op = .ResizeNote, row = 60, col = 0, delta = 0}, false)
	release(&e)
	testing.expect(t, e.roll.size == 6)

	press(&c, &e, {op = .ResizeNote, row = 60, col = 0, delta = 0}, false)
	c.mx += 126 // +480 ticks -> 720
	motion(&c, &e)
	release(&e)
	testing.expect(t, e.grid.pattern.notes[0].duration == 720 && e.roll.size == 6)
	roll_put(&c, &e, l, 4, 62)
	testing.expect(t, has_note_at(e.grid.pattern.notes, 960, 62, 960))

	// Last mode (size = 1) follows resized duration for subsequent draws.
	roll_opt(&e, .Length, 1)
	c.mx, c.my = roll_x(&c, &e, 720) - 2, roll_y(&e, l, 60)
	press(&c, &e, {op = .ResizeNote, row = 60, col = 0, delta = 0}, false)
	c.mx -= 63 // -240 ticks -> 480
	motion(&c, &e)
	release(&e)
	testing.expect(
		t,
		e.grid.pattern.notes[0].duration == 480 && e.roll.size == 1 && e.roll.last == 480,
	)
	roll_put(&c, &e, l, 10, 64)
	testing.expect(t, has_note_at(e.grid.pattern.notes, 2400, 64, 480))

	// Shift+Left on 240 ticks at snap 240 or 960 retains 240; Alt+Shift+Left refines to 239.
	roll_opt(&e, .Length, 0)
	roll_put(&c, &e, l, 14, 65)
	idx := len(e.grid.pattern.notes) - 1
	e.roll.selection = {}
	mark_note(&e.roll.selection, idx)
	rev := e.current.revision
	key_event(&e, {key = s.K_LEFT, mod = s.KMOD_SHIFT})
	testing.expect(t, e.grid.pattern.notes[idx].duration == 240 && e.current.revision == rev)
	roll_opt(&e, .Grid, 6) // snap 960 (1/4)
	key_event(&e, {key = s.K_LEFT, mod = s.KMOD_SHIFT})
	testing.expect(t, e.grid.pattern.notes[idx].duration == 240 && e.current.revision == rev)
	key_event(&e, {key = s.K_LEFT, mod = s.KMOD_SHIFT | s.KMOD_ALT})
	testing.expect(t, e.grid.pattern.notes[idx].duration == 239 && e.current.revision == rev + 1)
}

@(test)
roll_keyboard_boundaries_escape_and_conflict :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-roll-kbd-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	c, l, ok := roll_setup(t, &e, dir)
	if !ok {return}
	defer close_editor(&e)

	e.settings.current.new_velocity = 104
	roll_put(&c, &e, l, 0, 60)
	roll_put(&c, &e, l, 0, 64)
	key_event(&e, {key = s.K_A, mod = TEST_PRIMARY})
	testing.expect(t, e.roll.selection.count == 2)

	// Left at tick 0 is a no-op; Alt fine nudge, Cmd octave transpose, and Alt velocity apply.
	rev := e.current.revision
	key_event(&e, {key = s.K_LEFT})
	testing.expect(t, e.current.revision == rev && e.grid.pattern.notes[0].tick == 0)
	key_event(&e, {key = s.K_RIGHT, mod = s.KMOD_ALT})
	key_event(&e, {key = s.K_DOWN, mod = TEST_PRIMARY})
	key_event(&e, {key = s.K_UP, mod = s.KMOD_ALT})
	notes := e.grid.pattern.notes
	testing.expect(t, has_note_at(notes, 1, 48, 240, 105) && has_note_at(notes, 1, 52, 240, 105))

	// Upper pitch boundary stops the chord together and a further Up is a no-op.
	for _ in 0 ..< 7 {key_event(&e, {key = s.K_UP, mod = TEST_PRIMARY})}
	notes = e.grid.pattern.notes
	testing.expect(t, has_note_at(notes, 1, 123, 240, 105) && has_note_at(notes, 1, 127, 240, 105))
	rev = e.current.revision
	key_event(&e, {key = s.K_UP})
	testing.expect(t, e.current.revision == rev)

	// Esc deselects while retaining cursor and focus; second Esc unfocuses.
	cursor, pitch := e.roll.cursor, e.roll.pitch
	key_event(&e, {key = s.K_ESCAPE})
	testing.expect(
		t,
		e.roll.selection.count == 0 &&
		e.roll.focused &&
		e.roll.cursor == cursor &&
		e.roll.pitch == pitch,
	)
	key_event(&e, {key = s.K_ESCAPE})
	testing.expect(t, !e.roll.focused)

	// Stale revision conflict rejects roll mutation and leaves on-disk project intact.
	key_event(&e, {key = s.K_A, mod = TEST_PRIMARY})
	stale_rev := e.current.revision
	cmd := `{"version":1,"commands":[{"op":"project.tempo","tempo_milli":131000}]}`
	if !testing.expect(t, request(&e, "apply", cmd)) {return}
	key_event(&e, {key = s.K_RIGHT})
	testing.expect(t, e.error && e.current.revision == stale_rev)
	testing.expect(
		t,
		refresh(&e, false) &&
		e.current.project.tempo_milli == 131000 &&
		len(e.grid.pattern.notes) == 2,
	)
}
