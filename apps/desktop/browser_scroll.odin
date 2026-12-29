package main

import "core:math"
import s "vendor:sdl3"

// A row index remains available to keyboard navigation and watch snapshots.
// Wheel and thumb motion use points, rounding only at the paint boundary.
List_Rows :: struct {
	view:        Box,
	step, count: int,
	first:       ^int,
	v:           ^List_Scroll,
}

rows_limit :: proc(r: List_Rows) -> int {
	return max(0, r.count * r.step - r.view.h)
}

rows_bar :: proc(r: List_Rows, width := 12) -> Scroll_Bar {
	bar := scroll_bar(r.view, r.count * r.step, r.v.offset)
	if width < bar.track.w {
		bar.track.x += bar.track.w - width
		bar.track.w = width
		bar.thumb.x, bar.thumb.w = bar.track.x, width
	}
	return bar
}

@(private)
rows_first :: proc(r: List_Rows) -> int {
	y, _ := scroll_pixels(r.v.offset, r.v.paint_scale)
	return y / r.step
}

rows_sync :: proc(r: List_Rows) {
	limit := rows_limit(r)
	v := r.v
	if r.first^ != rows_first(r) {
		v^ = {}
		scroll_direct(v, f64(clamp(r.first^, 0, r.count) * r.step), limit)
		v.painted = v.offset
	} else if v.goal > f64(limit) || v.offset > f64(limit) {
		scroll_direct(v, v.offset, limit)
	}
	if limit == 0 {v^ = {}}
	r.first^ = rows_first(r)
}

// Keyboard navigation reveals just the clipped edge. Keep the exact
// displayed fraction when the target is already fully in view.
rows_reveal :: proc(r: List_Rows, target: int) {
	if r.v == nil || target < 0 || target >= r.count {return}
	// Read a supplied first row only on initial placement. A queued
	// scroll can already have crossed a row since the last paint.
	if !r.v.has_paint {rows_sync(r)}
	top := target * r.step
	y := clamp(r.v.painted, f64(top + r.step - max(r.step, r.view.h)), f64(top))
	scroll_direct(r.v, y, rows_limit(r))
	// A held thumb no longer owns the list after keyboard navigation.
	r.v.dragging = false
	r.v.painted, r.v.precise_until = r.v.offset, 0
	r.first^ = rows_first(r)
}

// Scrolling does not audition, bind, or change the active file. When the
// old selection has left the view, navigate from the nearest full row of
// the last painted page. A visible fragment still counts as a selection.
rows_key_target :: proc(r: List_Rows, row, delta: int) -> int {
	if r.v == nil || !r.v.has_paint || delta == 0 {return row + delta}
	y, px := scroll_pixels(r.v.painted, r.v.paint_scale)
	bottom := y + r.view.h
	// A single physical pixel can clip the first row and expose the
	// next one at the bottom, even before a whole point has moved.
	tail := int(px != 0)
	if row < 0 && y + tail == 0 ||
	   row * r.step < bottom + tail && (row + 1) * r.step > y {return row + delta}
	if delta > 0 {return (y + tail + r.step - 1) / r.step + delta - 1}
	return bottom / r.step + delta
}

rows_wheel :: proc(c: ^Canvas, r: List_Rows, dy: f64, now: u64) -> bool {
	if r.v == nil || !over(c, r.view) || rows_limit(r) == 0 || dy == 0 {return false}
	rows_sync(r)
	if !list_wheel(c, r.v, dy, r.step, rows_limit(r), now) {return false}
	r.first^ = rows_first(r)
	return true
}

rows_press :: proc(c: ^Canvas, r: List_Rows, rail := 12) -> bool {
	if r.v == nil || !over(c, r.view) {return false}
	rows_sync(r)
	if !scroll_press(r.v, rows_bar(r, rail), c.mx, c.my) {return false}
	r.first^ = rows_first(r)
	return true
}

rows_motion :: proc(c: ^Canvas, r: List_Rows) -> bool {
	if r.v == nil || !r.v.dragging {return false}
	scroll_drag(r.v, rows_bar(r), c.my)
	r.first^ = rows_first(r)
	if !c.pressed {r.v.dragging = false}
	return true
}

Rows_Paint :: struct {
	clip:             Row_Clip,
	first, end, y, w: int,
	bar:              Scroll_Bar,
}

