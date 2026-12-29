package main

import "../../src/model"
import pref "../../src/preferences"
import "core:fmt"

detail :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	g := &e.grid
	y := l.split
	fill(c, {SIDE, 0, c.w - SIDE, TABS}, c.theme.bg)
	if e.view == .Mixer {mixer(c, e, l, a); return}
	if e.view == .Steps && wave_active(e) {wave_editor(c, e, a); return}
	if g.pattern == nil || len(g.rows) == 0 {
		first_notes(c, e, l, a)
		return
	}
	x := c.w - 208
	if SIDE + c.tab_end <= x {
		if tool(c, {x, 2, 26, 28}, .Left, false, can_turn_page(e, false)) {a^ = {
				op    = .Bar,
				delta = -1,
			}}
		label(
			c,
			{x + 28, 0, 84, TABS},
			fmt.tprintf("%d – %d / %d", g.page + 1, g.page + roll_bars(e), pages(g)) if roll_bars(e) > 1 else fmt.tprintf("Bar  %d / %d", g.page + 1, pages(g)),
			c.theme.fg,
			.Caption,
			true,
		)
		if tool(c, {x + 115, 2, 26, 28}, .Right, false, can_turn_page(e, true)) {a^ = {
				op    = .Bar,
				delta = 1,
			}}
	}
	pat_color := track_color(c, model.index(e.current.project.tracks, g.clip.track))
	start := SIDE + c.tab_end + 10
	xx := max(start, x - 196)
	if x - xx > 54 {
		fill(c, {xx, 12, 8, 8}, pat_color)
		title := Box{xx + 14, 0, x - xx - 20, TABS}
		if len(e.current.project.meter_points) > 0 && title.w >= 112 {
			// The transport shows the signature at the playhead. This grid
			// belongs to the clip, regardless of where playback is now.
			title.w -= 72
			m := g.meter
			text := fmt.tprintf("Grid  %d/%d", m.numerator, m.denominator)
			label(c, {x - 73, 0, 68, TABS}, text, c.theme.dim, .Small, true)
			fitted_label(c, title, g.pattern.name, c.theme.fg, .Bold)
		} else {
			label(c, title, g.pattern.name, c.theme.fg, .Bold)
		}
	}
	if xx > start + 124 && e.view == .Steps {
		b := Box{xx - 123, 4, 112, 24}
		if over(c, b) {fill(c, b, c.theme.focus); a^ = {
				op    = .Quantize,
				delta = 100,
			}}
		label(c, b, "Quantize   1/16", c.theme.dim, .Caption, true)
	}
	if e.view == .Roll {roll_toolbar(c, e, l, a); y += 34}
	fill(c, {SIDE, y + 48, c.w - SIDE, 30}, c.theme.bg)
	if e.view == .Roll {
		guides := Box{SIDE + 12, y + 52, 114, 22}
		if over(c, guides) {fill(c, guides, c.theme.focus); a^ = {
				op = .Guides,
			}}
		gmode := e.settings.current.guide_mode
		gtext := "Guides: Off"
		if !e.hide_guides {
			gtext = "Guides: Song" if gmode == .Arrangement else "Guides: Pattern"
		}
		label(c, guides, gtext, c.theme.dim if e.hide_guides else c.theme.accent, .Caption, true)
		roll_ruler(c, e, l, a)
		piano(c, e, l, a)
		// Keep a controller on the exact endpoint visible and editable.
		edge := roll_x(c, e, g.pattern.length)
		if e.roll.data.lane != .Velocity {pattern_edge(c, l, edge)}
		velocity(c, e, l, a)
		if e.roll.data.lane == .Velocity {pattern_edge(c, l, edge)}
		return
	}
	if e.wave_steps && wave_eligible(e) {
		wave_switch(c, {SIDE + 9, y + 50, 111, 26}, .Wave, a)
	} else {
		label(c, {SIDE + 18, y + 48, 118, 30}, "SOUND", c.theme.soft, .Small)
	}
	bar, beat := bar_ticks(e), beat_ticks(e) / STEP
	first, columns := page_tick(g), page_steps(g)
	active := e.tick - g.clip.tick - first
	step := active / STEP if active >= 0 && active < min(bar, g.pattern.length - first) else -1
	step_labels(c, g, y, a, bar, beat, columns, first, step)
	steps(c, e, l, a, step)
	velocity(c, e, l, a)
	if columns < bar / STEP {
		pattern_edge(c, l, LEFT + (c.w - PAD - LEFT) * columns / (bar / STEP))
	}
}

