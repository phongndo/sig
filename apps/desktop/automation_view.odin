package main

import "../../src/model"
import "core:fmt"
import "core:math"
import s "vendor:sdl3"

automation_height :: proc(e: ^Editor, bottom: int) -> int {
	space := bottom - LANES
	if !e.automation.open || space < 72 || len(e.current.project.tracks) == 0 {return 0}
	// Preserve the 44-point track minimum. A shallow dock temporarily
	// dedicates its content to the curve. The ruler and exit never move.
	if space < 44 + 88 {return space}
	return min(space - 44, clamp(space * 2 / 5, 106, 204))
}

automation_plot :: proc(c: ^Canvas, l: Layout) -> Box {
	return {LEFT, l.split + 9, max(1, c.w - LEFT - PAD), max(1, l.bottom - l.split - 19)}
}

// Reserve three quarters of the fader travel for +12 through -36 dB.
// Below that, preserve the full fade range and split crossing ramps at
// the scale change so the picture and the value under the pointer agree.
automation_fraction :: proc(v: f64, pan: bool) -> f64 {
	if pan {return (1 - v) / 2}
	return (12 - v) / 64 if v >= -36 else 0.75 + (-36 - v) / 336
}
automation_y :: proc(b: Box, v: f64, pan: bool) -> int {
	return b.y + int(math.round(automation_fraction(v, pan) * f64(b.h)))
}
automation_at :: proc(at: f64, pan: bool) -> f64 {
	if pan {return automation_clamp(1 - 2 * at, true)}
	return automation_clamp(12 - 64 * at if at <= 0.75 else -36 - (at - 0.75) * 336, false)
}
automation_at_y :: proc(b: Box, y: int, pan: bool) -> f64 {
	return automation_at(f64(y - b.y) / f64(b.h), pan)
}

automation_help :: proc(a: Action) -> string {
	switch Automation_Op(a.delta) {
	case .Toggle:
		return "Show or hide track gain and pan automation"
	case .Gain:
		return "Edit track gain automation in the arrangement"
	case .Pan:
		return "Edit track pan automation in the arrangement"
	case .Previous, .Next:
		return "Switch automation track"
	case .Shape:
		return(
			"Toggle ramp or hold after the selected point   ·   With no selection, sets the next point" \
		)
	case .Bypass:
		return "Bypass this curve to hear the static mixer value"
	case .Point:
		if a.col >=
		   0 {return "Drag point   ·   Shift for fine level   ·   Arrow keys to nudge   ·   Right click to delete"}
		return "Click to set a point   ·   Drag to shape   ·   Cmd / Ctrl for free timing"
	}
	return ""
}

automation_level :: proc(value: f64, pan: bool) -> string {
	if !pan {return fmt.tprintf("%.1f dB", value)}
	v := int(math.round(value * 100))
	return pan_text(v)
}

pan_text :: proc(v: int) -> string {
	if v == 0 {return "C"}
	return fmt.tprintf("%d %s", abs(v), "L" if v < 0 else "R")
}

automation_feedback :: proc(e: ^Editor) -> string {
	u, g := &e.automation, &e.drag.automation
	return fmt.tprintf(
		"%s    %s   ·   %s    ·    Release to apply    ·    Esc to cancel",
		"Pan" if u.pan else "Gain",
		automation_position(e, g.tick),
		automation_level(g.value, u.pan),
	)
}

automation_toggle :: proc(c: ^Canvas, e: ^Editor, a: ^Action) {
	if len(e.current.project.tracks) == 0 {
		label(c, {SIDE + 19, LANES - 28, 90, 28}, "TRACKS", c.theme.soft, .Small)
		return
	}
	b := Box{SIDE + 7, LANES - 26, 109, 24}
	open, hot := e.automation.open, over(c, b)
	if open || hot {fill(c, b, c.theme.armed if open else c.theme.focus)}
	col := c.theme.accent if open else c.theme.fg if hot else c.theme.dim
	x, y := b.x + 8, b.y + 16
	line(c, x, y, x + 13, y - 8, col)
	for pt in ([2][2]int{{x, y}, {x + 13, y - 8}}) {fill(c, {pt.x - 2, pt.y - 2, 5, 5}, col)}
	label(c, {b.x + 30, b.y, 78, b.h}, "Automation", col, .Caption)
	if hot {a^ = automation_action(.Toggle)}
}

