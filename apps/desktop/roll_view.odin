package main

import "../../src/model"
import pref "../../src/preferences"

import "core:fmt"
import s "vendor:sdl3"

roll_choice :: proc(e: ^Editor, kind: Roll_Menu, index: int) -> string {
	switch kind {
	case .Data:
		return lane_info(Data_Lane(index)).title
	case .Closed:
		return ""
	case .Length:
		if index ==
		   1 {return fmt.tprintf("Last  %s", unit(e.roll.last, bar_ticks(e)) if e.roll.has_last else "Grid")}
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
	case .Data:
		return {SIDE + 12, y + 4, GUTTER - 24, 24}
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
	case .Data:
		return int(e.roll.data.lane)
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
	seeding := e.grid.pattern == nil || len(e.grid.rows) == 0
	for k, i in ([3]Roll_Menu{.Grid, .Length, .Span}) {
		if seeding && k == .Span {break}
		b := roll_control(k, y)
		if b.x + b.w > c.w - PAD {break}
		hot := over(c, b)
		fill(c, b, c.theme.hover if hot else c.theme.focus)
		prefix := [3]string{"Snap   ", "Length   ", ""}
		title := fmt.tprint(prefix[i], roll_choice(e, k, roll_index(e, k)), sep = "")
		if k == .Span {
			span := roll_window(e).span / f64(bar_ticks(e))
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
	if seeding {
		if c.w > SIDE + 440 {
			fitted_label(
				c,
				{SIDE + 314, y, c.w - SIDE - 326, 34},
				"Draw the first note",
				c.theme.dim,
				.Caption,
			)
		}
		return
	}
	b := Box{SIDE + 407, y + 4, 86, 26}
	if over(c, b) {fill(c, b, c.theme.hover); a^ = {
			op    = .Quantize,
			delta = 100,
		}}
	label(c, b, "Quantize", c.theme.dim, .Caption, true)
	// Scale highlighting pill right in the Piano Roll toolbar (Off / C Maj / C Min / ...).
	sb := Box{b.x + b.w + 6, y + 4, 96, 26}
	if sb.x + sb.w < c.w - PAD - 120 {
		smode := e.settings.current.scale_mode
		sroot := e.settings.current.scale_root
		stext :=
			"Scale: Off" if smode == .None else fmt.tprintf("%s %s", pref.scale_root_name(sroot), pref.scale_mode_name(smode))
		if over(c, sb) {
			fill(c, sb, c.theme.hover)
			a^ = {
				op = .ScaleToggle,
			}
		} else if smode != .None {
			fill(c, sb, c.theme.focus)
		}
		fitted_label(
			c,
			{sb.x + 6, sb.y, sb.w - 12, sb.h},
			stext,
			c.theme.accent if smode != .None else c.theme.dim,
			.Small,
		)
	}
	fill(c, {sb.x + sb.w + 6, b.y + 3, 1, b.h - 6}, c.theme.hover)
	n := e.roll.selection.count
	if n > 0 {
		label(
			c,
			{sb.x + sb.w + 14, b.y, 92, b.h},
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
		slide_b := Box{right - 210, b.y, 54, b.h}
		if slide_b.x > sb.x + sb.w + 108 {
			if over(c, slide_b) {fill(c, slide_b, c.theme.hover); a^ = {
					op = .ToggleSlide,
				}}
			label(
				c,
				slide_b,
				"Slide",
				c.theme.accent if over(c, slide_b) else c.theme.dim,
				.Caption,
				true,
			)
		}
		// If the current track has articulations, offer a one-click Art cycle button.
		art_b := Box{right - 268, b.y, 52, b.h}
		if e.grid.clip != nil && art_b.x > sb.x + sb.w + 108 {
			has_arts := false
			for art in e.current.project.articulations {
				if art.track == e.grid.clip.track {has_arts = true; break}
			}
			if has_arts {
				if over(c, art_b) {fill(c, art_b, c.theme.hover); a^ = {
						op = .CycleArticulation,
					}}
				label(
					c,
					art_b,
					"Art",
					c.theme.accent if over(c, art_b) else c.theme.dim,
					.Caption,
					true,
				)
			}
		}
	} else {
		label(
			c,
			{sb.x + sb.w + 14, b.y, max(0, c.w - PAD - (sb.x + sb.w + 18)), b.h},
			"Cmd drag to select    ·    Shift drag to copy",
			c.theme.soft,
			.Caption,
		)
	}
}

roll_option_count :: proc(kind: Roll_Menu) -> int {
	counts := [Roll_Menu]int {
		.Closed = 0,
		.Grid   = 7,
		.Length = 9,
		.Span   = 3,
		.Data   = len(Data_Lane),
	}
	return counts[kind]
}

roll_menu_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	count := roll_option_count(e.roll.menu)
	if count == 0 {return}
	switch event.key {
	case s.K_UP:
		e.roll.choice = max(0, e.roll.choice - 1)
	case s.K_DOWN:
		e.roll.choice = min(count - 1, e.roll.choice + 1)
	case s.K_HOME:
		e.roll.choice = 0
	case s.K_END:
		e.roll.choice = count - 1
	case s.K_KP_ENTER, s.K_RETURN:
		if !event.repeat {
			form := e.roll.menu == .Data && event.mod & s.KMOD_SHIFT != {}
			dispatch(e, {op = .RollOption, delta = e.roll.choice})
			if form {point_editor_at_cursor(e)}
		}
	}
}

roll_popup :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	kind := e.roll.menu
	b := roll_control(kind, l.split + 48)
	count := roll_option_count(kind)
	b.y += b.h + 3; b.w = max(128, b.w)
	b.h = count * 26 + 8
	if kind == .Data {b.y = l.velocity - b.h}
	top := 2 if c.local else HEADER
	b.y = clamp(b.y, top, max(top, c.h - (2 if c.local else FOOT) - b.h))
	a^ = {
		op    = .RollMenu,
		delta = int(Roll_Menu.Closed),
	}
	fill(c, inset(b, -1), c.theme.line)
	fill(c, b, c.theme.focus)
	for i in 0 ..< count {
		row := Box{b.x + 4, b.y + 4 + i * 26, b.w - 8, 26}
		if i == e.roll.choice {fill(c, {row.x, row.y + 3, 2, row.h - 6}, c.theme.accent)}
		if over(c, row) {fill(c, row, c.theme.hover); a^ = {
				op    = .RollOption,
				delta = i,
			}}
		active := roll_index(e, kind) == i
		if kind == .Span &&
		   e.nav.piano.span >
			   0 {active = e.nav.piano.span == f64((int(1) << uint(i)) * bar_ticks(e))}
		if active {icon(c, {row.x, row.y, 24, row.h}, .Check, c.theme.accent)}
		if kind == .Data && e.grid.pattern != nil {
			n := e.roll.data.counts[Data_Lane(i)]
			if n >
			   0 {figures(c, {row.x + row.w - 42, row.y, 35, row.h}, fmt.tprint(n), c.theme.dim)}
		}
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
	end := min(e.grid.pattern.length, tick + (duration if duration > 0 else STEP))
	if tick >= last || end <= start || e.visible_keys == 0 {return {}}
	rows := key_window(e, b.y, b.h / e.visible_keys)
	row := 127 - key
	if row < rows.first || row >= rows.end {return {}}
	x := b.x + max(0, time_x(view, tick, b.w))
	right := b.x + min(b.w, time_x(view, end, b.w))
	limit := b.x + b.w
	if end == e.grid.pattern.length {limit = min(limit, right)}
	x = max(b.x, min(limit - 3, x))
	width := min(max(3, right - x - 2), limit - x)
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
	if hot {
		grid := roll_snap(e)
		a^ = {
			op    = .ResizeNote if right else .Pitch,
			row   = n.key,
			col   = snap_slot(grid, n.tick) - e.grid.page * grid.count,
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
	is_slide := false
	art_tag := ""
	if !ghost && e.grid.pattern != nil && i >= 0 && i < len(e.grid.pattern.notes) {
		orig := e.grid.pattern.notes[i]
		art_tag = orig.articulation
		if nd, ok := model.note_detail(e.current.project, e.grid.pattern.id, orig.id);
		   ok && nd.slide {
			is_slide = true
		}
	}
	if b.w > 28 {
		txt :=
			fmt.tprintf("%s · %s", key_name(n.key), art_tag) if art_tag != "" && b.w > 54 else key_name(n.key)
		label(c, {b.x + 5, b.y, b.w - 14, b.h}, txt, c.theme.ink, .Small)
	}
	if is_slide && b.w >= 13 {
		// FL-style slide triangle badge on the right side of the note.
		tri(
			c,
			b.x + b.w - 11,
			b.y + b.h - 3,
			b.x + b.w - 3,
			b.y + b.h - 3,
			b.x + b.w - 3,
			b.y + 3,
			c.theme.ink,
		)
	} else if n.duration == 0 && b.w >= 13 {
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
	// The row viewport may be translated upward by a physical pixel.
	// Draw fixed lines past the bottom and let that viewport clip them.
	overscan := 2 if rows.points != 0 || rows.pixels != 0 else 0
	line_h := area.h + overscan
	empty := g.pattern == nil || len(g.rows) == 0
	color := sample_color(c, g.row)
	view := roll_window(e)
	grid := roll_snap(e)
	beat := beat_ticks(e)
	first, last := visible_ticks(view)
	over_grid := over(c, area)
	stop := min(last, grid.bar)
	if g.pattern != nil {stop = min(last, g.pattern.length)}
	for slot := snap_slot(grid, int(view.first));; slot += 1 {
		tick := snap_onset(grid, slot)
		if tick >= stop {break}
		x := roll_x(c, e, tick)
		right := min(c.w - PAD, roll_x(c, e, min(stop, snap_onset(grid, slot + 1))))
		if x >= LEFT &&
		   tick % beat != 0 &&
		   right - x >= 3 {fill(c, {x, area.y, 1, line_h}, c.theme.bg)}
		if over_grid && c.mx >= x && c.mx < right {
			key := 127 - row_at(rows, c.my)
			a^ = {
				op    = .Pitch,
				row   = key,
				col   = slot - g.page * grid.count,
				delta = -1,
			}
			if empty {a^ = {
					op    = .SeedPitch,
					row   = g.row,
					col   = tick,
					delta = key,
				}}
			left := max(LEFT, x + 1)
			fill(
				c,
				{left, row_y(rows, 127 - key) + 1, right - left - 1, l.height - 3},
				c.theme.hover,
			)
		}
	}
	// A triplet or a coarse snap can skip the beat entirely.
	for tick := (first + beat - 1) / beat * beat; tick < stop; tick += beat {
		col := c.theme.soft if tick % grid.bar == 0 else c.theme.hover
		fill(c, {roll_x(c, e, tick), area.y, 1, line_h}, col)
	}
	if empty {return}
	sample := e.current.project.samples[g.row]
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
		b := note_box(e, e.roll.cursor, e.roll.pitch, snap_width(grid, e.roll.cursor))
		if b.w > 0 {outline(c, b, c.theme.accent)}
	}
	view.first += f64(g.clip.tick)
	head := window_head(view, e.frame, model.clock(e.current.project), area.w)
	if head >= 0 && head < area.w {
		fill(
			c,
			{LEFT + head, l.pad_top - 2, 1, l.velocity - l.pad_top + 2 + overscan},
			c.theme.playhead,
		)
	}
}

roll_ruler :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	view := roll_window(e)
	first, last := visible_ticks(view)
	y := l.pad_top - 30
	limit := bar_ticks(e)
	if e.grid.pattern != nil {limit = e.grid.pattern.length}
	last = min(last, limit)
	right := min(c.w - PAD, roll_x(c, e, last))
	bar, beat := bar_ticks(e), beat_ticks(e)
	for at := ((first + beat - 1) / beat) * beat; at < last; at += beat {
		x := roll_x(c, e, at)
		index := at % bar / beat
		w := roll_x(c, e, at + beat) - x
		fill(c, {x, y + 20, 1, 10}, c.theme.hover)
		if w < 42 {
			if index != 0 {continue}
			w = roll_x(c, e, at + bar) - x
		}
		r := Box{x + 6, y, min(right - x - 6, w - 6), 30}
		text := fmt.tprintf("%d.%d", at / bar + 1, index + 1)
		if r.w >= 8 * len(text) || r.w >= measure_width(c, .Small, text) {
			label(c, r, text, c.theme.fg if index == 0 else c.theme.dim, .Small)
		}
	}
	if e.grid.clip != nil && inside({LEFT, y, right - LEFT, 30}, c.mx, c.my) {
		tick := roll_tick(c, e, c.mx)

		a^ = {
			op    = .Seek,
			seek  = .Piano,
			delta = e.grid.clip.tick + tick,
		}
		fill(c, {c.mx, y + 2, 1, 27}, c.theme.fg)
	}
}
