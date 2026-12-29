package main

import "../../src/model"
import "core:fmt"

// An absolute target is captured on open. Browsing between events must
// never chase playback or move the user's transport.
Conductor_Nav :: enum {
	Idle,
	Previous,
	Next,
	Playhead,
}

conductor_nav :: proc(c: ^Canvas, e: ^Editor, x, y, tick: int, has_next: bool) -> Conductor_Nav {
	nav := Conductor_Nav.Idle
	fill(c, {x, y, 175, 29}, c.theme.line)
	if tool(c, {x, y, 28, 29}, .Left, false, tick > 0) {nav = .Previous}
	if tool(c, {x + 147, y, 28, 29}, .Right, false, has_next) {nav = .Next}
	b := arrangement_bar(e, tick)
	rel := tick - b.start
	stamp := fmt.tprintf("%03d:%02d:%04d", b.number, rel / b.beat_ticks + 1, rel % b.beat_ticks)
	font := Font.Small if len(stamp) > 13 else Font.Body
	figures(c, {x + 28, y, 106, 29}, stamp, c.theme.fg, font)
	head := Box{x + 183, y, 101, 29}
	hot := over(c, head)
	fill(c, head, c.theme.focus if hot else c.theme.rule)
	label(c, head, "At playhead", c.theme.fg, .Body, true)
	if hot {nav = .Playhead}
	return nav
}

@(private)
conductor_free :: proc(e: ^Editor, d: ^Drag) -> bool {
	if d.value <= 0 || d.value >= model.MAX_TICK {return false}
	if d.initial == d.value {return true}
	if d.action.op == .Signature {return signature_start(e, d.value) != d.value}
	return tempo_start(model.clock(e.current.project), d.value) != d.value
}

conductor_drop :: proc(e: ^Editor, d: ^Drag) {
	if e.current == nil || e.current.revision != d.row || record_busy(e) || e.swap.active {
		notice(e, "Project changed. Grab the marker again.", true)
		return
	}
	meter := d.action.op == .Signature
	if !d.moved {
		if meter {signature_open_at(e, d.initial)} else {tempo_open(e, d.initial)}
		return
	}
	if d.initial == d.value {return}
	if !conductor_free(e, d) {
		notice(e, "Choose a free tick after the song start", true)
		return
	}
	if edit_busy(e) {notice(e, "Save pending. Grab the marker again.", true); return}
	// Atomic remove and set. Never overwrite another point of the same kind.
	if meter {
		if signature_start(e, d.initial) != d.initial {return}
		m := model.meter_at(arrangement_meters(e), d.initial)
		edit(e, fmt.tprint(signature_remove(d.initial), ",", signature_command(d.value, m)))
	} else {
		clock := model.clock(e.current.project)
		if tempo_start(clock, d.initial) != d.initial {return}
		edit(
			e,
			fmt.tprint(
				tempo_remove_command(d.initial),
				",",
				tempo_command(d.value, model.tempo_at(clock, d.initial)),
			),
		)
	}
}

// Show the signature next to its first bar number when the text fits
// before the next downbeat. The flag remains available at lower zoom.
signature_tag :: proc(c: ^Canvas, r: ^Timeline_Ruler, bar: model.Bar, box: Box, number: string) {
	if len(r.m.points) == 0 || f64((bar.end - bar.start) * r.width) < r.view.span * 56 {return}
	i := model.meter_index(r.m, bar.start)
	if i < 0 || r.m.points[i].tick != bar.start {return}
	x := box.x + measure_width(c, .Small, number) + 7
	tag := fmt.tprintf("%d/%d", bar.meter.numerator, bar.meter.denominator)
	w := measure_width(c, .Small, tag)
	if x + w + 4 >= min(c.w - PAD, LEFT + time_x(r.view, bar.end, r.width)) {return}
	label(c, {x, box.y, w + 2, box.h}, tag, c.theme.accent, .Small)
	r.next_label = max(r.next_label, x + w + 6 - LEFT)
}