automation_marker :: proc(c: ^Canvas, e: ^Editor, a: ^Action, i, y, h: int) {
	p := e.current.project
	if len(p.automation) == 0 {return}
	t := p.tracks[i]
	gain, has_gain := model.automation_lane(p, t.id, "gain_db")
	pan, has_pan := model.automation_lane(p, t.id, "pan")
	if !has_gain && !has_pan {return}
	b := Box{SIDE + 4, y + 1, 8, h - 2}
	col := track_color(c, i)
	if (!has_gain || gain.bypassed) && (!has_pan || pan.bypassed) {col = c.theme.soft}
	fill(c, {b.x + 3, y + h / 2 - 6, 2, 12}, col)
	if over(c, b) {a^ = automation_action(.Gain if has_gain else .Pan, i)}
}

automation_button :: proc(
	c: ^Canvas,
	a: ^Action,
	b: Box,
	text: string,
	act: Action,
	on, enabled: bool,
) {
	hot := enabled && over(c, b)
	col :=
		c.theme.accent if on else c.theme.fg if hot else c.theme.dim if enabled else c.theme.soft
	fill(c, b, c.theme.armed if on else c.theme.hover if hot else c.theme.focus)
	label(c, b, text, col, .Caption, true)
	if hot {a^ = act}
}

automation_controls :: proc(
	c: ^Canvas,
	e: ^Editor,
	l: Layout,
	a: ^Action,
	row: int,
	lane: model.Automation_Lane,
	tick: int,
	value: f64,
) {
	u := &e.automation
	p := e.current.project
	y, h := l.split, l.bottom - l.split
	x := SIDE + 9
	compact := h < 104
	height := clamp((h - 6) / 3, 22, 27)
	fill(c, {SIDE, y, GUTTER - 1, h}, c.theme.strip)
	fill(c, {SIDE, y, 3, h}, track_color(c, row))
	fitted_label(c, {x + 1, y + 2, 111, height}, p.tracks[row].name, c.theme.fg, .Bold)
	if tool(
		c,
		{LEFT - 62, y + 2, 25, height},
		.Left,
		false,
		row > 0,
	) {a^ = automation_action(.Previous)}
	if tool(
		c,
		{LEFT - 34, y + 2, 25, height},
		.Right,
		false,
		row + 1 < len(p.tracks),
	) {a^ = automation_action(.Next)}
	top := y + height + 3
	i := automation_selection(u, lane.points)
	step := lane.points[i].shape == "step" if i >= 0 else u.step
	w := (GUTTER - 21) / 2
	button_x := x
	if compact {
		w = (GUTTER - 24) / 3
		automation_button(
			c,
			a,
			{x, top, w, height - 2},
			"Pan" if u.pan else "Gain",
			automation_action(.Gain if u.pan else .Pan, row),
			true,
			true,
		)
		button_x += w + 3
	} else {
		automation_button(
			c,
			a,
			{x, top, w, height - 2},
			"Gain",
			automation_action(.Gain, row),
			!u.pan,
			true,
		)
		automation_button(
			c,
			a,
			{x + w + 3, top, w, height - 2},
			"Pan",
			automation_action(.Pan, row),
			u.pan,
			true,
		)
		top += height + 1
	}
	automation_button(
		c,
		a,
		{button_x, top, w, height - 2},
		"Step" if step else "Linear",
		automation_action(.Shape),
		false,
		true,
	)
	automation_button(
		c,
		a,
		{button_x + w + 3, top, w, height - 2},
		"Bypass",
		automation_action(.Bypass),
		lane.bypassed,
		len(lane.points) > 0,
	)
	top += height
	if l.bottom - top >= 18 {
		high := min(l.bottom - top, 26)
		figures(c, {x, top, 84, high}, automation_position(e, tick), c.theme.dim)
		if !u.pan {level_readout(c, {x + 86, top, 82, high}, value, c.theme.accent)} else {figures(c, {x + 87, top, 70, high}, automation_level(value, true), c.theme.accent)}
		top += high
		if l.bottom - top >= 22 {
			base := p.tracks[row]
			label(c, {x + 2, top, 72, 22}, "Mixer base", c.theme.soft, .Small)
			if u.pan {figures(c, {x + 87, top, 70, 22}, automation_level(base.pan, true), c.theme.dim)} else {level_readout(c, {x + 86, top, 82, 22}, base.gain_db, c.theme.dim)}
		}
	}
}

