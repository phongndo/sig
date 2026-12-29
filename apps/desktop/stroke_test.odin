package main

import "../../src/api"
import "../../src/model"
import "core:encoding/json"
import "core:fmt"
import "core:testing"

@(private = "file")
parse_stroke_batch :: proc(t: ^testing.T, revision: int, commands: string) -> json.Array {
	payload := fmt.tprint(
		`{"version":1,"expected_revision":`,
		revision,
		`,"commands":[`,
		commands,
		`]}`,
		sep = "",
	)
	val, parse_err := json.parse(transmute([]byte)payload, .JSON, true, context.temp_allocator)
	if !testing.expectf(t, parse_err == nil, "invalid JSON batch: %v in %s", parse_err, payload) {
		return nil
	}
	obj, ok := val.(json.Object)
	if !testing.expect(t, ok, "expected JSON object") {return nil}
	// Verify schema/type compliance through the canonical API batch decoder.
	{
		context.allocator = context.temp_allocator
		_, err := api.batch(obj, "desktop", false)
		testing.expect_value(t, err, "")
	}
	arr, arr_ok := obj["commands"].(json.Array)
	testing.expect(t, arr_ok, "expected commands array")
	return arr
}

@(test)
stroke_paint_erase_velocity :: proc(t: ^testing.T) {
	p := model.Project {
		samples  = []model.Sample{{id = "kick"}, {id = "snare"}},
		patterns = []model.Pattern {
			{
				id = "pat",
				length = 2 * model.BAR,
				notes = []model.Note {
					{
						id = "n0",
						sample = "kick",
						tick = model.BAR + STEP * 1,
						key = 54,
						velocity = 98,
					},
					{
						id = "n1",
						sample = "kick",
						tick = model.BAR + STEP * 3,
						key = 67,
						velocity = 72,
					},
					{
						id = "sn",
						sample = "snare",
						tick = model.BAR + STEP * 2,
						key = 42,
						velocity = 80,
					},
				},
			},
		},
		clips    = []model.Clip{{id = "c", pattern = "pat"}},
	}
	g := Grid {
		page   = 1,
		row    = 0,
		column = 1,
	}
	reindex(&g, &p)
	defer delete(g.rows)
	snap := Snapshot {
		project  = &p,
		revision = 17,
	}

	// Single-cell parity with note_edit.
	testing.expect_value(
		t,
		stroke_commands(&g, &snap, {active = true, erase = true, row = 0, values = {1 = 1}}),
		note_edit(&g, &snap, 0),
	)
	testing.expect_value(
		t,
		stroke_commands(&g, &snap, {active = true, velocity = true, row = 0, values = {1 = 50}}),
		note_edit(&g, &snap, 50),
	)
	g.column = 2
	testing.expect_value(
		t,
		stroke_commands(&g, &snap, {active = true, row = 0, values = {2 = 108}}),
		note_edit(&g, &snap, 0),
	)
	g.column = 1

	// Ordinary paint skips existing notes, inserts empty cells, clamps velocities.
	paint_stroke := Stroke {
		active = true,
		row = 0,
		values = {0 = -5, 1 = 100, 2 = 108, 3 = 90, 4 = 200},
	}
	paint := stroke_commands(&g, &snap, paint_stroke)
	testing.expect_value(
		t,
		paint,
		`{"op":"note.insert","id":"step-18","pattern":"pat","sample":"kick","tick":3840,"key":60,"velocity":1},` +
		`{"op":"note.insert","id":"step-18-1","pattern":"pat","sample":"kick","tick":4320,"key":60,"velocity":108},` +
		`{"op":"note.insert","id":"step-18-2","pattern":"pat","sample":"kick","tick":4800,"key":60,"velocity":127}`,
	)
	testing.expect_value(t, len(parse_stroke_batch(t, snap.revision, paint)), 3)

	// Erase removes only present notes and skips empty cells.
	erase := stroke_commands(
		&g,
		&snap,
		{active = true, erase = true, row = 0, values = {0 = 1, 1 = 108, 2 = 50, 3 = -1}},
	)
	testing.expect_value(
		t,
		erase,
		`{"op":"note.remove","id":"n0","pattern":"pat"},{"op":"note.remove","id":"n1","pattern":"pat"}`,
	)
	testing.expect_value(t, len(parse_stroke_batch(t, snap.revision, erase)), 2)

	// Velocity overwrites existing notes (keeping id and key) and creates missing ones.
	vel := stroke_commands(
		&g,
		&snap,
		{active = true, velocity = true, row = 0, values = {1 = 44, 2 = 95, 3 = 127, 5 = 12}},
	)
	testing.expect_value(
		t,
		vel,
		`{"op":"note.update","id":"n0","pattern":"pat","sample":"kick","tick":4080,"key":54,"velocity":44},` +
		`{"op":"note.insert","id":"step-18","pattern":"pat","sample":"kick","tick":4320,"key":60,"velocity":95},` +
		`{"op":"note.update","id":"n1","pattern":"pat","sample":"kick","tick":4560,"key":67,"velocity":127},` +
		`{"op":"note.insert","id":"step-18-1","pattern":"pat","sample":"kick","tick":5040,"key":60,"velocity":12}`,
	)
	testing.expect_value(t, len(parse_stroke_batch(t, snap.revision, vel)), 4)

	// Targets stroke.row even when g.row differs, without mutating g or p.
	row1 := stroke_commands(
		&g,
		&snap,
		{active = true, velocity = true, row = 1, values = {2 = 64, 4 = 110}},
	)
	testing.expect_value(
		t,
		row1,
		`{"op":"note.update","id":"sn","pattern":"pat","sample":"snare","tick":4320,"key":42,"velocity":64},` +
		`{"op":"note.insert","id":"step-18","pattern":"pat","sample":"snare","tick":4800,"key":60,"velocity":110}`,
	)
	testing.expect_value(t, len(parse_stroke_batch(t, snap.revision, row1)), 2)
	testing.expect_value(t, g.row, 0)
	testing.expect_value(t, g.column, 1)
	testing.expect_value(t, g.page, 1)
	testing.expect_value(t, p.patterns[0].notes[0].velocity, 98)
	testing.expect_value(t, p.patterns[0].notes[2].velocity, 80)
}