step_labels :: proc(
	c: ^Canvas,
	g: ^Grid,
	y: int,
	a: ^Action,
	bar, beat, columns, first, step: int,
) {
	// Thin labels in powers of two on dense meters. The actual cells
	// and scrub targets stay at sixteenth-note resolution.
	stride := 1
	for stride * max(1, c.w - LEFT - PAD) < 21 * (bar / STEP) {stride *= 2}
	for col in 0 ..< columns {
		b := cell(c.w, col, y + 48, 30, g.meter)
		color: u32 = c.theme.fg if col % beat == 0 else c.theme.soft
		if col == step {
			color = c.theme.playhead
			fill(c, {b.x, b.y + b.h - 2, b.w, 2}, c.theme.playhead)
		}
		if col % stride == 0 {
			title := b
			if stride > 1 {title.w = min(c.w - PAD - b.x, 21)}
			label(c, title, fmt.tprintf("%02d", col + 1), color, .Small, stride == 1)
		}
		if g.clip != nil && over(c, b) {a^ = {
				op    = .Seek,
				seek  = .Steps,
				delta = g.clip.tick + first + col * STEP,
			}}
	}
}

// Show the inactive tail instead of stretching the final notes to fill
// a partial bar. Keep the ruler and the velocity lane on the same edge.
pattern_edge :: proc(c: ^Canvas, l: Layout, x: int) {
	w := c.w - PAD - x
	if w <= 0 || x < LEFT {return}
	top := l.pad_top - 30
	fill(c, {x, top, c.w - x, l.bottom - top}, c.theme.bg)
	fill(c, {x, top + 7, 1, l.bottom - top - 7}, c.theme.rule)
	if w >= 75 {label(c, {x + 7, top, w - 7, 30}, "Pattern end", c.theme.soft, .Small)}
}

// All three views of a step (pad, velocity and hint) use one hit. A paint
// stroke skips occupied steps, and an erase peels off just the top voice.
Step_View :: struct {
	note:                    ^model.Note,
	velocity, count, offset: int,
}

step_view :: proc(e: ^Editor, row, col: int) -> Step_View {
	hit := e.grid.rows[row][col]
	n := hit.top
	st := &e.drag.stroke
	painting := st.active && row == st.row && st.values[col] != 0
	if painting && st.erase {n = hit.under; hit.count -= 1}
	if n == nil {
		if painting &&
		   !st.erase &&
		   !st.velocity &&
		   page_tick(&e.grid) + col * STEP < e.grid.pattern.length {
			return {velocity = st.values[col], count = 1}
		}
		return {}
	}
	tick, v := n.tick, n.velocity
	if painting && st.velocity {v = st.values[col]}
	if st.timing && row == st.row && col == e.drag.col {
		tick = e.drag.value
		target := step_column(tick, e.grid.pattern.length, bar_ticks(e))
		return {n, v, hit.count, tick % bar_ticks(e) - target * STEP}
	}
	return {n, v, hit.count, tick - (page_tick(&e.grid) + col * STEP)}
}

current_velocity :: proc(e: ^Editor, row, col: int) -> int {
	return step_view(e, row, col).velocity
}

step_timing :: proc(offset: int) -> string {
	if offset == 0 {return "On grid"}
	if abs(offset) == 1 {return fmt.tprintf("%+d tick", offset)}
	return fmt.tprintf("%+d ticks", offset)
}