automation_hit :: proc(c: ^Canvas, e: ^Editor, b: Box, points: []model.Automation_Point) -> int {
	best, dist := -1, 8 * 8 + 1
	lo, hi := automation_ticks(timeline_window(e))
	for i := model.point_lower_bound(points, lo); i < len(points); i += 1 {
		pt := points[i]
		if pt.tick > hi {break}
		x := clamp(timeline_x(c, e, pt.tick), b.x + 3, b.x + b.w - 4)
		if abs(x - c.mx) > 8 {continue}
		y := automation_y(b, pt.value, e.automation.pan)
		r2 := (x - c.mx) * (x - c.mx) + (y - c.my) * (y - c.my)
		if r2 < dist {best, dist = i, r2}
	}
	return best
}

// Software SDL triangles snap their vertices to integer pixels. Resolve the
// two fractional edges in physical pixels and batch equal coverage, as for
// waveform columns. This also keeps vertical and diagonal stroke weights close.
Ramp_Ink :: struct {
	color: u32,
	n:     [17]int,
	rects: [17][96]s.FRect,
}

flush_ramp :: proc(c: ^Canvas, ink: ^Ramp_Ink, level: int) {
	if ink.n[level] == 0 {return}
	col := tint(c.theme.panel, ink.color, level * 100 / 16)
	s.SetRenderDrawColor(c.renderer, u8(col >> 16), u8(col >> 8), u8(col), 255)
	s.RenderFillRects(c.renderer, &ink.rects[level][0], i32(ink.n[level]))
	ink.n[level] = 0
}

ramp_edge :: proc(c: ^Canvas, ink: ^Ramp_Ink, steep: bool, x, y, n, level: int) {
	if level == 0 || n <= 0 {return}
	r := s.FRect{f32(x), f32(y), 1, f32(n)}
	if steep {r.x, r.y, r.w, r.h = r.y, r.x, r.h, r.w}
	ink.rects[level][ink.n[level]] = r
	ink.n[level] += 1
	if ink.n[level] == len(ink.rects[level]) {flush_ramp(c, ink, level)}
}

ramp :: proc(c: ^Canvas, ink: ^Ramp_Ink, x0, y0, x1, y1: int) {
	// Near-vertical ramps packed into a few columns have no room for
	// separate edge pixels. Bound work by the width even on jagged lanes.
	if abs(x1 - x0) <= 3 && x0 != x1 && abs(y0 - y1) > 12 {
		line(c, x0, y0, x1, y1, ink.color, 2)
		return
	}
	if x0 == x1 || y0 == y1 {
		fill(
			c,
			{min(x0, x1), min(y0, y1), max(2, abs(x1 - x0) + 1), max(2, abs(y1 - y0) + 1)},
			ink.color,
		)
		return
	}
	x, y := math.round(f32(x0 - c.ox) * c.scale), math.round(f32(y0 - c.oy) * c.scale)
	u, v := math.round(f32(x1 - c.ox) * c.scale), math.round(f32(y1 - c.oy) * c.scale)
	steep := abs(v - y) > abs(u - x)
	if steep {x, y, u, v = y, x, v, u}
	if u < x {x, y, u, v = u, v, x, y}
	if u == x {return}
	slope := (v - y) / (u - x)
	half := max(1, c.scale * 0.94) * math.sqrt(1 + slope * slope)
	for i in int(x) ..< int(u) {
		center := y + (f32(i) - x + 0.5) * slope + c.scale
		lo, hi := center - half, center + half
		a, b := int(math.floor(lo)), int(math.floor(hi))
		ramp_edge(c, ink, steep, i, a, 1, int(math.round((f32(a + 1) - lo) * 16)))
		ramp_edge(c, ink, steep, i, a + 1, b - a - 1, 16)
		ramp_edge(c, ink, steep, i, b, 1, int(math.round((hi - f32(b)) * 16)))
	}
}

