package main

import "../../src/model"
import "core:fmt"

tempo_help :: proc(a: Action) -> string {
	if a.row == int(Tempo_Op.Idle) && a.delta == 0 {
		return(
			"Open the tempo map at the playhead   ·   Shift + right click on the ruler to place a change" \
		)
	}
	return(
		"Type BPM    ·    T  Tap    ·    ← →  Browse    ·    ↑ ↓  Adjust    ·    Shift  Fine    ·    Enter  Apply    ·    Esc  Close" \
	)
}

// Leave the scrub and loop surface intact. Only the small handles along
// the bottom of the ruler own a click. Closely spaced points share ink.
// Of coincident hit targets use the nearest musical position.
tempo_marks :: proc(c: ^Canvas, e: ^Editor, first, limit: int, a: ^Action) {
	clock := model.clock(e.current.project)
	if len(clock.points) == 0 {return}
	i := model.tempo_index(clock, first - 1) + 1
	last_x := -100
	y := LANES - 7
	near := -1
	mx := 0
	can_edit :=
		c.mx >= LEFT &&
		c.mx < c.w - PAD &&
		c.my >= y - 2 &&
		c.my < LANES &&
		!record_busy(e) &&
		!e.swap.active &&
		e.drag.action.op == .None
	if can_edit {
		mx = ruler_tick(c, e, c.mx, 1)
	}
	for point in clock.points[i:] {
		if point.tick >= limit {break}
		x := timeline_x(c, e, point.tick)
		if x < LEFT || x >= c.w - PAD {continue}
		if x >= last_x + 5 {
			fill(
				c,
				{max(LEFT, x - 3), y, min(c.w - PAD, x + 4) - max(LEFT, x - 3), 2},
				c.theme.accent,
			)
			fill(c, {x, y, 1, 7}, c.theme.accent)
			last_x = x
		}
		if can_edit &&
		   abs(x - c.mx) <= 5 &&
		   (near < 0 || abs(point.tick - mx) < abs(near - mx)) {near = point.tick}
	}
	if near >= 0 {
		x := timeline_x(c, e, near)
		fill(c, {max(LEFT, x - 3), y, min(c.w - PAD, x + 4) - max(LEFT, x - 3), 7}, c.theme.fg)
		a^ = {
			op    = .TempoMap,
			grip  = true,
			delta = near,
			row   = int(Tempo_Op.Marker),
		}
	}
}

@(private)
tempo_box_edit :: proc(c: ^Canvas) -> Box {
	parent := tempo_box()
	return {clamp(parent.x + parent.w / 2 - 156, 4, max(4, c.w - 316)), HEADER, 312, 190}
}