step_hint :: proc(e: ^Editor, a: Action) -> string {
	v := step_view(e, a.row, a.col)
	if v.note == nil {return help(a)}
	stack := fmt.tprintf("Top of %d   ·   ", v.count) if v.count > 1 else ""
	tip :=
		"Shift-click for piano roll   ·   Alt-drag for timing" if a.op == .Toggle else "Drag for velocity"
	return fmt.tprintf(
		"%s%s   ·   %s   ·   V%d   ·   %s   ·   ID %s",
		stack,
		key_name(v.note.key),
		step_timing(v.offset),
		v.velocity,
		tip,
		v.note.id,
	)
}

step_drag_hint :: proc(e: ^Editor) -> string {
	d := &e.drag
	col := step_column(d.value, e.grid.pattern.length, bar_ticks(e))
	offset := d.value % bar_ticks(e) - STEP * col
	delta := d.value - d.initial
	unit := "tick" if abs(delta) == 1 else "ticks"
	return fmt.tprintf(
		"Move %+d %s   ·   Step %02d   ·   %s   ·   Esc to cancel",
		delta,
		unit,
		col + 1,
		step_timing(offset),
	)
}

step_mark :: proc(c: ^Canvas, pad: Box, base, col: u32, v: Step_View) {
	ink := tint(c.theme.dim, col, 68)
	if pad.w < 8 {
		h := max(2, (pad.h - 4) * v.velocity / 127)
		fill(c, {pad.x, pad.y + pad.h - 2 - h, pad.w, h}, ink)
		return
	}
	mark := inset(pad, 2)
	fill(c, mark, tint(base, ink, 12 + v.velocity * 33 / 127))
	fill(c, {mark.x, mark.y, 2, mark.h}, ink)
	if mark.w > 8 {
		len_v := max(1, (mark.w - 8) * v.velocity / 127)
		fill(c, {mark.x + 5, mark.y + mark.h - 3, len_v, 2}, ink)
	}
	if v.count > 1 {
		count := fmt.tprint(v.count)
		if len(count) * 7 > mark.w - 1 {count = "+"}
		label(c, {mark.x + 1, mark.y - 1, mark.w - 1, mark.h}, count, c.theme.fg, .Small, true)
	}
	if v.offset != 0 {
		w := clamp(mark.w / 3, 3, 8)
		x := mark.x if v.offset < 0 else mark.x + mark.w - w
		fill(c, {x, mark.y, w, 2}, c.theme.fg)
	}
}

steps :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action, step: int) {
	g := &e.grid
	r := sequencer_rows(e, SIDE, 0, c.w - SIDE, l)
	if r.v == nil {return}
	if rows_limit(r) > 0 {
		if tool(c, {LEFT - 65, l.pad_top - 27, 24, 24}, .Up) {a^ = {
				op    = .Row,
				delta = -1,
			}}
		if tool(c, {LEFT - 36, l.pad_top - 27, 24, 24}, .Down) {a^ = {
				op    = .Row,
				delta = 1,
			}}
	}
	beat, columns := beat_ticks(e) / STEP, page_steps(g)
	sequencer_follow(e, r)
	paint := rows_begin(c, r, PAD)
	defer rows_end(c, r, paint)
	for i in paint.first ..< paint.end {
		y := paint.y + (i - paint.first) * r.step
		b := Box{SIDE, y, GUTTER, l.pad_height}
		col := sample_color(c, i)
		active := i == g.row
		if over(c, b) || active {
			fill(c, {SIDE, y, c.w - SIDE, b.h}, c.theme.focus)
			if over(c, b) {a^ = {
					op    = .Preview,
					row   = i,
					delta = 60,
				}}
		}
		fill(c, {SIDE + 8, y + 4, 2, b.h - 8}, col)
		label(c, {SIDE + 11, y, 25, b.h}, fmt.tprintf("%02d", i + 1), c.theme.soft, .Small, true)
		label(
			c,
			{SIDE + 40, y, GUTTER - 96, b.h},
			sounding_name(e, i),
			c.theme.fg if active else c.theme.dim,
			.Body,
		)
		listen_lane(c, e, a, i, b)
		for j in 0 ..< columns {
			pad := cell(c.w, j, y + 1, l.pad_height - 2, g.meter)
			v := step_view(e, i, j)
			base: u32 =
				c.theme.panel if j / beat % 2 == 0 else tint(c.theme.panel, c.theme.focus, 45)
			if active {base = tint(base, c.theme.fg, 4)}
			if j == step {base = tint(base, c.theme.playhead, 10)}
			hot := over(c, pad)
			if hot {
				a^ = {
					op  = .Toggle,
					row = i,
					col = j,
				}
				base = c.theme.hover
			}
			fill(c, pad, base)
			if v.velocity > 0 {step_mark(c, pad, base, col, v)}
			if e.drag.stroke.timing &&
			   i == e.drag.row &&
			   j == step_column(e.drag.value, g.pattern.length, bar_ticks(e)) {
				outline(c, pad, c.theme.accent)
			} else if active && j == g.column {outline(c, pad, c.theme.fg)}

		}
	}
}

