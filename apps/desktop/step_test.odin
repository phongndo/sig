package main

import "../../src/model"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"

STEPS :: model.BAR / STEP // Common time fixtures.

@(test)
step_boundaries :: proc(t: ^testing.T) {
	// Exhaust every onset across a full and a partial bar, including
	// midpoints, the last pickup and the first tick on the next page.
	length := model.BAR + 2 * STEP - 1
	p := model.Project {
		samples  = []model.Sample{{id = "clap"}},
		patterns = []model.Pattern{{id = "a", length = length}},
		clips    = []model.Clip{{id = "c", pattern = "a"}},
	}
	notes := make([]model.Note, length, context.temp_allocator)
	p.patterns[0].notes = notes
	expected: [2][STEPS]int
	for &note, tick in notes {
		note = {
			sample   = "clap",
			tick     = tick,
			key      = 60,
			velocity = 90,
		}
		first := tick / model.BAR * model.BAR
		best := 0
		for j in 1 ..< STEPS {
			if first + j * STEP >= length {break}
			if abs(first + j * STEP - tick) <= abs(first + best * STEP - tick) {best = j}
		}
		expected[tick / model.BAR][best] += 1
		testing.expect_value(t, step_column(tick, length), best)
	}
	g: Grid
	defer delete(g.rows)
	for row, page in expected {
		g.page = page
		reindex(&g, &p)
		for count, j in row {testing.expect_value(t, g.rows[0][j].count, count)}
	}
	testing.expect_value(t, g.rows[0][1].top.tick, length - 1)
	testing.expect_value(t, g.rows[0][1].under.tick, length - 2)
	testing.expect_value(t, step_column(model.BAR, model.BAR + 1), 0)
	testing.expect_value(t, step_nudge(&notes[model.BAR], length, -100), model.BAR)
	testing.expect_value(t, step_nudge(&notes[model.BAR - 1], length, 500), model.BAR - 1)
	testing.expect_value(t, step_nudge(&notes[model.BAR], length, 500), length - 1)
	notes[model.BAR].duration = 35
	testing.expect_value(t, step_nudge(&notes[model.BAR], length, 500), length - 35)
}

@(test)
step_groove :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-step-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	c := Canvas {
		w  = 1440,
		h  = 900,
		mx = LEFT + 150,
	}
	g := &e.grid
	pat, sound := g.pattern.id, e.current.project.samples[0].id
	edit(
		&e,
		fmt.tprint(
			note_cmd("note.insert", "bottom", pat, sound, {STEP - 3, 36, 74, 0}),
			note_cmd("note.insert", "clap", pat, sound, {STEP + 9, 67, 96, 401}),
			note_cmd("note.insert", "other", pat, sound, {STEP * 2, 45, 105, 0}),
			note_cmd("note.insert", "conflict", pat, sound, {STEP * 3, 67, 97, 0}),
			sep = ",",
		),
	)
	if !testing.expect_value(t, len(g.pattern.notes), 4) {return}
	tap := Action {
		op  = .Toggle,
		col = 1,
	}
	hint := step_hint(&e, tap)
	testing.expect(
		t,
		strings.contains(hint, "Top of 2") &&
		strings.contains(hint, "+9 ticks") &&
		strings.contains(hint, "ID clap"),
	)
	rev := e.current.revision
	press(&c, &e, tap, false, s.KMOD_SHIFT)
	testing.expect(
		t,
		active_roll(&e) && e.roll.selection.count == 1 && has_note(&e.roll.selection, 1),
	)
	testing.expect(t, e.roll.cursor == STEP + 9 && e.roll.pitch == 67)
	dispatch(&e, {op = .View, delta = int(View.Steps)})
	press(&c, &e, tap, false)
	testing.expect_value(t, step_view(&e, 0, 1).offset, -3)
	testing.expect_value(t, current_velocity(&e, 0, 1), 74)
	cancel_drag(&e)
	press(&c, &e, tap, false, s.KMOD_CTRL | s.KMOD_ALT)
	release(&e)
	testing.expect_value(t, e.current.revision, rev)

	// A velocity stroke and the single-step command both preserve the gate,
	// onset, ID and pitch of just the top note.
	press(&c, &e, {op = .Velocity, col = 1, delta = 85}, false)
	release(&e)
	testing.expect_value(t, phrase_note(g.pattern.notes[1]), Phrase_Note{STEP + 9, 67, 85, 401})
	dispatch(&e, {op = .Velocity, col = 1, delta = 89})
	testing.expect_value(t, phrase_note(g.pattern.notes[1]), Phrase_Note{STEP + 9, 67, 89, 401})
	testing.expect_value(t, phrase_note(g.pattern.notes[0]), Phrase_Note{STEP - 3, 36, 74, 0})
	rev = e.current.revision
	press(&c, &e, tap, false, s.KMOD_ALT)
	c.mx -= 1
	motion(&c, &e)
	testing.expect_value(t, step_view(&e, 0, 1).offset, 8)
	cancel_drag(&e)
	testing.expect_value(t, e.current.revision, rev)
	press(&c, &e, tap, false, s.KMOD_ALT)
	c.mx += 2 * STEP - 9
	motion(&c, &e)
	release(&e)
	testing.expect(t, e.error && e.current.revision == rev)
	press(&c, &e, tap, false, s.KMOD_ALT)
	c.mx += STEP - 9
	motion(&c, &e)
	testing.expect_value(t, e.current.revision, rev)
	release(&e)
	testing.expect_value(t, e.current.revision, rev + 1)
	testing.expect_value(t, g.column, 2)
	testing.expect_value(t, g.rows[0][1].count, 1)
	testing.expect_value(t, g.rows[0][2].count, 2)
	testing.expect_value(t, g.rows[0][2].top.id, "other")
	testing.expect_value(t, g.rows[0][2].under.id, "clap")
	testing.expect_value(t, phrase_note(g.pattern.notes[1]), Phrase_Note{STEP * 2, 67, 89, 401})
	testing.expect_value(t, phrase_note(g.pattern.notes[2]), Phrase_Note{STEP * 2, 45, 105, 0})
	dispatch(&e, {op = .Undo})
	testing.expect_value(t, g.rows[0][1].top.id, "clap")
	testing.expect_value(t, g.rows[0][1].top.tick, STEP + 9)
	press(&c, &e, tap, false)
	release(&e)
	testing.expect_value(t, g.rows[0][1].top.id, "bottom")
	testing.expect_value(t, g.rows[0][1].top.tick, STEP - 3)

	// Even a forced snapshot change cannot retarget an in-flight gesture.
	press(&c, &e, tap, false, s.KMOD_ALT)
	c.mx += 11
	motion(&c, &e)
	dispatch(&e, {op = .Undo})
	rev = e.current.revision
	release(&e)
	testing.expect_value(t, e.current.revision, rev)
	testing.expect_value(t, g.rows[0][1].top.id, "clap")
	testing.expect_value(t, g.rows[0][1].top.tick, STEP + 9)
}