tempo_draw :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	st := &e.tempo
	clock := model.clock(e.current.project)
	i := model.tempo_index(clock, st.tick)
	base := st.tick == 0
	exists := i >= 0 && clock.points[i].tick == st.tick
	valid := model.valid_tempo(st.milli)
	full := !base && !exists && len(clock.points) >= model.MAX_TEMPO_POINTS
	box := tempo_box_edit(c)
	x, y := box.x + 14, box.y + 5
	parent := tempo_box()
	fill(c, box, c.theme.strip)
	outline(c, box, c.theme.rule)
	fill(c, {parent.x, box.y, parent.w, 1}, c.theme.accent)
	a^ = {
		op    = .TempoMap,
		row   = int(Tempo_Op.Idle if over(c, box) else Tempo_Op.Outside),
		delta = 1,
	}
	label(c, {x, y, 136, 26}, "Tempo map", c.theme.fg, .Bold)
	source :=
		"Song start" if base else fmt.tprintf("Change %d / %d", i + 1, len(clock.points)) if exists else "New change"
	label(c, {x + 137, y, 118, 26}, source, c.theme.dim, .Small, true)
	if tool(c, {x + 259, y, 25, 26}, .Close) {a.row = int(Tempo_Op.Outside)}
	// The two navigation controls step between the saved changes without
	// seeking the transport. At playhead explicitly takes a new snapshot.
	y += 34
	fill(c, {x, y, 175, 29}, c.theme.line)
	if tool(c, {x, y, 28, 29}, .Left, false, st.tick > 0) {a.row = int(Tempo_Op.Previous)}
	if tool(
		c,
		{x + 147, y, 28, 29},
		.Right,
		false,
		i + 1 < len(clock.points),
	) {a.row = int(Tempo_Op.Next)}
	bar, beat := bar_ticks(e), beat_ticks(e)
	stamp := fmt.tprintf(
		"%03d:%02d:%04d",
		st.tick / bar + 1,
		st.tick % bar / beat + 1,
		st.tick % beat,
	)
	figures(c, {x + 28, y, 100, 29}, stamp, c.theme.fg, .Body)
	head := Box{x + 183, y, 101, 29}
	hot := over(c, head)
	fill(c, head, c.theme.focus if hot else c.theme.rule)
	label(c, head, "At playhead", c.theme.fg, .Body, true)
	if hot {a.row = int(Tempo_Op.Playhead)}

	y += 37
	field := Box{x, y, 284, 38}
	fill(c, field, c.theme.line)
	if over(c, field) {a.row = int(Tempo_Op.Field)}
	if tool(c, {x, y, 34, 38}, .Minus, false, st.milli > 20_000) {a.row = int(Tempo_Op.Decrease)}
	if tool(
		c,
		{x + 250, y, 34, 38},
		.Plus,
		false,
		st.milli < 400_000,
	) {a.row = int(Tempo_Op.Increase)}
	value :=
		string(st.input[:st.n]) if st.typing else fmt.tprintf("%d.%03d", st.milli / 1000, st.milli % 1000)
	ink := c.theme.fg if valid || st.typing && st.n <= 1 else c.theme.warn
	figures(c, {x + 73, y, 92, 38}, value, ink, .Digits)
	if st.typing {fill(c, {x + 167, y + 10, 1, 18}, c.theme.accent)}
	label(c, {x + 177, y, 50, 38}, "BPM", c.theme.dim, .Small)
	fill(c, {x, y + 37, field.w, 1}, c.theme.accent if valid else c.theme.warn)
	y += 40
	caption := fmt.tprintf("Tick %d", st.tick)
	if full {caption = "Tempo map is full"} else if !valid {caption = "Use 20 to 400 BPM, up to three decimal places"}
	label(c, {x, y, 284, 24}, caption, c.theme.dim if valid && !full else c.theme.warn, .Small)
	y += 30
	if exists {
		b := Box{x, y, 96, 30}
		hot = over(c, b)
		if hot {fill(c, b, c.theme.focus); a.row = int(Tempo_Op.Remove)}
		icon(c, {x, y, 25, 30}, .Trash, c.theme.warn if hot else c.theme.dim)
		label(c, {x + 29, y, 64, 30}, "Remove", c.theme.warn if hot else c.theme.dim, .Body)
	}
	tap := Box{x + 98, y, 58, 30}
	hot = over(c, tap)
	fill(c, tap, c.theme.focus if hot else c.theme.rule)
	label(c, tap, "Tap", c.theme.fg, .Body, true)
	if hot {a.row = int(Tempo_Op.Tap)}
	for mark in 0 ..< st.count {fill(c, {tap.x + 10 + mark * 8, y + 26, 6, 2}, c.theme.accent)}
	apply := Box{x + 164, y, 120, 30}
	enabled := valid && !full
	hot = enabled && over(c, apply)
	fill(c, apply, c.theme.fg if hot else c.theme.accent if enabled else c.theme.rule)
	label(
		c,
		apply,
		"Apply" if base || exists else "Add change",
		c.theme.ink if enabled else c.theme.disabled,
		.Bold,
		true,
	)
	if hot {a.row = int(Tempo_Op.Apply)}
}

tempo_marker_hint :: proc(e: ^Editor, a: Action) -> string {
	milli := model.tempo_at(model.clock(e.current.project), a.delta)
	d := &e.drag
	if d.action.op == .TempoMap && d.moved {
		if !tempo_drop_free(e, d) {return "Choose a free tick after the start   ·   Esc cancels"}
		return fmt.tprintf(
			"Move %.3f BPM to %s   ·   Tick %d   ·   Esc cancels",
			f64(milli) / 1000,
			automation_position(e, d.value),
			d.value,
		)
	}
	return fmt.tprintf(
		"%.3f BPM   ·   %s   ·   Click to edit   ·   Drag to move   ·   Alt for free timing",
		f64(milli) / 1000,
		automation_position(e, a.delta),
	)
}

tempo_guide :: proc(c: ^Canvas, e: ^Editor, bottom: int, a: ^Action) {
	d := &e.drag
	a^ = d.action
	if c.w <= LEFT + PAD {return}
	x := clamp(timeline_x(c, e, d.value), LEFT, c.w - PAD - 1)
	y := LANES - 7
	ink := c.theme.fg if tempo_drop_free(e, d) else c.theme.warn
	fill(c, {x, y, 1, bottom - y}, ink)
	fill(c, {max(LEFT, x - 3), y, min(c.w - PAD, x + 4) - max(LEFT, x - 3), 7}, ink)
}
