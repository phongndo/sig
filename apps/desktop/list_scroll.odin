package main

import "core:math"

// Positions are in logical points. Keep fractions until rasterization, so a
// stream of subpixel movements has the same effect as a single larger one.
List_Scroll :: struct {
	offset, goal, origin:   f64,
	painted:                f64, // last list position available for hit testing
	duration, tangent:      f64,
	started, precise_until: u64,
	dragging, has_paint:    bool,
	grab:                   int,
}

Scroll_Bar :: struct {
	track, thumb: Box,
	limit:        int,
}

scroll_direct :: proc(s: ^List_Scroll, y: f64, limit: int) {
	s.offset = clamp(y, 0, f64(max(0, limit)))
	s.goal, s.origin = s.offset, s.offset
	s.duration, s.tangent = 0, 0
}

// Cubic Hermite with a zero terminal velocity. A detent during flight
// carries forward the exact current speed. Limit the tangent for a
// monotone approach with no overshoot and a finite idle deadline.
scroll_advance :: proc(s: ^List_Scroll, now: u64) -> f64 {
	if s.offset == s.goal {return 0}
	elapsed := f64(max(now, s.started) - s.started)
	if elapsed >= s.duration {s.offset = s.goal; return 0}
	t := elapsed / s.duration
	k := 1 - t
	span := s.goal - s.origin
	s.offset = s.origin + span * t * t * (3 - 2 * t) + s.tangent * t * k * k
	return (6 * span * t * k + s.tangent * k * (1 - 3 * t)) / s.duration
}

scroll_wheel :: proc(s: ^List_Scroll, dy: f64, row, limit: int, now: u64, precise := false) {
	if dy == 0 || s.dragging || math.is_nan(dy) || math.is_inf(dy) {return}
	speed := scroll_advance(s, now)
	// SDL exposes precise and detent events through the same field. Preserve
	// integral samples in a trackpad gesture including OS-supplied momentum.
	if precise || math.trunc(dy) != dy || (s.precise_until != 0 && now <= s.precise_until) {
		s.precise_until = 0 if precise else now + 180
		// SDL's Cocoa backend converts precise motion to 0.1 units per point.
		unit := 10.0 if precise || ODIN_OS == .Darwin else f64(row)
		scroll_direct(s, s.offset - dy * unit, limit)
		return
	}
	// A detent moves one row. Reverse at the displayed position so the list
	// never moves the wrong way while cancelling a previous wheel burst.
	base := s.offset if (s.goal - s.offset) * dy > 0 else s.goal
	s.origin, s.started = s.offset, now
	s.goal = clamp(base - dy * f64(row), 0, f64(max(0, limit)))
	span := s.goal - s.origin
	s.duration = 106 + min(58.0, 16.0 * abs(span) / f64(max(1, row)))
	s.tangent = span * 1.9
	if speed * span > 0 {
		s.tangent = span * clamp(speed * s.duration / span, 0.0, 3.0)
	}
}

scroll_bar :: proc(view: Box, height: int, offset: f64) -> Scroll_Bar {
	if height <= view.h || view.h < 16 {return {}}
	track := Box{view.x + view.w - 12, view.y + 2, 12, view.h - 4}
	thumb := track
	thumb.h = min(track.h, max(18, track.h * view.h / height))
	limit := height - view.h
	thumb.y += int(math.round(f64(track.h - thumb.h) * clamp(offset / f64(limit), 0, 1)))
	return {track, thumb, limit}
}

scroll_drag :: proc(s: ^List_Scroll, bar: Scroll_Bar, y: int) {
	if !s.dragging {return}
	travel := bar.track.h - bar.thumb.h
	if travel <= 0 {return}
	scroll_direct(s, f64(y - bar.track.y - s.grab) * f64(bar.limit) / f64(travel), bar.limit)
}

scroll_press :: proc(s: ^List_Scroll, bar: Scroll_Bar, x, y: int) -> bool {
	if !inside(bar.track, x, y) {return false}
	s.dragging = true
	scroll_direct(s, s.offset, bar.limit)
	if inside(bar.thumb, x, y) {
		s.grab = y - bar.thumb.y
	} else {
		s.grab = bar.thumb.h / 2
		scroll_drag(s, bar, y)
	}
	return true
}

draw_scroll_bar :: proc(c: ^Canvas, b: Scroll_Bar, dragging: bool) {
	if b.limit <= 0 {return}
	hot := dragging || over(c, b.track)
	w := 5 if hot else 3
	x := b.track.x + b.track.w - 3 - w
	fill(c, {x, b.track.y, w, b.track.h}, c.theme.rule)
	fill(c, {x, b.thumb.y, w, b.thumb.h}, c.theme.accent if hot else c.theme.soft)
}
