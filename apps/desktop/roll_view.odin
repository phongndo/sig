package main

import "../../src/model"
import "core:fmt"

roll_choice :: proc(e: ^Editor, kind: Roll_Menu, index: int) -> string {
	switch kind {
	case .Closed:
		return ""
	case .Length:
		if index ==
		   1 {return fmt.tprintf("Last  %s", unit(e.roll.last) if e.roll.has_last else "Grid")}
		labels := [9]string{"Grid", "", "One-shot", "1/32", "1/16", "1/8", "1/4", "1/2", "1 bar"}
		return labels[index]
	case .Grid:
		labels := [7]string{"1/16", "1/32", "1/16 T", "1/8 T", "1/8", "1/4 T", "1/4"}
		return labels[index]
	case .Span:
		labels := [3]string{"1 bar", "2 bars", "4 bars"}
		return labels[index]
	}
	return ""
}

roll_control :: proc(kind: Roll_Menu, y: int) -> Box {
	switch kind {
	case .Grid:
		return {SIDE + 14, y + 4, 110, 26}
	case .Length:
		return {SIDE + 132, y + 4, 162, 26}
	case .Span:
		return {SIDE + 302, y + 4, 92, 26}
	case .Closed:
		return {}
	}
	return {}
}

roll_index :: proc(e: ^Editor, kind: Roll_Menu) -> int {
	switch kind {
	case .Grid:
		return e.roll.grid
	case .Length:
		return e.roll.size
	case .Span:
		return e.roll.zoom
	case .Closed:
		return 0
	}
	return 0
}

roll_toolbar :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	y := l.split + 48
	fill(c, {SIDE, y, c.w - SIDE, 34}, c.theme.strip)
	for k, i in ([3]Roll_Menu{.Grid, .Length, .Span}) {
		b := roll_control(k, y)
		hot := over(c, b)
		fill(c, b, c.theme.hover if hot else c.theme.focus)
		prefix := [3]string{"Snap   ", "Length   ", ""}
		title := fmt.tprint(prefix[i], roll_choice(e, k, roll_index(e, k)), sep = "")
		if k == .Span {
			span := roll_window(e).span / model.BAR
			title = fmt.tprintf("%.2f bars", span)
			if span ==
			   f64(int(span)) {title = fmt.tprintf("%d bars", int(span)) if span > 1 else "1 bar"}
		}
		label(c, {b.x + 9, b.y, b.w - 27, b.h}, title, c.theme.fg, .Caption)
		icon(c, {b.x + b.w - 24, b.y, 20, b.h}, .Down, c.theme.dim)
		if hot {a^ = {
				op    = .RollMenu,
				delta = int(k),
			}}
	}
	b := Box{SIDE + 407, y + 4, 86, 26}
	if over(c, b) {fill(c, b, c.theme.hover); a^ = {
			op    = .Quantize,
			delta = 100,
		}}
	label(c, b, "Quantize", c.theme.dim, .Caption, true)
	fill(c, {b.x + b.w + 8, b.y + 3, 1, b.h - 6}, c.theme.hover)
	n := e.roll.selection.count
	if n > 0 {
		label(
			c,
			{b.x + 110, b.y, 100, b.h},
			fmt.tprintf("%d selected", n),
			c.theme.accent,
			.Caption,
		)
		right := c.w - PAD
		if tool(c, {right - 28, b.y, 28, b.h}, .Trash) {a^ = {
				op = .EraseNotes,
			}}
		if tool(c, {right - 60, b.y, 28, b.h}, .Repeat) {a^ = {
				op = .DuplicateNotes,
			}}
		shot := Box{right - 150, b.y, 82, b.h}
		if over(c, shot) {fill(c, shot, c.theme.hover); a^ = {
				op = .ToShot,
			}}
		label(c, shot, "One-shot", c.theme.dim, .Caption, true)
	} else {
		label(
			c,
			{b.x + 110, b.y, c.w - SIDE - 533, b.h},
			"Cmd drag to select    ·    Shift drag to copy",
			c.theme.soft,
			.Caption,
		)
	}
}

