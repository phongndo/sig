package main

// The sequencer scrolls independently of the active sound. A fling must
// never redirect incoming MIDI, change the velocity lane or drop a roll
// selection. Reuse the browser projection and the existing right gutter.
sequencer_rows :: proc(e: ^Editor, x, y, w: int, l: Layout) -> List_Rows {
	g := &e.grid
	if g.pattern == nil || len(g.rows) == 0 || w <= 0 || l.velocity <= l.pad_top {return {}}
	r := List_Rows {
		view  = {x, y + l.pad_top, w, l.velocity - l.pad_top},
		step  = l.pad_height,
		count = len(g.rows),
		first = &g.first,
		v     = &e.nav.step_motion,
	}
	return r
}

sequencer_follow :: proc(e: ^Editor, r: List_Rows) {
	g := &e.grid
	// Focus from another panel may have changed while hidden. Clicking a
	// partial pad must not move it under a paint gesture.
	if e.nav.step_sound != g.row {
		top := f64(g.row * r.step)
		if !r.v.has_paint ||
		   top >= r.v.painted + f64(r.view.h) ||
		   top + f64(r.step) <= r.v.painted {
			rows_reveal(r, g.row)
		}
		e.nav.step_sound = g.row
	}
}

sequencer_dock_rows :: proc(e: ^Editor) -> List_Rows {
	g := &e.space.geometry
	if !g.visible[.Sequencer] {return {}}
	if wave_active(e) {return {}}
	b := g.panel_rects[.Sequencer]
	return sequencer_rows(e, b.x, b.y, b.w, detail_layout(e, b.h, .Steps))
}

sequencer_scroll :: proc(c: ^Canvas, e: ^Editor, dy: f64, now: u64) {
	r := sequencer_dock_rows(e)
	if r.v == nil || !over(c, r.view) || rows_limit(r) == 0 || dy == 0 {return}
	if !wheel_claim(&c.wheel, uintptr(r.v)) {return}
	sequencer_follow(e, r)
	rows_sync(r)
	scroll_wheel(
		r.v,
		dy,
		r.step,
		rows_limit(r),
		now,
		c.wheel.phase != .Wheel,
		c.wheel.device,
		fractional_rows = true,
		fine_burst = wheel_fine(&c.wheel, now),
		glide = e.settings.current.wheel_glide,
		age_ms = c.wheel.age_ms,
	)
	r.first^ = rows_first(r)
}
