package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:os"
import "core:testing"

@(private = "file")
phrase_note_by_id :: proc(e: ^Editor, id: string) -> (model.Note, bool) {
	if e.grid.pattern == nil {return {}, false}
	idx := model.index(e.grid.pattern.notes, id)
	if idx < 0 {return {}, false}
	return e.grid.pattern.notes[idx], true
}

@(private = "file")
phrase_seed :: proc(t: ^testing.T, e: ^Editor, dir: string, bars := 2) -> bool {
	if !init_held_editor(t, e, dir) {return false}
	// Add a second sample ("aux") and resize pattern to requested bars.
	wav2 := fmt.aprintf("%s/aux.wav", dir)
	defer delete(wav2)
	raw := audio.fixture()
	defer delete(raw)
	if !testing.expect(t, os.write_entire_file(wav2, raw) == nil) {return false}
	if !testing.expect(t, commit(e, "import", encode(struct {
				path, id:          string,
				expected_revision: int,
			}{wav2, "aux", e.current.revision}))) {return false}
	if bars > 1 {
		edit(e, encode(struct {
				op, id: string,
				length: int,
			}{"pattern.resize", e.grid.pattern.id, bars * model.BAR}))
	}
	e.visible_keys = 13
	return testing.expect(t, e.grid.pattern != nil && e.grid.pattern.length == bars * model.BAR)
}

@(test)
phrase_roll_selection_preserve_and_transpose_focus :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-phrase-roll-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !phrase_seed(t, &e, dir, 1) {return}
	defer close_editor(&e)

	pat := e.grid.pattern.id
	s0 := e.current.project.samples[0].id
	edit(
		&e,
		fmt.tprint(
			note_cmd("note.insert", "n0", pat, s0, {0, 60, 100, 240}),
			note_cmd("note.insert", "n1", pat, s0, {480, 64, 100, 240}),
			note_cmd("note.insert", "n2", pat, s0, {960, 120, 100, 240}),
			sep = ",",
		),
	)
	dispatch(&e, {op = .View, delta = int(View.Roll)})
	e.grid.row = 0
	e.roll.selection = {}
	mark_note(&e.roll.selection, model.index(e.grid.pattern.notes, "n0"))
	mark_note(&e.roll.selection, model.index(e.grid.pattern.notes, "n2"))
	e.roll.focused = true
	e.base = 20

	testing.expect(t, phrase_ready(&e))

	// Error path: transpose +10 overflows n2 (120+10=130) -> API rejects, selection & notes untouched!
	rev_before := e.current.revision
	phrase_tool(&e, "transpose", 10)
	testing.expect_value(t, e.current.revision, rev_before)
	testing.expect(t, e.error)
	testing.expect_value(t, e.roll.selection.count, 2)
	testing.expect(t, has_note(&e.roll.selection, model.index(e.grid.pattern.notes, "n0")))
	testing.expect(t, has_note(&e.roll.selection, model.index(e.grid.pattern.notes, "n2")))
	testing.expect(t, e.roll.focused)
	n0, _ := phrase_note_by_id(&e, "n0")
	testing.expect_value(t, n0.key, 60)

	// Valid transpose +7: only n0 and n2 transpose, selection preserved by stable IDs, pitch focused!
	phrase_tool(&e, "transpose", 7)
	testing.expect_value(t, e.current.revision, rev_before + 1)
	testing.expect(t, !e.error)
	n0, _ = phrase_note_by_id(&e, "n0")
	n1, _ := phrase_note_by_id(&e, "n1")
	n2, _ := phrase_note_by_id(&e, "n2")
	testing.expect_value(t, n0.key, 67)
	testing.expect_value(t, n1.key, 64)
	testing.expect_value(t, n2.key, 127)
	testing.expect_value(t, e.roll.selection.count, 2)
	testing.expect(t, has_note(&e.roll.selection, model.index(e.grid.pattern.notes, "n0")))
	testing.expect(t, has_note(&e.roll.selection, model.index(e.grid.pattern.notes, "n2")))
	testing.expect(t, !has_note(&e.roll.selection, model.index(e.grid.pattern.notes, "n1")))
	testing.expect(t, e.roll.focused)
	// focus_pitch moved viewport e.base upward from 20 toward the transposed notes.
	testing.expect(t, e.base > 20)

	// Undo restores exact prior keys.
	dispatch(&e, {op = .Undo})
	n0, _ = phrase_note_by_id(&e, "n0")
	n2, _ = phrase_note_by_id(&e, "n2")
	testing.expect_value(t, n0.key, 60)
	testing.expect_value(t, n2.key, 120)
}