roll_popup :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	kind := e.roll.menu
	b := roll_control(kind, l.split + 48)
	count := 7 if kind == .Grid else (9 if kind == .Length else 3)
	b.y += b.h + 3; b.w = max(128, b.w)
	b.h = count * 26 + 8
	b.y = clamp(b.y, HEADER, c.h - FOOT - b.h - 1)
	a^ = {
		op    = .RollMenu,
		delta = int(Roll_Menu.Closed),
	}
	fill(c, inset(b, -1), c.theme.line)
	fill(c, b, c.theme.focus)
	for i in 0 ..< count {
		row := Box{b.x + 4, b.y + 4 + i * 26, b.w - 8, 26}
		if over(c, row) {fill(c, row, c.theme.hover); a^ = {
				op    = .RollOption,
				delta = i,
			}}
		active := roll_index(e, kind) == i
		if kind == .Span &&
		   e.nav.piano.span > 0 {active = e.nav.piano.span == f64((int(1) << uint(i)) * model.BAR)}
		if active {icon(c, {row.x, row.y, 24, row.h}, .Check, c.theme.accent)}
		label(
			c,
			{row.x + 27, row.y, row.w - 28, row.h},
			roll_choice(e, kind, i),
			c.theme.accent if active else c.theme.fg,
			.Caption,
		)
	}
}

note_box :: proc(e: ^Editor, tick, key, duration: int) -> Box {
	b := e.roll.bounds
	view := roll_window(e)
	start, last := visible_ticks(view)
	end := tick + (duration if duration > 0 else STEP)
	if tick >= last || end <= start || e.visible_keys == 0 {return {}}
	rows := key_window(e, b.y, b.h / e.visible_keys)
	row := 127 - key
	if row < rows.first || row >= rows.end {return {}}
	x := b.x + max(0, time_x(view, tick, b.w))
	right := b.x + min(b.w, time_x(view, end, b.w))
	x = min(b.x + b.w - 3, x)
	width := min(max(3, right - x - 2), b.x + b.w - x)
	return {x, row_y(rows, row) + 1, width, rows.step - 3}
}

hit_box :: proc(e: ^Editor, tick, key, duration: int, r: Box) -> bool {
	b := note_box(e, tick, key, duration)
	return b.w > 0 && b.x < r.x + r.w && b.y < r.y + r.h && r.x < b.x + b.w && r.y < b.y + b.h
}

outline :: proc(c: ^Canvas, b: Box, col: u32) {
	fill(c, {b.x, b.y, b.w, 1}, col)
	fill(c, {b.x, b.y + b.h - 1, b.w, 1}, col)
	fill(c, {b.x, b.y, 1, b.h}, col)
	fill(c, {b.x + b.w - 1, b.y, 1, b.h}, col)
}

paint_note :: proc(
	c: ^Canvas,
	e: ^Editor,
	a: ^Action,
	n: Phrase_Note,
	i: int,
	color: u32,
	selected, ghost: bool,
) {
	b := note_box(e, n.tick, n.key, n.duration)
	if b.w == 0 {return}
	hot := over(c, b) && !ghost
	right :=
		hot &&
		c.mx >= b.x + b.w - clamp(b.w / 4, 1, 9) &&
		f64(n.tick + max(n.duration, 1)) <= roll_window(e).first + roll_window(e).span
	if hot {a^ = {
			op    = .ResizeNote if right else .Pitch,
			row   = n.key,
			col   = (n.tick - e.grid.page * model.BAR) / snap_ticks(e),
			delta = i,
		}}
	lit := hot || e.drag.action.op == .NoteLevel && e.drag.action.row == i
	col := tint(c.theme.panel, color, 55 + n.velocity * 45 / 127)
	if ghost {col = tint(col, c.theme.panel, 32)}
	if lit {col = tint(col, c.theme.fg, 35)}
	if selected || ghost {
		fill(c, b, c.theme.fg if !ghost else c.theme.accent)
		b = inset(b, 1)
	}
	fill(c, b, col)
	if b.w > 28 {label(c, {b.x + 5, b.y, b.w - 8, b.h}, key_name(n.key), c.theme.ink, .Small)}
	if n.duration == 0 && b.w >= 13 {
		tri(
			c,
			b.x + b.w - 9,
			b.y + 4,
			b.x + b.w - 9,
			b.y + b.h - 4,
			b.x + b.w - 4,
			b.y + b.h / 2,
			tint(col, c.theme.ink, 58),
		)
	} else if b.w >= 12 {
		fill(
			c,
			{b.x + b.w - 5, b.y + 3, 2, b.h - 6},
			c.theme.ink if right else tint(col, c.theme.ink, 36),
		)
	}
}

