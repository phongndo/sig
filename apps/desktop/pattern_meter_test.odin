package main

import "../../src/model"
import "core:fmt"
import "core:os"
import "core:testing"

@(test)
linked_pattern_grid :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-placement-grid-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	e.device = false
	g := &e.grid
	// This placement starts exactly on the 7/8 change. Its first song
	// bar ends after 821 ticks, well before the pattern's second page.
	edit(e, fmt.tprint(encode(struct {
				op, id: string,
				length: int,
			} {
				"pattern.resize",
				g.pattern.id,
				12000,
			}), note_cmd("note.insert", "hit", g.pattern.id, e.current.project.samples[0].id, {6955, 64, 99, 0}), linked_placement(g, 15379), `{"op":"meter.set","tick":15379,"numerator":7,"denominator":8},` + `{"op":"meter.set","tick":16200,"numerator":3,"denominator":4},` + `{"op":"meter.set","tick":26700,"numerator":6,"denominator":8}`, sep = ","))
	if !testing.expect(
		t,
		!e.error && len(e.current.project.clips) == 2,
		string(e.hint[:e.hint_size]),
	) {return}

	g.page, g.column = 1, 13
	reindex(g, e.current.project)
	testing.expect_value(t, page_tick(g) + g.column * STEP, 6960)
	rev := e.current.revision
	select_clip(e, 1)
	testing.expect_value(t, project_meter(e), model.Meter{4, 4})
	testing.expect(t, bar_ticks(e) == 3360 && beat_ticks(e) == 480 && g.meter == model.Meter{7, 8})
	testing.expect(t, g.page == 2 && g.column == 1 && page_steps(g) == 14 && pages(g) == 4)
	testing.expect(t, g.rows[0][1].top == &g.pattern.notes[0])
	testing.expect_value(t, page_tick(g) + g.column * STEP, 6960)
	testing.expect_value(t, e.current.revision, rev)

	// Shift in actual song meter leaves the reusable pattern grid alone.
	e.tick = 26701
	testing.expect_value(
		t,
		model.meter_at(model.meter_map(e.current.project), e.tick),
		model.Meter{6, 8},
	)
	e.view, e.roll.grid = .Roll, 6
	testing.expect_value(t, roll_window(e), Time_Window{6720, 3360})
	testing.expect_value(t, snap_width(roll_snap(e), 6720 + 2880), 480)
	dispatch(e, {op = .Quantize, delta = 100})
	testing.expect_value(t, g.pattern.notes[0].tick, 6720)
	dispatch(e, {op = .Undo})
	testing.expect_value(t, g.pattern.notes[0].tick, 6955)

	// A pending paint intent belongs to the original placement, including
	// when the user switches to another occurrence before it runs.
	q := step_intent(e, {op = .Toggle, row = 0, col = 2})
	select_clip(e, 0)
	if !testing.expect(t, resume_one(e, q) && len(g.pattern.notes) == 2) {return}
	testing.expect_value(t, g.pattern.notes[1].tick, 7200)
	dispatch(e, {op = .Undo})
	select_clip(e, 1)
	show_cursor(e, 6955, 64)
	mark_note(&e.roll.selection, 0)
	select_clip(e, 0)
	testing.expect(t, e.roll.focused && e.roll.cursor == 6955 && has_note(&e.roll.selection, 0))
	select_clip(e, 1)

	// A marker after the clip must not recall a cursor the musician
	// deliberately scrolled away from.
	set_roll_window(e, {14.5, 1050})
	edit(e, `{"op":"meter.set","tick":32768,"numerator":5,"denominator":4}`)
	testing.expect_value(t, roll_window(e), Time_Window{14.5, 1050})

	// Keep the focused note visible even when a wide pinch window must
	// shrink, and preserve content across a change of the active meter.
	set_roll_window(e, {0, 4 * 3360})
	edit(e, `{"op":"meter.set","tick":15379,"numerator":3,"denominator":4}`)
	testing.expect(
		t,
		!e.error && e.roll.focused && e.roll.cursor == 6955 && has_note(&e.roll.selection, 0),
	)
	testing.expect_value(t, bar_ticks(e), 2880)
	testing.expect_value(t, beat_ticks(e), 960)
	q = step_intent(e, {op = .Toggle, row = 0, col = 2})
	edit(e, encode(struct {
			op, id, track: string,
			tick:          int,
		}{"clip.move", "linked", g.clip.track, 26700}))
	if !testing.expect(t, !e.error && g.clip.tick == 26700) {return}
	testing.expect(t, e.roll.focused && has_note(&e.roll.selection, 0))
	testing.expect_value(t, bar_ticks(e), 2880)
	testing.expect_value(t, beat_ticks(e), 480)
	// Equal bar length is insufficient if a 3/4 beat became an eighth.
	testing.expect(t, !resume_one(e, q))
	edit(e, `{"op":"meter.set","tick":26700,"numerator":1,"denominator":16}`)
	testing.expect(t, g.meter == model.Meter{1, 16} && e.roll.focused)
	first, last := visible_ticks(roll_window(e))
	testing.expect(t, first <= 6955 && last > 6955 && last - first <= 4 * STEP)
	testing.expect_value(t, g.pattern.notes[0].tick, 6955)
	edit(
		e,
		fmt.tprint(
			`{"op":"meter.set","tick":26700,"numerator":12,"denominator":8}`,
			encode(struct {
					op, id, pattern: string,
				}{"note.remove", "hit", g.pattern.id}),
			sep = ",",
		),
	)
	testing.expect(t, !e.error && e.roll.selection.count == 0 && !e.roll.focused)

	// Watch handoff accepts 24-step columns and a zoom narrower than
	// the opening quarter-note beat.
	g.column = 22
	set_roll_window(e, {4990.375, 541.5})
	reload := fmt.tprintf("%s/reload", dir)
	if !testing.expect(
		t,
		os.write_entire_file(reload, "go") == nil && watch_save(e, dir, "2"),
	) {return}
	view := e.nav.piano
	select_clip(e, 0)
	testing.expect(t, watch_read(e, dir))
	testing.expect(t, g.clip.id == "linked" && g.column == 22 && beat_ticks(e) == 480)
	testing.expect_value(t, e.nav.piano, view)
}