conductor_marks :: proc(c: ^Canvas, e: ^Editor, first, limit: int, a: ^Action) {
	p := e.current.project
	if len(p.meter_points) > 0 {
		start := model.meter_index(model.meter_map(p), first - 1) + 1
		draw_marks(c, e, p.meter_points[start:], limit, a)
	}
	if len(p.tempo_points) > 0 {
		start := model.tempo_index(model.clock(p), first - 1) + 1
		draw_marks(c, e, p.tempo_points[start:], limit, a)
	}
}

// Top edge for signature flags, bottom for tempo pins. Leave the middle
// available for scrubbing even when both events land on the playhead.
// Marks sharing a column share ink but keep the closest musical target.
@(private)
draw_marks :: proc(c: ^Canvas, e: ^Editor, points: []$P, limit: int, a: ^Action) {
	#assert(P == model.Tempo_Point || P == model.Meter_Point)
	meter :: P == model.Meter_Point
	y := LANES - 25 if meter else LANES - 7
	hit :=
		c.mx >= LEFT &&
		c.mx < c.w - PAD &&
		c.my >= y - 2 &&
		c.my < y + 7 &&
		!record_busy(e) &&
		!e.swap.active &&
		e.drag.action.op == .None
	mx := ruler_tick(c, e, c.mx, 1) if hit else 0
	last_x, near := -100, -1
	for pt in points {
		if pt.tick >= limit {break}
		x := timeline_x(c, e, pt.tick)
		if x < LEFT || x >= c.w - PAD {continue}
		if x >= last_x + 5 {
			draw_mark(c, x, y, meter, c.theme.accent, false)
			last_x = x
		}
		if hit &&
		   abs(x - c.mx) <= 5 &&
		   (near < 0 || abs(pt.tick - mx) < abs(near - mx)) {near = pt.tick}
	}
	if near >= 0 {
		draw_mark(c, timeline_x(c, e, near), y, meter, c.theme.fg, true)
		a^ = {
			op    = .Signature if meter else .TempoMap,
			grip  = true,
			delta = near,
			row   = int(Signature_Op.Marker) if meter else int(Tempo_Op.Marker),
		}
	}
}

@(private)
draw_mark :: proc(c: ^Canvas, x, y: int, signature: bool, ink: u32, hot: bool) {
	left := x if signature else max(LEFT, x - 3)
	right := min(c.w - PAD, x + (7 if signature else 4))
	fill(c, {left, y, right - left, 7 if hot else 4 if signature else 2}, ink)
	if !hot {fill(c, {x, y, 1, 7}, ink)}
}

conductor_hint :: proc(e: ^Editor, a: Action) -> string {
	value: string
	if a.op == .Signature {
		m := model.meter_at(arrangement_meters(e), a.delta)
		value = fmt.tprintf("%d/%d", m.numerator, m.denominator)
	} else {
		milli := model.tempo_at(model.clock(e.current.project), a.delta)
		value = fmt.tprintf("%.3f BPM", f64(milli) / 1000)
	}
	d := &e.drag
	if d.action.op == a.op && d.moved {
		if !conductor_free(e, d) {return "Choose a free tick after the start   ·   Esc cancels"}
		return fmt.tprintf(
			"Move %s to %s   ·   Tick %d   ·   Esc cancels",
			value,
			arrangement_position(e, d.value),
			d.value,
		)
	}
	return fmt.tprintf(
		"%s   ·   %s   ·   Click to edit   ·   Drag to move   ·   Alt for free timing",
		value,
		arrangement_position(e, a.delta),
	)
}

conductor_guide :: proc(c: ^Canvas, e: ^Editor, bottom: int, a: ^Action) {
	d := &e.drag
	a^ = d.action
	if c.w <= LEFT + PAD {return}
	x := clamp(timeline_x(c, e, d.value), LEFT, c.w - PAD - 1)
	signature := d.action.op == .Signature
	y := LANES - 25 if signature else LANES - 7
	ink := c.theme.fg if conductor_free(e, d) else c.theme.warn
	fill(c, {x, y, 1, bottom - y}, ink)
	draw_mark(c, x, y, signature, ink, true)
}