@(test)
stroke_stacked_and_offgrid :: proc(t: ^testing.T) {
	p := model.Project {
		samples  = []model.Sample{{id = "wood"}},
		patterns = []model.Pattern {
			{
				id = "a",
				length = model.BAR,
				notes = []model.Note {
					{id = "bottom", sample = "wood", tick = STEP * 2, key = 48, velocity = 70},
					{id = "top", sample = "wood", tick = STEP * 2, key = 64, velocity = 110},
					{id = "off", sample = "wood", tick = STEP * 4 + 1, key = 72, velocity = 90},
					{id = "on", sample = "wood", tick = STEP * 6, key = 55, velocity = 85},
					{
						id = "step-10",
						sample = "wood",
						tick = STEP * 6 + 3,
						key = 59,
						velocity = 88,
					},
				},
			},
		},
		clips    = []model.Clip{{id = "c", pattern = "a"}},
	}
	g: Grid
	reindex(&g, &p)
	defer delete(g.rows)
	snap := Snapshot {
		project  = &p,
		revision = 9,
	}

	// Erase removes the last project hit in each occupied cell, regardless of timing.
	erase := stroke_commands(
		&g,
		&snap,
		{active = true, erase = true, row = 0, values = {2 = 1, 4 = 1, 6 = 1}},
	)
	testing.expect_value(
		t,
		erase,
		`{"op":"note.remove","id":"top","pattern":"a"},{"op":"note.remove","id":"off","pattern":"a"},` +
		`{"op":"note.remove","id":"step-10","pattern":"a"}`,
	)
	testing.expect_value(t, len(parse_stroke_batch(t, snap.revision, erase)), 3)

	// Paint skips stacked and off-grid hits, avoiding ID collisions on empty steps.
	paint := stroke_commands(
		&g,
		&snap,
		{active = true, row = 0, values = {2 = 100, 4 = 96, 5 = 96, 6 = 100}},
	)
	testing.expect_value(
		t,
		paint,
		`{"op":"note.insert","id":"step-10-1","pattern":"a","sample":"wood","tick":1200,"key":60,"velocity":96}`,
	)
	testing.expect_value(t, len(parse_stroke_batch(t, snap.revision, paint)), 1)

	// Velocity targets the same represented IDs at their actual onsets.
	vel := stroke_commands(
		&g,
		&snap,
		{active = true, velocity = true, row = 0, values = {2 = 55, 4 = 81}},
	)
	testing.expect_value(
		t,
		vel,
		`{"op":"note.update","id":"top","pattern":"a","sample":"wood","tick":480,"key":64,"velocity":55},` +
		`{"op":"note.update","id":"off","pattern":"a","sample":"wood","tick":961,"key":72,"velocity":81}`,
	)
	testing.expect_value(t, len(parse_stroke_batch(t, snap.revision, vel)), 2)
}