// Clip to a nested SDL viewport. Labels can still set independent clip
// rectangles, including inside the already translated Sounds dock.
rows_begin :: proc(c: ^Canvas, r: List_Rows, rail := 12) -> Rows_Paint {
	rows_sync(r)
	r.v.paint_scale = c.scale
	// Precise motion or a second detent may have advanced offset since
	// the last paint in the same event batch as this button press.
	if c.pressed && !r.v.dragging && r.v.has_paint && over(c, r.view) {
		scroll_direct(r.v, r.v.painted, rows_limit(r))
	} else {
		scroll_advance(r.v, s.GetTicks())
	}
	r.v.painted, r.v.has_paint = r.v.offset, true
	offset, extra_px := scroll_pixels(r.v.offset, c.scale)
	r.first^ = offset / r.step
	view := r.view
	d := Rows_Paint {
		first = r.first^,
		end   = min(r.count, (offset + view.h + r.step - 1 + int(extra_px != 0)) / r.step),
		y     = view.y - offset % r.step,
		w     = view.w,
		bar   = rows_bar(r, rail),
	}
	if d.bar.limit > 0 {d.w -= d.bar.track.w}
	clipped := extra_px != 0 || d.y != view.y || (d.end - d.first) * r.step > view.h
	d.clip = list_clip(c, view, clipped, offset, extra_px)
	if r.v.dragging || over(c, d.bar.track) {c.mx, c.my = -1000, -1000}
	return d
}

Row_Clip :: struct {
	viewport:                   s.Rect,
	preserve, clipped, trimmed: bool,
	mx, my, ox, oy:             int,
}

// Use a whole-pixel viewport translation. At quarter-step scales such
// as 125%, four logical points always advance by an integral pixel count.
// Keeping that grid fixed avoids rounding text and row edges differently.
@(private)
list_clip :: proc(
	c: ^Canvas,
	view: Box,
	clip: bool,
	points, pixels: int,
	horizontal := false,
) -> Row_Clip {
	shift, trim := 0, pixels
	fractional := c.scale != math.trunc(c.scale)
	if fractional {
		// Changing from local to window coordinates for a whole row can
		// move text sideways by one pixel at 125% and 175%.
		shift = points % 4
		trim +=
			int(math.round(f32(points) * c.scale)) - int(math.round(f32(points - shift) * c.scale))
	}
	d := clip_rows(c, view, clip || fractional, trim, horizontal)
	if horizontal {c.ox -= shift} else {c.oy -= shift}
	return d
}

clip_rows :: proc(
	c: ^Canvas,
	view: Box,
	clip := true,
	trim_px := 0,
	horizontal := false,
) -> Row_Clip {
	d := Row_Clip {
		mx = c.mx,
		my = c.my,
		ox = c.ox,
		oy = c.oy,
	}
	if !over(c, view) {c.mx, c.my = -1000, -1000}
	if !clip {return d}
	d.clipped = true
	d.preserve = s.RenderViewportSet(c.renderer)
	s.GetRenderViewport(c.renderer, &d.viewport)
	x, w := px_span(view.x - c.ox, view.w, c.scale)
	y, h := px_span(view.y - c.oy, view.h, c.scale)
	// At fractional scales the parent can be a pixel narrower than
	// its width rounded independently in panel coordinates.
	rect := s.Rect {
		d.viewport.x + i32(x),
		d.viewport.y + i32(y),
		max(0, min(i32(w), d.viewport.w - i32(x))),
		max(0, min(i32(h), d.viewport.h - i32(y))),
	}
	dx, dy := i32(0), i32(trim_px)
	if horizontal {dx, dy = dy, dx}
	rect.x -= dx
	rect.w += dx
	rect.y -= dy
	rect.h += dy
	s.SetRenderViewport(c.renderer, &rect)
	if trim_px > 0 {
		d.trimmed = true
		bounds := s.Rect{dx, dy, rect.w - dx, rect.h - dy}
		s.SetRenderClipRect(c.renderer, &bounds)
	}
	c.ox, c.oy = view.x, view.y
	return d
}

restore_rows :: proc(c: ^Canvas, d: Row_Clip) {
	c.mx, c.my, c.ox, c.oy = d.mx, d.my, d.ox, d.oy
	if d.trimmed {s.SetRenderClipRect(c.renderer, nil)}
	if d.preserve {
		vp := d.viewport
		s.SetRenderViewport(c.renderer, &vp)
	} else if d.clipped {s.SetRenderViewport(c.renderer, nil)}
}

rows_end :: proc(c: ^Canvas, r: List_Rows, d: Rows_Paint) {
	restore_rows(c, d.clip)
	draw_scroll_bar(c, d.bar, r.v.dragging)
}

browser_rows :: proc(e: ^Editor, bounds: Box) -> List_Rows {
	b := &e.browser
	if bounds.w < 90 || bounds.h < 34 || b.adding {return {}}
	view := Box{bounds.x, bounds.y + 1, bounds.w, bounds.h - 34}
	if b.library && !e.swap.active {
		view.y += 32
		view.h -= 31
		count := b.list.count if b.list != nil && !b.rescan && b.job.list == nil else 0
		if view.h <= 0 {return {}}
		return {view, SOUND_HEIGHT, count, &b.first, &b.library_scroll}
	}
	if view.h <= 0 || e.current == nil {return {}}
	return {view, SOUND_HEIGHT, len(e.current.project.samples), &e.first_sound, &b.project_scroll}
}