@(test)
phrase_roll_visible_overlap_and_sequencer_bar :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-phrase-vis-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !phrase_seed(t, &e, dir, 2) {return}
	defer close_editor(&e)

	pat := e.grid.pattern.id
	s0 := e.current.project.samples[0].id
	s1 := e.current.project.samples[1].id
	bar := model.BAR
	edit(
		&e,
		fmt.tprint(
			note_cmd("note.insert", "b0_short", pat, s0, {0, 60, 100, 240}), // Bar 0 only (does not reach bar 1).
			// Starts in bar 0, sustains into bar 1 (overlaps visible bar 1!).
			note_cmd("note.insert", "b0_cross", pat, s0, {bar - 240, 62, 100, 480}),
			// Inside bar 1 on sample 0.
			note_cmd("note.insert", "b1_main", pat, s0, {bar + 480, 64, 100, 240}),
			// Inside bar 1 on sample 1 (other sound lane).
			note_cmd("note.insert", "b1_aux", pat, s1, {bar + 480, 67, 100, 240}),
			sep = ",",
		),
	)

	// 1) Piano roll on bar 1 with NO explicit selection -> transforms b0_cross and b1_main only.
	dispatch(&e, {op = .View, delta = int(View.Roll)})
	e.grid.row = 0
	e.grid.page = 1
	e.roll.zoom = 0
	e.roll.selection = {}
	testing.expect(t, phrase_ready(&e))

	phrase_tool(&e, "velocity", -25)
	a, _ := phrase_note_by_id(&e, "b0_short")
	b, _ := phrase_note_by_id(&e, "b0_cross")
	c, _ := phrase_note_by_id(&e, "b1_main")
	d, _ := phrase_note_by_id(&e, "b1_aux")
	testing.expect_value(t, a.velocity, 100)
	testing.expect_value(t, b.velocity, 75)
	testing.expect_value(t, c.velocity, 75)
	testing.expect_value(t, d.velocity, 100)
	testing.expect_value(t, e.roll.selection.count, 0)

	// 2) Sequencer view on bar 0, sample 0 -> legato affects bar 0 notes of sample 0 only.
	dispatch(&e, {op = .View, delta = int(View.Steps)})
	e.grid.row = 0
	e.grid.page = 0
	testing.expect(t, phrase_ready(&e))

	phrase_tool(&e, "legato", 0)
	a, _ = phrase_note_by_id(&e, "b0_short")
	b, _ = phrase_note_by_id(&e, "b0_cross")
	c, _ = phrase_note_by_id(&e, "b1_main")
	d, _ = phrase_note_by_id(&e, "b1_aux")
	testing.expect_value(t, a.duration, bar - 240)
	testing.expect_value(t, b.duration, 2 * bar - (bar - 240))
	testing.expect_value(t, c.duration, 240)
	testing.expect_value(t, d.duration, 240)

	// Sequencer on bar 0, sample 1 (no notes in bar 0) -> not ready, rejected cleanly.
	e.grid.row = 1
	e.grid.page = 0
	testing.expect(t, !phrase_ready(&e))
	rev := e.current.revision
	phrase_tool(&e, "velocity", 10)
	testing.expect_value(t, e.current.revision, rev)
	testing.expect(t, e.error)
}

@(test)
phrase_guards_mixer_swap_stale_and_invalid :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-phrase-guard-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e: Editor
	if !phrase_seed(t, &e, dir, 1) {return}
	defer close_editor(&e)

	pat := e.grid.pattern.id
	s0 := e.current.project.samples[0].id
	edit(&e, note_cmd("note.insert", "n0", pat, s0, {0, 60, 100, 240}))
	dispatch(&e, {op = .View, delta = int(View.Roll)})
	e.grid.row = 0
	mark_note(&e.roll.selection, 0)
	rev := e.current.revision

	// Mixer view blocks phrase_ready and phrase_tool without touching selection.
	e.view = .Mixer
	testing.expect(t, !phrase_ready(&e))
	phrase_tool(&e, "transpose", 2)
	testing.expect_value(t, e.current.revision, rev)
	testing.expect_value(t, e.roll.selection.count, 1)
	e.view = .Roll

	// Swap active blocks phrase_ready and phrase_tool without touching selection.
	e.swap.active = true
	testing.expect(t, !phrase_ready(&e))
	phrase_tool(&e, "transpose", 2)
	testing.expect_value(t, e.current.revision, rev)
	testing.expect_value(t, e.roll.selection.count, 1)
	e.swap.active = false

	// Active drag and rename block phrase_ready and phrase_tool.
	e.drag.action.op = .Move
	testing.expect(t, !phrase_ready(&e))
	phrase_tool(&e, "transpose", 2)
	testing.expect_value(t, e.current.revision, rev)
	e.drag.action.op = .None

	e.rename.active = true
	testing.expect(t, !phrase_ready(&e))
	phrase_tool(&e, "transpose", 2)
	testing.expect_value(t, e.current.revision, rev)
	e.rename.active = false

	// Invalid mode and parameters fail before API edit without touching selection.
	for tc in ([]struct {
			mode:   string,
			amount: int,
		}{{"bogus", 0}, {"legato", 1}, {"reverse", -1}, {"strum", 0}, {"strum", 241}, {"transpose", 0}, {"velocity", 127}, {"humanize", 0}, {"humanize", 49}}) {
		phrase_tool(&e, tc.mode, tc.amount)
		testing.expect_value(t, e.current.revision, rev)
		testing.expect(t, e.error)
		testing.expect_value(t, e.roll.selection.count, 1)
	}

	// Stale revision on disk: external commit advances revision -> guarded API edit rejects conflict, selection preserved!
	testing.expect(
		t,
		request(
			&e,
			"apply",
			`{"version":1,"commands":[{"op":"project.tempo","tempo_milli":130000}]}`,
		),
	)
	phrase_tool(&e, "transpose", 3)
	testing.expect_value(t, e.current.revision, rev)
	testing.expect(t, e.error)
	testing.expect_value(t, e.roll.selection.count, 1)
	n0, _ := phrase_note_by_id(&e, "n0")
	testing.expect_value(t, n0.key, 60)

	// Stale pattern pointer (not pointing into e.current.project.patterns) rejected cleanly.
	detached := e.grid.pattern^
	saved_pat := e.grid.pattern
	e.grid.pattern = &detached
	testing.expect(t, !phrase_ready(&e))
	phrase_tool(&e, "transpose", 3)
	testing.expect_value(t, e.current.revision, rev)
	testing.expect_value(t, e.roll.selection.count, 1)
	e.grid.pattern = saved_pat
}
