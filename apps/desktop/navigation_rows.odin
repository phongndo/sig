package main

import ws "../../src/workspace"
import s "vendor:sdl3"

// first_track and base are the whole-row destination used by commands.
// Drawing and pointer gestures always use the displayed position. Both
// axes count down the screen, from track zero or MIDI pitch 127.
Row_Axis :: struct {
	motion:            List_Scroll,
	painted:           f64,
	step, span, limit: int,
}

Row_Window :: struct {
	first, end, y, step: int,
	points, pixels:      int, // same scroll translation for every layer and the hit map
}

row_y :: proc(v: Row_Window, row: int) -> int {
	return v.y + (row - v.first) * v.step
}

row_at :: proc(v: Row_Window, y: int) -> int {
	return clamp(v.first + (y - v.y) / v.step, v.first, v.end - 1)
}

row_window :: proc(axis: ^Row_Axis, top, count: int) -> Row_Window {
	at, px := scroll_pixels(axis.motion.offset, axis.motion.paint_scale)
	step := axis.step
	end := min(count, (at + axis.span + step - 1 + int(px != 0)) / step)
	return {at / step, end, top - at % step, step, at, px}
}

@(private)
clip_music_rows :: proc(c: ^Canvas, view: Box, rows: Row_Window, clip := true) -> Row_Clip {
	return list_clip(c, view, clip, rows.points, rows.pixels)
}

row_goal :: proc(axis: ^Row_Axis) -> int {
	return int(stable_tick(axis.motion.goal / f64(max(1, axis.step))))
}

// A changed panel size preserves the first row and its exposed fraction.
// A keyboard or project command that changed the row takes precedence.
bind_rows :: proc(axis: ^Row_Axis, first, count, step, span: int) {
	limit := max(0, count * step - span)
	m := &axis.motion
	if axis.step == 0 || row_goal(axis) != first {
		scroll_direct(m, f64(first * step), limit)
	} else if axis.step != step || axis.span != span || axis.limit != limit {
		scroll_direct(m, m.offset * f64(step) / f64(axis.step), limit)
	} else {return}
	axis.painted = m.offset
	axis.step, axis.span, axis.limit = step, span, limit
}

track_rows :: proc(e: ^Editor, l: Layout) -> ^Row_Axis {
	axis := &e.nav.tracks
	bind_rows(
		axis,
		e.first_track,
		len(e.current.project.tracks),
		max(1, l.lane),
		max(1, l.split - LANES),
	)
	e.first_track = row_goal(axis)
	return axis
}

pitch_rows :: proc(e: ^Editor, l: Layout) -> ^Row_Axis {
	axis := &e.nav.keys
	if e.roll.center {
		e.visible_keys = l.keys
		focus_pitch(e)
		if e.roll.focused &&
		   e.roll.selection.count == 1 &&
		   (e.roll.pitch < e.base || e.roll.pitch >= e.base + l.keys) {
			e.base = clamp(e.roll.pitch - l.keys / 2, 0, 128 - l.keys)
		}
		e.roll.center = false
	}
	prev := e.visible_keys if axis.step > 0 else l.keys
	bind_rows(axis, 128 - prev - e.base, 128, l.height, max(1, l.velocity - l.pad_top))
	e.visible_keys = l.keys
	e.base = 128 - l.keys - row_goal(axis)
	return axis
}

stop_row_axis :: proc(e: ^Editor, axis: ^Row_Axis) {
	m := &axis.motion
	if axis.span == 0 || m.goal == axis.painted && m.offset == axis.painted {return}
	// A wheel packet may have retargeted motion since the last paint.
	scroll_direct(m, axis.painted, axis.limit)
	if axis == &e.nav.tracks {e.first_track = row_goal(axis)} else {
		e.base = 128 - e.visible_keys - row_goal(axis)
	}
}

stop_rows :: proc(e: ^Editor) {
	stop_row_axis(e, &e.nav.tracks)
	stop_row_axis(e, &e.nav.keys)
	if v := &e.nav.step_motion;
	   v.has_paint && !v.dragging && (v.offset != v.painted || v.goal != v.offset) {
		if r := sequencer_dock_rows(e); r.v != nil {
			scroll_direct(v, v.painted, rows_limit(r))
			r.first^ = rows_first(r)
		}
	}
}

advance_rows :: proc(c: ^Canvas, e: ^Editor, axis: ^Row_Axis, now: u64 = 0) {
	axis.motion.paint_scale = c.scale
	if c.pressed || e.drag.action.op != .None {stop_rows(e); return}
	scroll_advance(&axis.motion, now if now > 0 else s.GetTicks())
	axis.painted = axis.motion.offset
}

wheel_rows :: proc(
	e: ^Editor,
	panel: ws.Panel,
	dy: f64,
	now: u64,
	precise: bool,
	device: u32 = 0,
	fine_burst := false,
	age_ms := 0.0,
) {
	if dy == 0 {return}
	h := e.space.geometry.panel_rects[panel].h
	axis: ^Row_Axis
	if panel == .Arrangement {
		axis = track_rows(e, arrangement_layout(e, h + HEADER))
	} else {
		axis = pitch_rows(e, detail_layout(e, h, .Roll))
	}
	// Untagged high-resolution wheels report fractions of a detent.
	// AppKit contact and momentum are already in tenths of a point.
	axis.motion.painted, axis.motion.has_paint = axis.painted, true
	scroll_wheel(
		&axis.motion,
		dy,
		axis.step,
		axis.limit,
		now,
		precise,
		device,
		fractional_rows = true,
		fine_burst = fine_burst,
		glide = e.settings.current.wheel_glide,
		age_ms = age_ms,
	)
	if panel == .Arrangement {e.first_track = row_goal(axis)} else {
		e.base = 128 - e.visible_keys - row_goal(axis)
	}
}

// Track arrows and octave controls retain partial rows between steps.
step_rows :: proc(axis: ^Row_Axis, delta: int) {
	next := axis.motion.offset + f64(delta * axis.step)
	scroll_direct(&axis.motion, next, axis.limit)
	axis.painted = axis.motion.offset
}

// Move only the distance needed to show the whole target row.
reveal_row :: proc(axis: ^Row_Axis, row: int) {
	bottom := (row + 1) * axis.step
	next := clamp(
		axis.motion.offset,
		f64(bottom - max(axis.step, axis.span)),
		f64(row * axis.step),
	)
	scroll_direct(&axis.motion, next, axis.limit)
	axis.painted = axis.motion.offset
}

reveal_track :: proc(e: ^Editor, track: int) {
	if track < 0 {return}
	if !e.space.geometry.visible[.Arrangement] {
		e.nav.tracks = {}
		e.first_track = track
		return
	}
	h := e.space.geometry.panel_rects[.Arrangement].h
	axis := track_rows(e, arrangement_layout(e, h + HEADER))
	reveal_row(axis, track)
	e.first_track = row_goal(axis)
}

// Embedded canvases can begin a note gesture before the first paint.
key_window :: proc(e: ^Editor, top, height: int) -> Row_Window {
	if e.nav.keys.span > 0 {return row_window(&e.nav.keys, top, 128)}
	first := 128 - e.base - e.visible_keys
	return {first, first + e.visible_keys, top, height, 0, 0}
}