velocity :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	y := l.velocity
	h := l.bottom - y
	col := sample_color(c, e.grid.row)
	fill(c, {SIDE, y, c.w - SIDE, h}, c.theme.bg)
	fill(c, {SIDE, y, c.w - SIDE, 1}, c.theme.rule)
	if e.view == .Roll {
		lane_button(c, e, l, a)
		if e.roll.data.lane != .Velocity {controller_lane(c, e, l, a); return}
	} else {
		label(c, {SIDE + 18, y + 8, 62, 23}, "Velocity", c.theme.fg, .Bold)
		j := e.grid.column
		if a.op == .Toggle && a.row == e.grid.row && !e.drag.stroke.active {j = a.col}
		v := step_view(e, e.grid.row, j)
		if v.note != nil {
			label(
				c,
				{SIDE + 82, y + 8, GUTTER - 84, 23},
				fmt.tprintf("%s   %s", key_name(v.note.key), step_timing(v.offset)),
				c.theme.dim,
				.Small,
			)
		}
	}
	if h >= 50 ||
	   e.view ==
		   .Steps {label(c, {SIDE + 18, y + 30, GUTTER - 24, 21}, sounding_name(e, e.grid.row), col, .Caption)}
	if h > 80 {
		caption := "1  –  127"
		if e.drag.action.op == .NoteLevel {caption = fmt.tprintf("Velocity   %d", e.drag.value)}
		label(c, {SIDE + 18, y + 54, GUTTER - 20, 22}, caption, c.theme.soft, .Small)
	}
	if e.view == .Roll {piano_levels(c, e, l, a, col); return}
	for j in 0 ..< page_steps(&e.grid) {
		b := cell(c.w, j, y + 11, h - 22, e.grid.meter)
		v := current_velocity(e, e.grid.row, j)
		fill(c, {b.x, b.y + b.h - 1, b.w, 1}, c.theme.hover)
		if over(c, b) {
			fill(c, b, c.theme.focus)
			a^ = {
				op    = .Velocity,
				row   = e.grid.row,
				col   = j,
				delta = clamp(127 * (b.y + b.h - c.my) / b.h, 1, 127),
			}
		}
		if v == 0 {continue}
		height := max(2, v * b.h / 127)
		fill(c, {b.x + min(3, (b.w - 1) / 2), b.y + b.h - height, min(2, b.w), height}, col)
		fill(c, {b.x, b.y + b.h - height - 2, min(8, b.w), 4}, col)
		if b.w > 5 {fill(c, {b.x + 5, b.y + b.h - height, b.w - 5, 1}, tint(c.theme.bg, col, 28))}
		if b.w >=
		   40 {label(c, {b.x + 12, b.y + b.h - height - 10, b.w - 14, 20}, fmt.tprint(v), c.theme.dim, .Small)}
	}
}

