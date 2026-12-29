package main

import pref "../../src/preferences"
import "core:math"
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
	glide:    pref.Wheel_Glide,
	age_ms:   f64,
	device:   u32,
	owner:    uintptr, // identity only, never dereferenced across events
	previous: uintptr, // last discrete surface in an unphased burst
	x, y:     int,
	mod:      s.Keymod,
	missed_y: bool,
	fraction: f64,
	last:     u64, // time of last unphased sample, zero for phased contact
}

// Input is batched. A pointer sample preceding a key in this batch is
// already stale when we paint the keyboard selection. New movement after
// the key must still hover normally, even in the same frame.
wheel_keyboard :: proc(c: ^Canvas, p: ^Palette) {
	c.wheel = {}
	if !p.active {return}
	p.last_mx, p.last_my = c.mx, c.my
	// Even a modifier can start a shortcut chord. Freeze the displayed
	// command before an unpainted fling or detent changes its target.
	v := &p.viewport
	if p.browsing && !v.dragging {
		scroll_direct(v, v.painted, (p.count - p.visible) * PALETTE_ROW_H)
		v.precise_until = 0
	}
}

// A list may be scrolled separately from the event that last updated
// the gesture. Never extend a device's burst by reusing a stale timestamp.
wheel_fine :: proc(g: ^Wheel_Gesture, now: u64) -> bool {
	stamp := max(1, now)
	return g.phase == .Wheel && g.last != 0 && stamp >= g.last && stamp - g.last <= 180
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
		// SDL exposes fractional detents without a gesture phase on
		// Windows and Linux. Use the same local clock as list scrolling.
		// Each packet gets a fresh hit test, even during a burst.
		stamp := max(1, now)
		same := g.device == u32(ev.which) && wheel_fine(g, now)
		if !same {
			g^ = {}
			g.device = u32(ev.which)
		}
		if same || ev.x != math.trunc(ev.x) || ev.y != math.trunc(ev.y) {
			// An intervening vertical packet elsewhere ends the remainder.
			// Preserve it across horizontal-only events on Win32 and XI2.
			if g.missed_y {g.previous, g.fraction = 0, 0}
			g.missed_y, g.last = ev.y != 0, stamp
		}
	case .Contact:
		if ev.integer_y == SCROLL_CANCELLED {g^ = {}; return false}
		if ev.integer_y == SCROLL_CHANGED && (g.phase != .Contact || g.last != 0) {return false}
		// A phase-less input cannot continue another device's phased swipe.
		// Use sample time even when a busy frame delayed delivery.
		stamp := max(1, ev.timestamp / 1_000_000 if ev.timestamp != 0 else now)
		if g.phase != .Contact ||
		   ev.integer_y == SCROLL_BEGAN ||
		   ev.integer_y == 0 && (g.last == 0 || stamp < g.last || stamp - g.last > 250) {
			g^ = {
				phase = .Contact,
				x     = int(ev.mouse_x),
				y     = int(ev.mouse_y),
				mod   = mod,
			}
		}
		g.last = stamp if ev.integer_y == 0 else 0
		// A stationary contact anchors the gesture without changing hover.
		if ev.x == 0 && ev.y == 0 {return true}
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

// Freeze the list under a stationary touch. If a new touch interrupts
// momentum on that same list, drop any unpainted momentum even when the
// first touch packet already carries movement. Precise packets update
// goal and offset together, so an equal pair need not be on screen yet.
@(private)
grip_wheel :: proc(c: ^Canvas, e: ^Editor, mod: s.Keymod, interrupted: uintptr) {
	r: List_Rows
	if e.swap.active {
		r = browser_dock_rows(e)
	} else if e.palette.active {
		p := &e.palette
		if !p.binding && p.count > p.visible {
			lay := palette_layout(c, p.count)
			r = {lay.list, PALETTE_ROW_H, p.count, nil, &p.viewport}
		}
	} else if e.starter.active {
		r = starter_pointer_rows(c, &e.starter)
	} else if e.settings.active {
		if e.settings.page == .Shortcuts && e.shortcuts.panel.binding {return}
		r = settings_rows(e, settings_area(c))
	} else if e.plugin.active {
		r = plugin_pointer_rows(c, &e.plugin)
	} else if panel, _, _, ok := navigation_target(c, e); ok {
		if panel == .Sequencer {
			if interrupted == uintptr(&e.nav.wave) {restore_time(e, panel)}
			return
		}
		axis := &e.nav.tracks if panel == .Arrangement else &e.nav.keys
		if interrupted == uintptr(axis) {restore_time(e, panel)}
		if mod & (s.KMOD_SHIFT | s.KMOD_GUI | s.KMOD_CTRL) != {} {return}
		if axis.motion.goal != axis.motion.offset ||
		   interrupted == uintptr(axis) {stop_row_axis(e, axis)}
		return
	} else if !navigation_overlay(e) {
		m := &e.mix
		if e.space.geometry.visible[.Mixer] && over(c, m.bank_area) {
			v := &m.bank.motion
			if v.goal != v.offset || interrupted == uintptr(v) {mixer_stop(m)}
			return
		}
		if e.space.geometry.visible[.Mixer] && over(c, m.list_area) {
			r = mixer_list(m)
		} else if steps := sequencer_dock_rows(e); steps.v != nil && over(c, steps.view) {
			r = steps
		} else {r = browser_dock_rows(e)}
	}
	v := r.v
	if v == nil || v.dragging || v.goal == v.offset && interrupted != uintptr(v) {return}
	// The palette takes wheel input anywhere and derives its first row at draw time.
	if r.first != nil && !over(c, r.view) {return}
	scroll_direct(v, v.painted if v.has_paint else v.offset, rows_limit(r))
	if r.first != nil {r.first^ = rows_first(r)}
}

// Discrete controls advance by a row only after a row of finger travel.
// A custom panel uses one-point steps. Discard pressure against a bound
// immediately so reversing the scroll direction responds without a delay.
surface_steps :: proc(
	g: ^Wheel_Gesture,
	first: ^int,
	dy: f64,
	step, limit: int,
	detent := 1,
) -> int {
	if !wheel_claim(g, uintptr(first)) {return 0}
	delta := dy * 10 / f64(max(1, step))
	if g.phase == .Wheel {
		// A fraction belongs only to consecutive samples on this control.
		if g.previous != uintptr(first) {g.fraction = 0}
		g.previous, g.missed_y = uintptr(first), false
		delta = dy * f64(detent)
	}
	g.fraction += clamp(delta, -4096, 4096)
	rows := int(stable_tick(g.fraction))
	g.fraction -= f64(rows)
	next := clamp(first^ - rows, 0, max(0, limit))
	if next == 0 && g.fraction > 0 || next >= limit && g.fraction < 0 {g.fraction = 0}
	return first^ - next
}