automation_segment :: proc(
	c: ^Canvas,
	ink: ^Ramp_Ink,
	b: Box,
	x0, x1: int,
	v0, v1: f64,
	pan: bool,
) {
	y0, y1 := automation_y(b, v0, pan), automation_y(b, v1, pan)
	if !pan && min(v0, v1) < -36 && max(v0, v1) > -36 {
		x := x0 + int(math.round(f64(x1 - x0) * (-36 - v0) / (v1 - v0)))
		y := automation_y(b, -36, false)
		ramp(c, ink, x0, y0, x, y)
		ramp(c, ink, x, y, x1, y1)
	} else {ramp(c, ink, x0, y0, x1, y1)}
}

automation_curve :: proc(
	c: ^Canvas,
	e: ^Editor,
	b: Box,
	points: []model.Automation_Point,
	base: f64,
	col: u32,
	hot, selected: int,
) {
	ink := Ramp_Ink {
		color = col,
	}
	pan := e.automation.pan
	view := timeline_window(e)
	lo, hi := automation_ticks(view)
	from := model.point_lower_bound(points, lo)
	right := b.x + b.w - 1
	value := automation_value(points, lo, base)
	x := b.x
	// Start the segment at the viewport edge, even when its predecessor
	// lies hundreds of bars offscreen. Hold after the final point.
	for i := from; i < len(points); i += 1 {
		pt := points[i]
		if pt.tick > hi {break}
		next := clamp(timeline_x(c, e, pt.tick), b.x, right)
		if i == 0 || points[i - 1].shape == "step" {
			y, v := automation_y(b, value, pan), automation_y(b, pt.value, pan)
			fill(c, {x, y, next - x + 1, 2}, col)
			fill(c, {next, min(v, y), 2, abs(v - y) + 1}, col)
		} else {automation_segment(c, &ink, b, x, next, value, pt.value, pan)}
		x, value = next, pt.value
	}
	automation_segment(c, &ink, b, x, right, value, automation_value(points, hi, base), pan)
	for level in 1 ..= 16 {flush_ramp(c, &ink, level)}
	for i := from; i < len(points); i += 1 {
		pt := points[i]
		if pt.tick > hi {break}
		px := clamp(timeline_x(c, e, pt.tick), b.x + 3, right - 3)
		py := automation_y(b, pt.value, pan)
		box := Box{px - 3, py - 3, 7, 7}
		if i != selected && i != hot {frame_box(c, box, col, c.theme.bg)}
	}
	// A tightly spaced neighbor must not paint over the point being edited.
	for i in ([2]int{selected, hot}) {
		if i < 0 || i >= len(points) {continue}
		pt := points[i]
		if pt.tick < lo || pt.tick > hi {continue}
		px := clamp(timeline_x(c, e, pt.tick), b.x + 5, right - 5)
		py := automation_y(b, pt.value, pan)
		box := Box{px - 5, py - 5, 11, 11}
		frame_box(c, box, c.theme.bg, c.theme.fg if i == hot else c.theme.accent)
		fill(c, inset(box, 2), c.theme.accent if i == selected else c.theme.fg)
	}
}