key_name :: proc(key: int) -> string {
	names := [12]string{"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}
	return fmt.tprintf("%s%d", names[key % 12], key / 12 - 1)
}

piano :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	g := &e.grid
	if tool(c, {LEFT - 66, l.pad_top - 27, 24, 24}, .Minus) {a^ = {
			op    = .Octave,
			delta = -12,
		}}
	if tool(c, {LEFT - 36, l.pad_top - 27, 24, 24}, .Plus) {a^ = {
			op    = .Octave,
			delta = 12,
		}}
	axis := pitch_rows(e, l)
	advance_rows(c, e, axis)
	rows := row_window(axis, l.pad_top, 128)
	saved := clip_music_rows(c, {SIDE, l.pad_top, c.w - SIDE, axis.span}, rows)
	defer restore_rows(c, saved)
	color := sample_color(c, g.row)
	pressed := pressed_pitches(e)
	hot := roll_key_hit(c, l, rows)
	if hot >= 0 {a^ = {
			op    = .Key,
			grip  = true,
			delta = hot,
			row   = g.row,
		}}
	smode := e.settings.current.scale_mode
	sroot := e.settings.current.scale_root
	for row in rows.first ..< rows.end {
		key := 127 - row
		black := key % 12 in bit_set[0 ..= 11]{1, 3, 6, 8, 10}
		y := row_y(rows, row)
		row_bg := c.theme.panel if black else c.theme.focus
		if smode != .None {
			in_scale := pref.scale_contains(sroot, smode, key)
			if in_scale {
				is_root := ((key - sroot) % 12 + 12) % 12 == 0
				row_bg = tint(row_bg, c.theme.accent, 14 if is_root else 6)
			} else {
				row_bg = tint(c.theme.bg, row_bg, 50)
			}
		}
		fill(c, {LEFT, y, c.w - LEFT - PAD, l.height - 1}, row_bg)
		b := Box{SIDE + 18, y, GUTTER - 26, l.height - 1}
		if !black {fill(c, b, c.theme.hover if key % 12 == 0 else c.theme.rule)}
		w := b.w * 2 / 3 if black else b.w
		lit := key in pressed
		if black || lit || hot == key {
			col := c.theme.accent if lit else (color if hot == key else c.theme.strip)
			fill(c, {b.x, y, w, b.h}, col)
		}
		if smode != .None && ((key - sroot) % 12 + 12) % 12 == 0 {
			fill(c, {b.x, y, 3, b.h}, c.theme.accent)
		}
		label(
			c,
			{b.x + 8, y, w - 10, b.h},
			key_name(key),
			c.theme.ink if lit || hot == key else (c.theme.fg if key % 12 == 0 else c.theme.dim),
			.Small,
		)
		if key % 12 == 0 {fill(c, {LEFT, y + l.height - 1, c.w - LEFT - PAD, 1}, c.theme.hover)}
	}
	roll_grid(c, e, l, a)
}