browser_dock_rows :: proc(e: ^Editor) -> List_Rows {
	g := &e.space.geometry
	if !g.visible[.Sounds] {return {}}
	return browser_rows(e, box_from_rect(panel_bounds(.Sounds, g.panel_rects[.Sounds])))
}

browser_scroll :: proc(c: ^Canvas, e: ^Editor, dy: f64, now: u64) {
	rows_wheel(c, browser_dock_rows(e), dy, now)
}

browser_scroll_press :: proc(c: ^Canvas, e: ^Editor) -> bool {
	return rows_press(c, browser_dock_rows(e))
}

browser_scroll_motion :: proc(c: ^Canvas, e: ^Editor) -> bool {
	b := &e.browser
	if !b.project_scroll.dragging && !b.library_scroll.dragging {return false}
	if !rows_motion(c, browser_dock_rows(e)) {
		b.project_scroll.dragging, b.library_scroll.dragging = false, false
	}
	return true
}

settings_rows :: proc(e: ^Editor, area: Box) -> List_Rows {
	if !e.settings.active {return {}}
	return settings_list(e, area, e.settings.page)
}

settings_list :: proc(e: ^Editor, area: Box, page: Settings_Page) -> List_Rows {
	st := &e.settings
	x, y, w := area.x + 1, area.y + 36, area.w - 2
	#partial switch page {
	case .Recording:
		return capture_rows(e, area)
	case .Audio:
		return {
			{x, y, w, OUTPUT_ROWS * 28},
			28,
			max(1, e.outputs.count) + 1,
			&st.first_output,
			&st.devices,
		}
	case .MIDI:
		return {
			{x, y, w, MIDI_ROWS * 28},
			28,
			len(e.midi.devices) + 1,
			&st.first_midi,
			&st.devices,
		}
	case .Shortcuts:
		p := &e.shortcuts.panel
		return {
			{area.x, area.y + 57, area.w, max(1, (area.h - 118) / 26) * 26},
			26,
			p.count,
			&p.scroll,
			&p.viewport,
		}
	}
	return {}
}

settings_wheel :: proc(c: ^Canvas, e: ^Editor, dy: f64, now: u64) {
	p := &e.shortcuts.panel
	if e.settings.page == .Shortcuts {
		if p.binding {return}
		palette_wheel_count(e, p)
	}
	if rows_wheel(c, settings_rows(e, settings_area(c)), dy, now) &&
	   e.settings.page == .Shortcuts {p.browsing = true}
}

lists_animating :: proc(e: ^Editor) -> bool {
	if e.starter.active {
		st := &e.starter
		return st.mode == .Browse && st.job == nil && st.viewport.goal != st.viewport.offset
	}
	if e.plugin.active {
		b := &e.plugin
		files, params := &b.files.viewport, &b.params.viewport
		if b.bank.mode != .Closed {
			return(
				files.goal != files.offset ||
				b.bank.mode == .Browse && b.bank.viewport.goal != b.bank.viewport.offset \
			)
		}
		return files.goal != files.offset || params.goal != params.offset && plugin_ready(b)
	}
	if e.settings.active {
		v := &e.settings.devices
		if e.settings.page == .Shortcuts {v = &e.shortcuts.panel.viewport}
		return v.goal != v.offset
	}
	if e.space.geometry.visible[.Arrangement] &&
	   e.nav.tracks.motion.goal != e.nav.tracks.motion.offset {return true}
	if e.space.geometry.visible[.Mixer] && mixer_animating(&e.mix) {return true}
	if e.nav.step_motion.goal != e.nav.step_motion.offset &&
	   sequencer_dock_rows(e).v != nil {return true}
	if e.space.geometry.visible[.Roll] &&
	   e.grid.pattern != nil &&
	   len(e.grid.rows) > 0 &&
	   e.nav.keys.motion.goal != e.nav.keys.motion.offset {return true}
	v := browser_dock_rows(e).v
	return v != nil && v.goal != v.offset
}

cancel_lists :: proc(e: ^Editor) {
	mixer_stop(&e.mix)
	views := [?]^List_Scroll {
		&e.mix.list,
		&e.nav.step_motion,
		&e.browser.project_scroll,
		&e.browser.library_scroll,
		&e.settings.devices,
		&e.shortcuts.panel.viewport,
		&e.plugin.files.viewport,
		&e.plugin.params.viewport,
		&e.plugin.bank.viewport,
		&e.starter.viewport,
	}
	for v in views {
		v.dragging = false
		v.goal, v.origin, v.precise_until = v.offset, v.offset, 0
	}
}
