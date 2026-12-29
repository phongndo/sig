package main

// A blank arrangement accepts file drops, pointer edits and keyboard
// commands. No part of this empty view is stored until a musical edit.
first_arrangement :: proc(c: ^Canvas, l: Layout, a: ^Action) {
	if l.split < LANES + 32 {return}
	y := LANES + min(10, (l.split - LANES - 32) / 2)
	if action_button(c, {SIDE + 8, y, GUTTER - 16, 30}, .Plus, "Empty pattern") {
		a^ = {
			op = .First,
		}
	}
	x := LEFT + 14
	for entry in ([2]struct {
			title: string,
			icon:  Icon,
			op:    Operation,
		}{{"Import audio", .Sample, .ImportAudio}, {"Import MIDI", .Piano, .ImportMidi}}) {
		if x + 124 > c.w - PAD {break}
		if action_button(c, {x, y, 124, 30}, entry.icon, entry.title) {a^ = {
				op = entry.op,
			}}
		x += 128
	}
	if x + 188 <= c.w - PAD {
		label(
			c,
			{x + 8, y, c.w - x - 16, 30},
			"or drop files on the timeline",
			c.theme.dim,
			.Caption,
		)
	}
}

first_notes :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	g := &e.grid
	available := len(g.rows) > 0
	name := "Electric keys"
	if available {name = sounding_name(e, g.row)}
	// The editor uses its normal hit grid from the first gesture, including
	// triplet spacing and the smaller final cell in an odd time signature.
	bar, beat := bar_ticks(e), beat_ticks(e) / STEP
	first, columns := page_tick(g), bar / STEP
	if g.pattern != nil {columns = page_steps(g)}
	if e.view == .Roll {
		roll_toolbar(c, e, l, a)
		fill(c, {SIDE, l.pad_top - 30, c.w - SIDE, 30}, c.theme.bg)
		// Leave the octave stepper's independent hit area unobstructed.
		b := Box{SIDE + 8, l.pad_top - 28, GUTTER - 80, 26}
		if over(c, b) {
			fill(c, b, c.theme.hover)
			a^ = {
				op = .First if available else .AddKeys,
			}
		}
		fitted_label(c, {b.x + 6, b.y, b.w - 8, b.h}, name, c.theme.fg, .Caption)
		roll_ruler(c, e, l, a)
		piano(c, e, l, a)
		return
	}

	label(c, {SIDE + 18, l.split + 48, 118, 30}, "SOUND", c.theme.soft, .Small)
	step_labels(c, g, l.split, a, bar, beat, columns, first, -1)
	y := l.pad_top
	row := Box{SIDE, y, GUTTER, l.pad_height}
	fill(c, row, c.theme.focus)
	col := sample_color(c, g.row)
	fill(c, {SIDE + 8, y + 4, 2, row.h - 8}, col)
	if over(c, row) {
		fill(c, {SIDE + 11, y, GUTTER - 11, row.h}, c.theme.hover)
		a^ = {
			op = .First if available else .AddKeys,
		}
	}
	icon(c, {SIDE + 13, y, 24, row.h}, .Plus, col)
	fitted_label(c, {SIDE + 40, y, GUTTER - 46, row.h}, name, c.theme.fg, .Body)
	for j in 0 ..< columns {
		b := cell(c.w, j, y + 1, l.pad_height - 2, g.meter)
		dark := c.theme.panel if j / beat % 2 == 0 else tint(c.theme.panel, c.theme.focus, 45)
		fill(c, b, tint(dark, c.theme.fg, 4))
		if over(c, b) {
			a^ = {
				op    = .SeedStep,
				row   = g.row,
				col   = first + j * STEP,
				delta = 60,
			}
			outline(c, b, col)
		}
	}
	if l.bottom - y - row.h >= 36 {
		x := LEFT + 5
		fitted_label(
			c,
			{x, y + row.h + 6, c.w - x - 8, 26},
			"Click a step to start the pattern",
			c.theme.dim,
			.Caption,
		)
	}
}