// Strict pattern isolation by default (Guide_Mode.Off).
// In .Pattern mode, only sibling sounds inside the SAME pattern are drawn as
// ghost notes — notes from Pattern 1 NEVER bleed into Pattern 2.
// In .Arrangement mode (opt-in), overlapping clips in arrangement time are drawn.
guides :: proc(c: ^Canvas, e: ^Editor, l: Layout, rows: Row_Window) {
	if e.hide_guides || e.settings.current.guide_mode == .Off {return}
	p := e.current.project
	g := &e.grid
	if g.pattern == nil || g.clip == nil {return}
	view := roll_window(e)
	if e.settings.current.guide_mode == .Pattern {
		start, last := visible_ticks(view)
		count := 0
		col := tint(c.theme.focus, c.theme.dim, 36)
		for note in g.pattern.notes {
			if note.sample == p.samples[g.row].id {continue}
			at := note.tick
			end := at + (note.duration if note.duration > 0 else STEP)
			row := 127 - note.key
			if end <= start || at >= last || row < rows.first || row >= rows.end {continue}
			x := LEFT + max(0, time_x(view, at, c.w - LEFT - PAD))
			y := row_y(rows, row)
			right := LEFT + min(c.w - LEFT - PAD, time_x(view, end, c.w - LEFT - PAD))
			if right > x + 2 {fill(c, {x + 1, y + l.height / 2 - 2, right - x - 2, 4}, col)}
			count += 1
			if count >= 1024 {return}
		}
		return
	}
	view.first += f64(g.clip.tick)
	start, last := visible_ticks(view)
	count := 0
	for clip, i in p.clips {
		if clip.tick >= last {continue}
		pat := &p.patterns[model.index(p.patterns, clip.pattern)]
		if clip.tick + model.clip_length(p, clip, pat.length) <= start {continue}
		if _, audio_clip := model.audio_clip(p, clip.id); audio_clip {continue}
		col := tint(c.theme.focus, track_color(c, model.index(p.tracks, clip.track)), 32)
		for note in pat.notes {
			if i == g.clip_index && note.sample == p.samples[g.row].id {continue}
			at := clip.tick + note.tick
			end := at + (note.duration if note.duration > 0 else STEP)
			row := 127 - note.key
			if end <= start || at >= last || row < rows.first || row >= rows.end {continue}
			x := LEFT + max(0, time_x(view, at, c.w - LEFT - PAD))
			y := row_y(rows, row)
			right := LEFT + min(c.w - LEFT - PAD, time_x(view, end, c.w - LEFT - PAD))
			if right > x + 2 {fill(c, {x + 1, y + l.height / 2 - 2, right - x - 2, 4}, col)}
			count += 1
			if count >= 1024 {return}
		}
	}
}
// Fan coincident onsets out from their projected pixel. Bound the scratch
// by window width rather than allocating by ticks in four long bars.
piano_levels :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action, color: u32) {
	g := &e.grid
	id := e.current.project.samples[g.row].id
	view := roll_window(e)
	start, last := visible_ticks(view)
	ticks := last - start
	span, h := c.w - LEFT - PAD, l.bottom - l.velocity - 22
	if span < 1 || ticks < 1 {return}
	right := min(c.w - PAD, roll_x(c, e, g.pattern.length))
	total, seen: [16 << 10]u16
	for note in g.pattern.notes {
		if note.sample == id && note.tick >= start && note.tick < last {
			total[min(len(total) - 1, time_x(view, note.tick, span))] += 1
		}
	}
	for n, i in g.pattern.notes {
		if n.sample != id || n.tick < start || n.tick >= last {continue}
		origin := time_x(view, n.tick, span)
		at := min(len(total) - 1, origin)
		w := clamp((span * snap_ticks(e) / ticks - 4) / int(total[at]), 3, 20)
		x := max(LEFT, min(LEFT + origin + 3, right - 3)) + int(seen[at]) * w
		seen[at] += 1
		if x >= right {continue}
		b := Box{x, l.velocity + 11, min(w, right - x), h}
		active := e.drag.action.op == .NoteLevel && e.drag.action.row == i
		value := e.drag.value if active else n.velocity
		if over(c, b) {a^ = {
				op    = .NoteLevel,
				row   = i,
				delta = clamp(127 * (b.y + h - c.my) / h, 1, 127),
			}}
		height := max(2, h * value / 127)
		fill(c, {x, b.y + h - height, max(1, b.w - 2), height}, tint(c.theme.bg, color, 53))
		fill(
			c,
			{x, b.y + h - height, max(1, b.w - 2), 3},
			c.theme.fg if active || over(c, b) || has_note(&e.roll.selection, i) else color,
		)
	}
}
