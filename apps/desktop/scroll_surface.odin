package main

import s "vendor:sdl3"

// Only the private AppKit events carry these tags in integer_y. Mouse
// IDs and ordinary SDL wheel fields are never interpreted as phase tags.
SCROLL_BEGAN :: 1
SCROLL_CHANGED :: 2
SCROLL_CANCELLED :: 3

// A contact, then its momentum, belongs to the control under the initial
// touch. Retain the hit point and modifier even if the pointer moves.
// An intervening key, click or blur clears the owner in the event loop.
Wheel_Gesture :: struct {
	phase:    Wheel_Phase,
	device:   u32,
	owner:    uintptr, // identity only, never dereferenced across events
	x, y:     int,
	mod:      s.Keymod,
	fraction: f64,
	last:     u64,
}

wheel_begin :: proc(
	c: ^Canvas,
	ev: s.MouseWheelEvent,
	phase: Wheel_Phase,
	mod: s.Keymod,
	now: u64,
) -> bool {
	g := &c.wheel
	switch phase {
	case .Wheel:
		g^ = {
			device = u32(ev.which),
		}
	case .Contact:
		if ev.integer_y == SCROLL_CANCELLED {g^ = {}; return false}
		if ev.integer_y == SCROLL_CHANGED && g.phase != .Contact {return false}
		// Some precise devices supply no native phases.
		if g.phase != .Contact ||
		   ev.integer_y == SCROLL_BEGAN ||
		   ev.integer_y == 0 && now - g.last > 250 {
			g^ = {
				phase = .Contact,
				x     = int(ev.mouse_x),
				y     = int(ev.mouse_y),
				mod   = mod,
			}
		}
		g.last = now
	case .Momentum:
		if g.owner == 0 {return false}
		g.phase = .Momentum
		return true
	}
	c.mx, c.my = int(ev.mouse_x), int(ev.mouse_y)
	return true
}

wheel_claim :: proc(g: ^Wheel_Gesture, owner: uintptr) -> bool {
	if g.phase == .Wheel {return true}
	if g.phase == .Contact && g.owner == 0 {g.owner = owner}
	return g.owner == owner
}

// Discrete controls advance by a row only after a row of finger travel.
// A custom panel uses one-point steps. Discard pressure against a bound
// immediately so reversing the scroll direction responds without a delay.
surface_steps :: proc(g: ^Wheel_Gesture, first: ^int, dy: f64, step, limit: int) -> int {
	if !wheel_claim(g, uintptr(first)) {return 0}
	g.fraction += clamp(dy * 10 / f64(max(1, step)), -4096, 4096)
	rows := int(stable_tick(g.fraction))
	g.fraction -= f64(rows)
	next := clamp(first^ - rows, 0, max(0, limit))
	if next == 0 && g.fraction > 0 || next >= limit && g.fraction < 0 {g.fraction = 0}
	return first^ - next
}