@(test)
pattern_meter_gesture_owner :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-placement-gesture-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	if !init_held_editor(t, e, dir) {return}
	defer close_editor(e)
	e.device = false
	edit(
		e,
		fmt.tprint(
			linked_placement(&e.grid, 5000),
			`{"op":"meter.set","tick":5000,"numerator":7,"denominator":8}`,
			sep = ",",
		),
	)
	if !testing.expect(t, !e.error) {return}
	c := Canvas {
		w  = 1060,
		h  = 680,
		mx = LEFT + 15,
		my = HEADER + 330,
	}
	rev := e.current.revision
	press(&c, e, {op = .Toggle, row = 0, col = 8}, false)
	testing.expect(t, e.drag.stroke.active)
	select_clip(e, 1)
	release(e)
	testing.expect(t, e.current.revision == rev && len(e.grid.pattern.notes) == 0)
	e.view = .Roll
	press(&c, e, {op = .Pitch, row = 62, col = 4, delta = -1}, false)
	testing.expect(t, e.drag.roll.mode == .Write)
	select_clip(e, 0)
	release(e)
	testing.expect(t, e.current.revision == rev && len(e.grid.pattern.notes) == 0)
	gesture_time(e, .Roll, 0.5, 2, 0)
	select_clip(e, 1)
	testing.expect(t, .Roll not_in e.nav.pending.changed)
}

@(private = "file")
linked_placement :: proc(g: ^Grid, tick: int) -> string {
	return encode(struct {
		op, source, id: string,
		tick:           int,
		linked:         bool,
	}{"clip.duplicate", g.clip.id, "linked", tick, true})
}

@(test)
pattern_opening_meter :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-opening-meter-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer {os.remove_all(dir); delete(dir)}
	e := new(Editor)
	defer free(e)
	if !init_composer(t, e, dir) {return}
	defer close_editor(e)
	e.device = false
	edit(
		e,
		`{"op":"project.meter","numerator":7,"denominator":8},` +
		`{"op":"meter.set","tick":1,"numerator":1,"denominator":16}`,
	)
	if !testing.expect(t, !e.error && e.grid.clip == nil) {return}
	e.tick = 1
	testing.expect_value(t, arrangement_bar(e, 0).end, 1)
	testing.expect_value(t, e.grid.meter, model.Meter{7, 8})
	testing.expect_value(t, bar_ticks(e), 3360)
	rev := e.current.revision
	// The blank editor shows a whole nominal bar. Even the last visible
	// step is playable when the conductor starts with a one-tick pickup.
	dispatch(e, {op = .SeedStep, col = 13 * STEP, delta = 60})
	if !testing.expect(t, e.current.revision == rev + 1 && e.grid.pattern != nil) {return}
	testing.expect(t, e.grid.pattern.length == 3360 && e.grid.pattern.notes[0].tick == 13 * STEP)
	dispatch(e, {op = .Undo})
	testing.expect(t, e.grid.clip == nil && bar_ticks(e) == 3360)
}
