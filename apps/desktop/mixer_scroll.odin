package main

import s "vendor:sdl3"

// The bank moves below the pager. Master and the routing inspector stay
// in fixed coordinates, even when the inspector overlays a narrow bank.
mixer_bank :: proc(c: ^Canvas, e: ^Editor, ml: ^Mixer_Layout, panel: Box, overlay: bool) -> Box {
	m := &e.mix
	axis := &m.bank
	n := len(e.current.project.tracks)
	width := min(ml.visible * ml.step, ml.master_x - SIDE - 10)
	if overlay {width = min(width, panel.x - SIDE - 10)}
	// A narrow inspector hides some of the nominal bank. Keep its last
	// strips reachable and reveal keyboard targets in the exposed area.
	ml.visible = max(1, width / ml.step)
	m.visible = ml.visible
	bind_rows(axis, m.first, n, ml.step, max(ml.step, width))
	v := &axis.motion
	v.paint_scale = c.scale
	if c.pressed || e.drag.action.op != .None {mixer_stop(m)}
	scroll_advance(v, s.GetTicks())
	axis.painted, v.painted, v.has_paint = v.offset, v.offset, true
	m.first = row_goal(axis)
	pos, px := scroll_pixels(v.offset, c.scale)
	ml.first, ml.slide, ml.pixels = pos / ml.step, pos % ml.step, px
	ml.count = min(n - ml.first, (ml.slide + max(0, width) + ml.step - 1 + int(px != 0)) / ml.step)
	box := Box{SIDE + 10, ml.y, max(0, width), ml.h}
	m.bank_area = box
	return box
}

mixer_stop :: proc(m: ^Mixer_State) {
	axis := &m.bank
	if axis.step == 0 {return}
	scroll_direct(&axis.motion, axis.painted, axis.limit)
	axis.motion.painted = axis.painted
	axis.motion.precise_until = 0
	m.first = row_goal(axis)
}

mixer_list :: proc(m: ^Mixer_State) -> List_Rows {
	if m.list_step <= 0 || m.list_area.h <= 0 || m.list_area.w <= 0 {return {}}
	return {m.list_area, m.list_step, m.count, &m.offset, &m.list}
}

mixer_rows :: proc(m: ^Mixer_State, b: Box, step, count: int) -> List_Rows {
	if m.list_step > 0 && m.list_step != step {
		scroll_direct(
			&m.list,
			m.list.offset * f64(step) / f64(m.list_step),
			max(0, count * step - b.h),
		)
		m.list.painted = m.list.offset
	}
	m.list_step, m.list_area = step, b
	m.count, m.rows = count, max(1, b.h / step)
	return mixer_list(m)
}

mixer_scroll :: proc(c: ^Canvas, e: ^Editor, dx, dy: f64, now: u64) {
	m := &e.mix
	if over(c, m.list_area) {rows_wheel(c, mixer_list(m), dy, now); return}
	axis := &m.bank
	if axis.limit <= 0 || !over(c, m.bank_area) {return}
	// SDL positive X travels right. A wheel-down detent also advances one
	// channel. Keep the contact axis through the native momentum tail.
	g := &c.wheel
	if g.owner == 0 {m.horizontal = abs(dx) > abs(dy)}
	delta := -dx if m.horizontal else dy
	if delta == 0 || !list_wheel(c, &axis.motion, delta, axis.step, axis.limit, now) {return}
	m.first = row_goal(axis)
}

mixer_animating :: proc(m: ^Mixer_State) -> bool {
	v := &m.bank.motion
	return(
		m.bank_area.w > 0 && v.goal != v.offset ||
		m.list_area.h > 0 && m.list.goal != m.list.offset \
	)
}