automation_draw :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	u := &e.automation
	row := automation_row(e)
	area := Box{SIDE, l.split, c.w - SIDE, l.bottom - l.split}
	hot := over(c, area)
	if hot {a^ = {}}
	fill(c, area, c.theme.panel)
	if row < 0 || area.w <= GUTTER + PAD + 10 {return}
	lane := automation_current(e)
	points := lane.points
	b := automation_plot(c, l)
	t := e.current.project.tracks[row]
	base := t.pan if u.pan else t.gain_db
	active := automation_selection(u, points)
	idx := -1
	tick := e.tick
	value := automation_value(points, tick, base) if !lane.bypassed else base
	if active >= 0 {tick, value = points[active].tick, points[active].value}
	if e.drag.action.op == .Automation && automation_valid(e, e.drag) {
		g := e.drag.automation
		points = automation_change(points, g)
		tick, value, active = g.tick, g.value, g.index
	} else if hot && c.mx >= b.x && c.mx < b.x + b.w {
		idx = automation_hit(c, e, b, points)
		if idx >= 0 {tick, value = points[idx].tick, points[idx].value} else {
			tick, value = automation_tick(c, e, clip_grid(e)), automation_at_y(b, c.my, u.pan)
		}
		a^ = automation_action(.Point, row, idx)
	}
	automation_controls(c, e, l, a, row, lane, tick, value)
	fill(c, {SIDE, l.split, area.w, 1}, c.theme.keyline)
	saved := clip_rows(c, {b.x, l.split + 1, b.w, area.h - 1})
	defer restore_rows(c, saved)
	bar := bar_ticks(e)
	view := timeline_window(e)
	lo, hi := visible_ticks(view)
	step, _ := ruler_density(view, b.w, bar)
	for at := lo / (bar * step) * (bar * step); at < hi; at += bar * step {
		fill(c, {timeline_x(c, e, at), l.split + 1, 1, area.h - 1}, c.theme.rule)
	}
	if !u.pan {
		for level in ([2]f64{-18, -36}) {
			fill(c, {b.x, automation_y(b, level, false), b.w, 1}, c.theme.rule)
		}
	}
	if section := display_section(e); section.last > section.first {
		for edge in ([2]int{section.first, section.last}) {
			x := timeline_x(c, e, edge)
			if x >= b.x &&
			   x <
				   b.x +
					   b.w {fill(c, {x, l.split + 1, 1, area.h - 1}, tint(c.theme.strip, c.theme.accent, 52))}
		}
	}
	mid := automation_y(b, 0, u.pan)
	fill(c, {b.x, mid, b.w, 1}, tint(c.theme.panel, c.theme.dim, 40))
	fill(c, {b.x, mid, 7, 1}, c.theme.dim)
	fill(c, {b.x + b.w - 7, mid, 7, 1}, c.theme.dim)
	if hot &&
	   a.op == .Automation &&
	   Automation_Op(a.delta) == .Point &&
	   e.drag.action.op == .None {
		x := clamp(timeline_x(c, e, tick), b.x, b.x + b.w - 1)
		y := automation_y(b, value, u.pan)
		fill(c, {x, b.y, 1, b.h}, c.theme.keyline)
		if idx < 0 {
			if y >= b.y && y <= b.y + b.h {
				frame_box(
					c,
					{clamp(x, b.x + 3, b.x + b.w - 4) - 3, y - 3, 7, 7},
					c.theme.panel,
					c.theme.dim,
				)
			}
		}
	}
	head := timeline_head(c, e)
	if head >= b.x &&
	   head < b.x + b.w {fill(c, {head, l.split + 1, 1, area.h - 1}, c.theme.playhead)}
	color := track_color(c, row)
	if lane.bypassed || len(points) == 0 {color = c.theme.soft}
	if lane.bypassed || len(points) == 0 {
		y := automation_y(b, base, u.pan)
		for x := b.x; x < b.x + b.w; x += 9 {fill(c, {x, y, 5, 1}, c.theme.dim)}
		if len(points) == 0 {
			label(
				c,
				{
					b.x + 10,
					b.y + (b.h * 3 / 4 if y < b.y + b.h / 2 else b.h / 4) - 11,
					b.w - 20,
					22,
				},
				"Click to add a point",
				c.theme.dim,
				.Caption,
				true,
			)
		}
	}
	if len(points) > 0 {automation_curve(c, e, b, points, base, color, idx, active)}
}

// The highlighted readout follows the effective value. The small mark at
// the static base stays still during playback and a temporary override.
automation_readout :: proc(c: ^Canvas, a: ^Action, b: Box, row: int, pan, on, drag: bool) {
	hot := over(c, b)
	frame_box(
		c,
		b,
		c.theme.armed if on else c.theme.bg,
		c.theme.accent if hot || drag || on else c.theme.rule,
	)
	if hot {a^ = automation_action(.Pan if pan else .Gain, row)}
}

automation_touch :: proc(e: ^Editor, a: Action) -> bool {
	p := e.current.project
	if a.row < 0 || a.row >= len(p.tracks) {return false}
	lane, ok := model.automation_lane(p, p.tracks[a.row].id, automation_parameter(a.op == .Pan))
	return ok && !lane.bypassed
}
