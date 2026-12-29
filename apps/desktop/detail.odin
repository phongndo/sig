package main

import "../../src/model"
import "core:fmt"

detail :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	g := &e.grid
	y := l.split
	fill(c, {SIDE, 0, c.w - SIDE, TABS}, c.theme.bg)
	if e.view == .Mixer {mixer(c, e, l, a); return}
	if g.pattern == nil || len(g.rows) == 0 {
		if g.pattern == nil {
			label(
				c,
				{SIDE + 28, y + 80, 480, 28},
				"Select a clip or create a track to start editing.",
				c.theme.dim,
			)
		} else {
			label(
				c,
				{SIDE + 28, y + 80, 480, 28},
				"Drop a PCM WAV into the window to add a sound.",
				c.theme.dim,
			)
			if action_button(c, {SIDE + 28, y + 123, 138, 34}, .Plus, "Import WAV", true) {a^ = {
					op = .Import,
				}}
		}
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
		label(c, {xx + 14, 0, x - xx - 20, TABS}, g.pattern.name, c.theme.fg, .Bold)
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
		guides := Box{SIDE + 12, y + 52, 94, 22}
		if over(c, guides) {fill(c, guides, c.theme.focus); a^ = {
				op = .Guides,
			}}
		label(
			c,
			guides,
			"Guides off" if e.hide_guides else "Guides on",
			c.theme.dim if e.hide_guides else c.theme.accent,
			.Caption,
			true,
		)
		roll_ruler(c, e, l, a)
		piano(c, e, l, a)
		velocity(c, e, l, a)
		return
	}
	label(c, {SIDE + 18, y + 48, 118, 30}, "SOUND", c.theme.soft, .Small)
	active := (e.tick - g.clip.tick - g.page * model.BAR)
	step := active / STEP if active >= 0 && active < model.BAR else -1
	for col in 0 ..< 16 {
		b := cell(c.w, col, y + 48, 30)
		color: u32 = c.theme.fg if col % 4 == 0 else c.theme.soft
		if col ==
		   step {color = c.theme.playhead; fill(c, {b.x, b.y + b.h - 2, b.w, 2}, c.theme.playhead)}
		label(c, b, fmt.tprintf("%02d", col + 1), color, .Small, true)
		if over(c, b) {a^ = {
				op    = .Seek,
				seek  = .Steps,
				delta = g.clip.tick + g.page * model.BAR + col * STEP,
			}}
	}
	steps(c, e, l, a, step)
	velocity(c, e, l, a)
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
		   e.grid.page * model.BAR + col * STEP < e.grid.pattern.length {
			return {velocity = st.values[col], count = 1}
		}
		return {}
	}
	tick, v := n.tick, n.velocity
	if painting && st.velocity {v = st.values[col]}
	if st.timing && row == st.row && col == e.drag.col {
		tick = e.drag.value
		target := step_column(tick, e.grid.pattern.length)
		return {n, v, hit.count, tick % model.BAR - target * STEP}
	}
	return {n, v, hit.count, tick - (e.grid.page * model.BAR + col * STEP)}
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
	col := step_column(d.value, e.grid.pattern.length)
	offset := d.value % model.BAR - STEP * col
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
	mark := inset(pad, 2)
	ink := tint(c.theme.dim, col, 68)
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
	visible := max(1, (l.velocity - l.pad_top) / l.pad_height)
	follow_row(g, visible)
	if len(g.rows) > visible {
		if tool(c, {LEFT - 65, l.pad_top - 27, 24, 24}, .Left) {a^ = {
				op    = .Row,
				delta = -1,
			}}
		if tool(c, {LEFT - 36, l.pad_top - 27, 24, 24}, .Right) {a^ = {
				op    = .Row,
				delta = 1,
			}}
	}
	for i in g.first ..< min(len(g.rows), g.first + visible) {
		y := l.pad_top + (i - g.first) * l.pad_height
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
		for j in 0 ..< 16 {
			pad := cell(c.w, j, y + 1, l.pad_height - 2)
			v := step_view(e, i, j)
			base: u32 = c.theme.panel if j / 4 % 2 == 0 else tint(c.theme.panel, c.theme.focus, 45)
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
			   j == step_column(e.drag.value, g.pattern.length) {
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
	label(c, {SIDE + 18, y + 8, 62, 23}, "Velocity", c.theme.fg, .Bold)
	if e.view == .Steps {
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
	label(c, {SIDE + 18, y + 30, GUTTER - 24, 21}, sounding_name(e, e.grid.row), col, .Caption)
	if h > 80 {
		caption := "1  –  127"
		if e.drag.action.op == .NoteLevel {caption = fmt.tprintf("Velocity   %d", e.drag.value)}
		label(c, {SIDE + 18, y + 54, GUTTER - 20, 22}, caption, c.theme.soft, .Small)
	}
	if e.view == .Roll {piano_levels(c, e, l, a, col); return}
	for j in 0 ..< 16 {
		b := cell(c.w, j, y + 11, h - 22)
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
		fill(c, {b.x + 3, b.y + b.h - height, 2, height}, col)
		fill(c, {b.x, b.y + b.h - height - 2, 8, 4}, col)
		fill(c, {b.x + 5, b.y + b.h - height, b.w - 5, 1}, tint(c.theme.bg, col, 28))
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
	if e.roll.center || (e.visible_keys != l.keys && e.drag.action.op == .None) {
		e.visible_keys = l.keys
		focus_pitch(e)
		if e.roll.focused &&
		   e.roll.selection.count == 1 &&
		   (e.roll.pitch < e.base || e.roll.pitch >= e.base + l.keys) {
			e.base = clamp(e.roll.pitch - l.keys / 2, 0, 128 - l.keys)
		}
		e.roll.center = false
	}
	base := clamp(e.base, 0, 128 - l.keys)
	e.base = base
	color := sample_color(c, g.row)
	for i in 0 ..< l.keys {
		key := base + l.keys - 1 - i
		black := key % 12 in bit_set[0 ..= 11]{1, 3, 6, 8, 10}
		y := l.pad_top + i * l.height
		fill(
			c,
			{LEFT, y, c.w - LEFT - PAD, l.height - 1},
			c.theme.panel if black else c.theme.focus,
		)
		b := Box{SIDE + 18, y, GUTTER - 26, l.height - 1}
		if over(c, b) {a^ = {
				op    = .Key,
				delta = key,
				row   = g.row,
			}}
		if !black {fill(c, b, c.theme.hover if key % 12 == 0 else c.theme.rule)}
		w := b.w * 2 / 3 if black else b.w
		if black || over(c, b) {fill(c, {b.x, y, w, b.h}, color if over(c, b) else c.theme.strip)}
		label(
			c,
			{b.x + 8, y, w - 10, b.h},
			key_name(key),
			c.theme.ink if over(c, b) else (c.theme.fg if key % 12 == 0 else c.theme.dim),
			.Small,
		)
		if key % 12 == 0 {fill(c, {LEFT, y + l.height - 1, c.w - LEFT - PAD, 1}, c.theme.hover)}
	}
	roll_grid(c, e, l, a)
}


// Reference notes use absolute arrangement time. Their hit boxes never
// intercept clicks and the velocity lane stays exclusive to the active sound.
guides :: proc(c: ^Canvas, e: ^Editor, l: Layout, base: int) {
	p := e.current.project
	g := &e.grid
	view := roll_window(e)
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
			if end <= start ||
			   at >= last ||
			   note.key < base ||
			   note.key >= base + l.keys {continue}
			x := LEFT + max(0, time_x(view, at, c.w - LEFT - PAD))
			y := l.pad_top + (base + l.keys - 1 - note.key) * l.height
			right := LEFT + min(c.w - LEFT - PAD, time_x(view, end, c.w - LEFT - PAD))
			if right > x + 2 {fill(c, {x + 1, y + l.height / 2 - 2, right - x - 2, 4}, col)}
			count += 1
			if count >= 1024 {return}
		}
	}
}
// Fan notes at a shared onset into separate handles. Index by tick so
// performed notes between steps remain visible and independently editable.
piano_levels :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action, color: u32) {
	g := &e.grid
	id := e.current.project.samples[g.row].id
	view := roll_window(e)
	start, last := visible_ticks(view)
	ticks := last - start
	total, seen: [4 * model.BAR]u16
	for note in g.pattern.notes {
		at := note.tick - start
		if note.sample == id && at >= 0 && at < ticks {total[at] += 1}
	}
	span, h := c.w - LEFT - PAD, l.bottom - l.velocity - 22
	for n, i in g.pattern.notes {
		at := n.tick - start
		if n.sample != id || at < 0 || at >= ticks {continue}
		w := clamp((span * snap_ticks(e) / ticks - 4) / int(total[at]), 3, 20)
		x := LEFT + time_x(view, n.tick, span) + 3 + int(seen[at]) * w
		seen[at] += 1
		if x >= c.w - PAD {continue}
		b := Box{x, l.velocity + 11, min(w, c.w - PAD - x), h}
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