@(test)
stroke_malicious_ids :: proc(t: ^testing.T) {
	notes := make([dynamic]model.Note, 0, 24, context.temp_allocator)
	// Pre-occupy the base ID and sequential suffixes across another sample, another page, and off-grid ticks.
	append(&notes, model.Note{id = "step-6", sample = "other", tick = 0, key = 60, velocity = 100})
	append(
		&notes,
		model.Note{id = "step-6-0", sample = "other", tick = 1, key = 60, velocity = 100},
	)
	for i in 1 ..= 16 {
		append(
			&notes,
			model.Note {
				id = fmt.tprintf("step-6-%d", i),
				sample = "other" if i % 2 == 0 else "main",
				tick = model.BAR + i if i % 2 != 0 else i,
				key = 60,
				velocity = 100,
			},
		)
	}
	append(
		&notes,
		model.Note {
			id = "step-6-18",
			sample = "main",
			tick = model.BAR + STEP + 7,
			key = 60,
			velocity = 100,
		},
	)
	append(
		&notes,
		model.Note {
			id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
			sample = "other",
			tick = 5,
			key = 60,
			velocity = 100,
		},
	)

	p := model.Project {
		samples  = []model.Sample{{id = "main"}, {id = "other"}},
		patterns = []model.Pattern{{id = "p", length = 2 * model.BAR, notes = notes[:]}},
		clips    = []model.Clip{{id = "c", pattern = "p"}},
	}
	g: Grid
	reindex(&g, &p)
	defer delete(g.rows)
	snap := Snapshot {
		project  = &p,
		revision = 5,
	}

	full := Stroke {
		active = true,
		row    = 0,
	}
	for i in 0 ..< STEPS {full.values[i] = 40 + i * 5}

	cmds := stroke_commands(&g, &snap, full)
	arr := parse_stroke_batch(t, snap.revision, cmds)
	if !testing.expect_value(t, len(arr), STEPS) {return}

	existing := make(map[string]bool, len(notes), context.temp_allocator)
	for n in notes {existing[n.id] = true}
	seen := make(map[string]bool, STEPS, context.temp_allocator)
	for item, col in arr {
		obj := item.(json.Object)
		testing.expect_value(t, obj["op"].(string), "note.insert")
		id := obj["id"].(string)
		testing.expect(t, model.valid_id(id), "generated ID must be valid")
		testing.expect(t, id not_in existing, "generated ID collided with existing note")
		testing.expect(t, id not_in seen, "generated ID duplicated within stroke")
		seen[id] = true
		testing.expect_value(t, int(obj["tick"].(i64)), col * STEP)
		testing.expect_value(t, int(obj["velocity"].(i64)), 40 + col * 5)
	}
}

@(test)
stroke_guards_and_bounds :: proc(t: ^testing.T) {
	p := model.Project {
		samples  = []model.Sample{{id = "kick"}},
		patterns = []model.Pattern {
			{
				id = "short",
				length = 4 * STEP,
				notes = []model.Note {
					{id = "n", sample = "kick", tick = 0, key = 60, velocity = 100},
				},
			},
		},
		clips    = []model.Clip{{id = "c", pattern = "short"}},
	}
	g: Grid
	reindex(&g, &p)
	defer delete(g.rows)
	snap := Snapshot {
		project  = &p,
		revision = 0,
	}

	testing.expect_value(t, stroke_commands(nil, &snap, {row = 0, values = {1 = 100}}), "")
	testing.expect_value(t, stroke_commands(&g, nil, {row = 0, values = {1 = 100}}), "")
	testing.expect_value(t, stroke_commands(&g, &Snapshot{}, {row = 0, values = {1 = 100}}), "")
	testing.expect_value(t, stroke_commands(&g, &snap, {}), "")
	testing.expect_value(t, stroke_commands(&g, &snap, {row = -1, values = {1 = 100}}), "")
	testing.expect_value(t, stroke_commands(&g, &snap, {row = 1, values = {1 = 100}}), "")
	// Paint over only an existing note is a no-op.
	testing.expect_value(t, stroke_commands(&g, &snap, {row = 0, values = {0 = 100}}), "")
	// Erase over only empty cells is a no-op.
	testing.expect_value(
		t,
		stroke_commands(&g, &snap, {erase = true, row = 0, values = {1 = 1, 2 = 1}}),
		"",
	)
	// Cells at or past pattern.length are skipped.
	partial := stroke_commands(&g, &snap, {row = 0, values = {2 = 90, 3 = 91, 4 = 92, 15 = 93}})
	testing.expect_value(
		t,
		partial,
		`{"op":"note.insert","id":"step-1","pattern":"short","sample":"kick","tick":480,"key":60,"velocity":90},` +
		`{"op":"note.insert","id":"step-1-1","pattern":"short","sample":"kick","tick":720,"key":60,"velocity":91}`,
	)
	testing.expect_value(t, len(parse_stroke_batch(t, snap.revision, partial)), 2)

	// No pattern in grid.
	empty_grid: Grid
	testing.expect_value(t, stroke_commands(&empty_grid, &snap, {row = 0, values = {0 = 100}}), "")
}