roll_grid :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	g := &e.grid
	rows := row_window(pitch_rows(e, l), l.pad_top, 128)
	area := Box{LEFT, l.pad_top, c.w - LEFT - PAD, min(l.velocity - l.pad_top, 128 * l.height)}
	e.roll.bounds = area
	sample := e.current.project.samples[g.row]
	color := sample_color(c, g.row)
	view := roll_window(e)
	step := snap_ticks(e)
	_, last := visible_ticks(view)
	over_grid := over(c, area)
	// The grid stays anchored to the pattern, independent of playhead,
	// snap interval and fractional scroll. Clip each partial cell.
	for tick := int(view.first) / step * step; tick < last; tick += step {
		x := roll_x(c, e, tick)
		right := min(c.w - PAD, roll_x(c, e, tick + step))
		line_col: u32 = c.theme.bg
		if tick % model.BAR ==
		   0 {line_col = c.theme.soft} else if tick % model.PPQ == 0 {line_col = c.theme.hover}
		if x >= LEFT {fill(c, {x, area.y, 1, area.h}, line_col)}
		if over_grid && c.mx >= x && c.mx < right && tick < g.pattern.length {
			key := 127 - row_at(rows, c.my)
			a^ = {
				op    = .Pitch,
				row   = key,
				col   = (tick - g.page * model.BAR) / step,
				delta = -1,
			}
			left := max(LEFT, x + 1)
			fill(
				c,
				{left, row_y(rows, 127 - key) + 1, right - left - 1, l.height - 3},
				c.theme.hover,
			)
		}
	}
	if !e.hide_guides {guides(c, e, l, rows)}
	d := e.drag.roll
	for n, i in g.pattern.notes {
		if n.sample != sample.id {continue}
		selected := has_note(&e.roll.selection, i)
		moving := selected && e.drag.moved && (d.mode == .Move || d.mode == .Resize)
		if d.mode ==
		   .Marquee {selected = (selected && d.add) || hit_box(e, n.tick, n.key, n.duration, d.box)}
		if !moving {paint_note(c, e, a, phrase_note(n), i, color, selected, false)}
	}
	if e.drag.moved && (d.mode == .Move || d.mode == .Copy || d.mode == .Resize) {
		for n, i in g.pattern.notes {
			if !has_note(&e.roll.selection, i) {continue}
			paint_note(c, e, a, transformed(n, d, g.pattern.length), i, color, true, true)
		}
	}
	if d.mode ==
	   .Write {paint_note(c, e, a, {d.anchor, e.drag.row, default_velocity(e), d.duration}, -1, color, false, true)}
	if d.mode == .Marquee {outline(c, d.box, c.theme.accent)}
	if e.roll.focused && e.roll.selection.count == 0 && d.mode == .None {
		b := note_box(e, e.roll.cursor, e.roll.pitch, step)
		if b.w > 0 {outline(c, b, c.theme.accent)}
	}
	view.first += f64(g.clip.tick)
	head := window_head(view, e.frame, e.current.project.tempo_milli, area.w)
	if head >= 0 && head < area.w {
		fill(c, {LEFT + head, l.pad_top - 2, 1, l.velocity - l.pad_top + 2}, c.theme.playhead)
	}
}

roll_ruler :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	view := roll_window(e)
	first, last := visible_ticks(view)
	y := l.pad_top - 30
	for at := ((first + model.PPQ - 1) / model.PPQ) * model.PPQ; at < last; at += model.PPQ {
		x := roll_x(c, e, at)
		beat := at / model.PPQ % 4
		w := roll_x(c, e, at + model.PPQ) - x
		fill(c, {x, y + 20, 1, 10}, c.theme.hover)
		if w < 33 && beat != 0 {continue}
		r := Box{x + 6, y, min(c.w - PAD - x - 6, max(w - 6, 30)), 30}
		if r.w >=
		   14 {label(c, r, fmt.tprintf("%d.%d", at / model.BAR + 1, beat + 1), c.theme.fg if beat == 0 else c.theme.dim, .Small)}
	}
	if inside({LEFT, y, c.w - LEFT - PAD, 30}, c.mx, c.my) {
		tick := roll_tick(c, e, c.mx)

		a^ = {
			op    = .Seek,
			seek  = .Piano,
			delta = e.grid.clip.tick + tick,
		}
		fill(c, {c.mx, y + 2, 1, 27}, c.theme.fg)
	}
}
