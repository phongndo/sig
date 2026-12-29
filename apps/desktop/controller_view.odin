package main

import "../../src/model"
import "core:fmt"

lane_button :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	index_lane(e)
	b := roll_control(.Data, l.velocity)
	h := l.bottom - l.velocity
	if h < 50 {b.y = l.velocity + (h - b.h) / 2}
	t, k := c.theme, e.roll.data.lane
	hot := over(c, b)
	fill(c, b, t.hover if hot else t.focus)
	name := lane_info(k).title
	label(c, {b.x + 7, b.y, b.w - 36, b.h}, name, t.fg, .Caption)
	if len(e.grid.pattern.expression) > 0 {
		fill(c, {b.x + b.w - 35, b.y + b.h / 2 - 2, 4, 4}, t.accent)
	}
	icon(c, {b.x + b.w - 24, b.y, 20, b.h}, .Down, t.dim)
	if hot {a^ = {
			op    = .RollMenu,
			delta = int(Roll_Menu.Data),
		}}
}

@(private)
lane_readout :: proc(c: ^Canvas, e: ^Editor, l: Layout, value, tick: int) {
	if l.bottom - l.velocity < 50 {return}
	k, x, y, t := e.roll.data.lane, SIDE + 18, l.velocity + 29, c.theme
	unit := lane_info(k).unit
	label(c, {x, y, 64, 20}, unit, t.dim, .Small)
	title := fmt.tprint(value)
	if k == .Bend {title = fmt.tprintf("%+d", value - 8192)}
	if k == .Pedal {
		label(c, {x + 54, y, 45, 20}, "Down" if value >= 64 else "Up", t.dim, .Small)
	}
	figures(c, {x + 90, y, 60, 20}, title, t.accent, .Caption)
	if l.bottom - l.velocity >= 72 {
		label(c, {x, y + 21, 80, 20}, "Pattern tick", t.soft, .Small)
		figures(c, {x + 78, y + 21, 72, 20}, fmt.tprint(tick), t.dim)
	}
}

@(private)
Lane_Column :: struct {
	x, low, high, y, count: int,
}

// Resolve every hit before combining ink. One vertical span per screen
// column preserves subpixel transients and the final value held to the
// next column. Sparse events keep their individual square handles.
@(private)
draw_column :: proc(c: ^Canvas, col: Lane_Column, end, base: int, ink, held, under: u32) {
	if end > col.x {
		if col.y !=
		   base {fill(c, {col.x, min(col.y, base), end - col.x, abs(col.y - base)}, under)}
		fill(c, {col.x, col.y, end - col.x, 1}, held)
	}
	if col.count == 0 {return}
	fill(c, {col.x, col.low, 1, col.high - col.low + 1}, held)
	if col.count ==
	   1 {fill(c, {col.x - 2, col.y - 2, 5, 5}, ink)} else {fill(c, {col.x, col.y - 1, 1, 3}, ink)}
}

controller_lane :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	g, k, t := &e.grid, e.roll.data.lane, c.theme
	view, grid := roll_window(e), roll_snap(e)
	span := c.w - LEFT - PAD
	last := min(c.w - PAD, LEFT + time_x(view, g.pattern.length, span))
	if last <= LEFT {return}
	area := Box{LEFT, l.velocity + 1, last - LEFT + 1, l.bottom - l.velocity - 1}
	hot := over(c, area)
	first, stop := visible_ticks(view)
	for slot := snap_slot(grid, first);; slot += 1 {
		tick := snap_onset(grid, slot)
		if tick > stop || tick > g.pattern.length {break}
		x := LEFT + time_x(view, tick, span)
		if x < LEFT || x > last {continue}
		fill(c, {x, area.y, 1, area.h}, t.rule if tick % beat_ticks(e) == 0 else t.strip)
	}
	neutral := model.expression_neutral(lane_info(k).kind)
	base := controller_y(l, k, neutral)
	fill(c, {LEFT, base, area.w, 1}, t.hover)
	if k == .Pedal {fill(c, {LEFT, controller_y(l, k, 64), area.w, 1}, t.rule)}
	ink, under := t.accent, tint(t.bg, t.accent, 18)
	held := tint(t.bg, t.accent, 70)
	points, d := e.roll.data.points[:], &e.drag
	dragging := controller_current(e, d)
	// Merge the preview with the sorted lane without changing it, even
	// if the moving point crosses several others or shares a timestamp.
	preview := Controller_Point{d.col, d.row, d.value, d.control.phase}
	if d.row < 0 {preview.index = len(g.pattern.expression)}
	pending := dragging
	value, at := neutral, clamp(e.tick - g.clip.tick, 0, g.pattern.length)
	if hot {at = min(roll_tick(c, e, c.mx), g.pattern.length)}
	if dragging {at, value = preview.tick, preview.value}
	col := Lane_Column{LEFT, base, base, base, 0}
	best := 50
	handle: Box
	if hot {a^ = {
			op  = .ControlPoint,
			row = -1,
		}}
	for i := 0; i < len(points) || pending; {
		p := preview
		if !pending || i < len(points) && point_before(points[i], preview) {
			p = points[i]
			i += 1
			if dragging && p.index == d.row {continue}
		} else {pending = false}
		if p.tick > stop {break}
		yy := controller_y(l, k, p.value)
		if !dragging && p.tick <= at {value = p.value}
		if p.tick < first {col = Lane_Column{LEFT, yy, yy, yy, 0}; continue}
		xx := LEFT + time_x(view, p.tick, span)
		if xx > last {break}
		if xx != col.x {
			draw_column(c, col, xx, base, ink, held, under)
			col = Lane_Column{xx, col.y, col.y, col.y, 0}
		}
		col.low, col.high, col.y = min(col.low, yy), max(col.high, yy), yy
		col.count += 1
		dx, dy := xx - c.mx, yy - c.my
		dist := dx * dx + dy * dy
		if dragging {
			if p.index == preview.index {handle = {xx - 4, yy - 4, 9, 9}}
		} else if hot && dist <= best {
			best = dist
			a^ = {
				op    = .ControlPoint,
				row   = p.index,
				col   = p.tick,
				delta = p.value,
			}
			handle = {xx - 4, yy - 4, 9, 9}
		}
	}
	if len(points) > 0 || dragging {draw_column(c, col, last, base, ink, held, under)}
	if handle.w > 0 {outline(c, handle, t.fg); fill(c, inset(handle, 2), t.fg)}
	if hot && a.row >= 0 && !dragging {at, value = a.col, a.delta}
	lane_readout(c, e, l, value, at)
}
