package main

import pref "../../src/preferences"
import "core:math"

// Positions are in logical points. Keep fractions until rasterization, so a
// stream of subpixel movements has the same effect as a single larger one.
List_Scroll :: struct {
	offset, goal, origin:   f64,
	painted:                f64, // last list position available for hit testing
	duration, tangent:      f64,
	started, precise_until: u64,
	device:                 u32,
	unpainted_wheel:        bool,
	dragging, has_paint:    bool,
	grab_y:                 int,
	grab_offset:            f64,
	paint_scale:            f32,
}

// Pointer coordinates are integral points. Keep the remainder in physical
// pixels so slow motion can advance one pixel at a time on a Retina screen.
// Choose the last point at or above the painted edge for row hit testing.
@(private)
scroll_pixels :: proc(offset: f64, scale: f32) -> (points, pixels: int) {
	density := max(1.0, f64(scale))
	paint := int(math.round(offset * density))
	points = int(offset)
	if int(math.round(f64(points + 1) * density)) <= paint {points += 1}
	pixels = paint - int(math.round(f64(points) * density))
	return
}

Scroll_Bar :: struct {
	track, thumb: Box,
	limit:        int,
}

scroll_direct :: proc(s: ^List_Scroll, y: f64, limit: int) {
	s.offset = clamp(y, 0, f64(max(0, limit)))
	s.goal, s.origin = s.offset, s.offset
	s.duration, s.tangent = 0, 0
	s.unpainted_wheel = false
}

scroll_advance :: proc(s: ^List_Scroll, now: u64) -> f64 {
	// Drawing at the very start of a detent can leave the view unchanged.
	speed := scroll_sample(s, now)
	if s.unpainted_wheel && s.offset != s.painted {
		scale := max(1.0, f64(s.paint_scale))
		if math.round(s.offset * scale) != math.round(s.painted * scale) {
			s.unpainted_wheel = false
		}
	}
	return speed
}

// Cubic Hermite with a zero terminal velocity. A detent during flight
// carries forward the exact current speed. Limit the tangent for a
// monotone approach with no overshoot and a finite idle deadline.
@(private)
scroll_sample :: proc(s: ^List_Scroll, now: u64) -> f64 {
	if s.offset == s.goal {return 0}
	elapsed := f64(max(now, s.started) - s.started)
	if elapsed >= s.duration {s.offset = s.goal; return 0}
	t := elapsed / s.duration
	k := 1 - t
	span := s.goal - s.origin
	s.offset = s.origin + span * t * t * (3 - 2 * t) + s.tangent * t * k * k
	return (6 * span * t * k + s.tangent * k * (1 - 3 * t)) / s.duration
}

scroll_wheel :: proc(
	s: ^List_Scroll,
	dy: f64,
	row, limit: int,
	now: u64,
	precise := false,
	device: u32 = 0,
	fractional_rows := ODIN_OS != .Darwin,
	fine_burst := false,
	glide := pref.Wheel_Glide.Normal,
	age_ms := 0.0,
) {
	if dy == 0 || s.dragging || math.is_nan(dy) || math.is_inf(dy) {return}
	// SDL exposes precise and detent events through the same field. Preserve
	// integral samples within a burst, but only from the same device.
	same_device := s.device == device
	burst := s.precise_until != 0 && now <= s.precise_until && same_device
	// On diagonal gestures only the other axis may be fractional. Use
	// the same device-scoped burst hint for combined and split packets.
	if precise || fine_burst || math.trunc(dy) != dy || burst {
		s.precise_until = 0 if precise else now + 180
		s.device = device
		// SDL's Cocoa backend converts precise motion to 0.1 units per point.
		unit := 10.0 if precise || !fractional_rows else f64(row)
		// A finger taking over from an animated wheel starts at the frame
		// on screen. Continue accumulating subsequent precise packets.
		base := s.painted if s.has_paint && s.goal != s.offset else s.offset
		// An unphased burst may start with whole units. Before the first
		// paint, count those units just as if the fraction had arrived
		// first. Never pull in a displayed glide or an opposing detent.
		if !precise &&
		   fractional_rows &&
		   same_device &&
		   s.unpainted_wheel &&
		   now >= s.started &&
		   f64(now - s.started) < s.duration &&
		   (s.goal - s.offset) * dy < 0 {base = s.goal}
		scroll_direct(s, base - dy * unit, limit)
		return
	}
	s.precise_until = 0
	// A detent moves one row. Reverse at the displayed position so the list
	// never moves the wrong way while cancelling a previous wheel burst.
	at_rest := s.has_paint && s.offset == s.painted && s.offset == s.goal
	reverse := (s.goal - s.offset) * dy > 0
	if reverse && s.has_paint {scroll_direct(s, s.painted, limit)}
	speed := scroll_sample(s, now)
	base := s.offset if reverse else s.goal
	goal := clamp(base - dy * f64(row), 0, f64(max(0, limit)))
	// Apply a preference change on the next notch. Keep any outstanding
	// travel in the same direction, even when already aiming for the edge.
	if glide == .Off {
		s.device = device
		scroll_direct(s, goal, limit)
		return
	}
	// Further outward detents at an edge keep the original landing time.
	if goal == s.goal {return}
	s.unpainted_wheel = s.goal == s.offset || s.unpainted_wheel && same_device
	s.device = device
	s.origin, s.started, s.goal = s.offset, now, goal
	span := s.goal - s.origin
	s.duration = 106 + min(58.0, 16.0 * abs(span) / f64(max(1, row)))
	if glide == .Short {s.duration *= 0.5}
	// A first detent waiting behind presentation can otherwise spend
	// another frame on the old pixel. Allow up to 8 ms of queue time at
	// the initial speed, capped at one physical pixel. Leave offset
	// alone here so a click or precise input can still take over.
	if at_rest && age_ms > 0 {
		pixel := 1 / max(1.0, f64(s.paint_scale))
		lead := span * 1.9 * min(age_ms, 8.0) / s.duration
		s.origin += clamp(lead, -pixel, pixel)
		span = s.goal - s.origin
	}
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
	// A rounded thumb can represent several rows. Use pointer displacement
	// from the press, never the rounded thumb as a new absolute origin.
	delta := f64(y - s.grab_y) * f64(bar.limit) / f64(travel)
	scroll_direct(s, s.grab_offset + delta, bar.limit)
}

scroll_press :: proc(s: ^List_Scroll, bar: Scroll_Bar, x, y: int) -> bool {
	if !inside(bar.track, x, y) {return false}
	s.dragging, s.precise_until = true, 0
	scroll_direct(s, s.offset, bar.limit)
	if !inside(bar.thumb, x, y) {
		s.grab_y, s.grab_offset = bar.track.y + bar.thumb.h / 2, 0
		scroll_drag(s, bar, y)
	}
	// A rail jump can clamp at either end. Anchor the drag at the actual
	// landing so the first pixel of reverse travel moves the thumb.
	s.grab_y, s.grab_offset = y, s.offset
	return true
}

draw_scroll_bar :: proc(c: ^Canvas, b: Scroll_Bar, dragging: bool) {
	if b.limit <= 0 {return}
	hot := dragging || over(c, b.track)
	w := 5 if hot else 3
	x := b.track.x + b.track.w - min(3, (b.track.w - w) / 2) - w
	fill(c, {x, b.track.y, w, b.track.h}, c.theme.rule)
	fill(c, {x, b.thumb.y, w, b.thumb.h}, c.theme.accent if hot else c.theme.soft)
}
