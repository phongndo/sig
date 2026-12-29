// The drag owner and the navigation owner never share a gesture. Neither
// wheel nor pinch writes the transport, changes focus or starts an edit.
package main

import "../../src/audio"
import "../../src/model"
import ws "../../src/workspace"
import "core:math"
import "core:sync"
import s "vendor:sdl3"

Time_Window :: struct {
	first, span: f64, // project ticks, retaining sub-tick motion until projection
}

Navigation :: struct {
	timeline, piano:          Time_Window,
	pinching:                 bool,
	target, scrolling:        ws.Panel,
	anchor, rows:             f64,
	scroll_time, hold_follow: u64,
	step_height:              int,
}

timeline_window :: proc(e: ^Editor) -> Time_Window {
	if e.nav.timeline.span > 0 {return e.nav.timeline}
	bars := e.bars if e.bars > 0 else 8
	return {f64(e.start * model.BAR), f64(bars * model.BAR)}
}

// Small projects have room for writing beyond the end. Long projects can
// always fit from tick zero through the end of their last clip.
timeline_limit :: proc(e: ^Editor) -> f64 {
	return f64(max(64 * model.BAR, e.arranged_ticks))
}

initial_timeline :: proc(e: ^Editor) {
	p := e.current.project
	recording :=
		audio.full_recording(e.current.plan) ||
		p != nil && len(p.tracks) == 1 && len(p.clips) > 0 && len(p.audio_clips) == len(p.clips)
	// Remember the kind of project we opened. A mute, solo or source
	// reload can change the audio plan and must not resize the track.
	e.recording_view = recording
	sync.atomic_store(&e.rt.once, recording)
	if recording {set_timeline(e, {0, f64(e.arranged_ticks)})}
}

recording_lane :: proc(e: ^Editor) -> bool {
	p := e.current.project
	return(
		e.recording_view &&
		len(p.tracks) == 1 &&
		(len(p.clips) == 1 || len(p.clips) > 1 && len(p.audio_clips) == len(p.clips)) \
	)
}

// Keep loop boundaries and playback independent of the viewport. A short
// selection is centered inside a one-bar view where the time domain permits.
fit_timeline :: proc(e: ^Editor, selection_only: bool) -> bool {
	target := Section{0, e.arranged_ticks}
	if selection_only {
		target = selection(&e.rt)
		if target.last == 0 {
			if e.grid.clip == nil || e.grid.pattern == nil {return false}
			start := e.grid.clip.tick
			target = {
				start,
				start + model.clip_length(e.current.project, e.grid.clip^, e.grid.pattern.length),
			}
		}
	}
	if target.last <= target.first {return false}
	length := f64(target.last - target.first)
	span := max(f64(model.BAR), length)
	first := f64(target.first) - (span - length) * 0.5
	set_timeline(e, {first, span})
	e.nav.hold_follow = s.GetTicks() + 550
	return true
}

// Space labels by powers of two, anchored to the first bar of the project.
// The maximum project spans over 260,000 bars. Iterate visible marks only.
ruler_density :: proc(view: Time_Window, width: int) -> (minor, major: int) {
	span := clamp(view.span, 1, model.MAX_TICK)
	pixels := f64(max(width, 1)) * model.BAR / span
	minor = 1
	for f64(minor) * pixels < 10 {minor *= 2}
	major = minor
	label_width := 54 if view.first + view.span >= 9999 * model.BAR else 36
	for f64(major) * pixels < f64(label_width) {major *= 2}
	return
}

roll_window :: proc(e: ^Editor) -> Time_Window {
	if e.nav.piano.span > 0 {return e.nav.piano}
	bars := min(1 << uint(e.roll.zoom), max(1, pages(&e.grid)))
	return {f64(e.grid.page * model.BAR), f64(bars * model.BAR)}
}

// Intersect integral onsets with the half-open time window.
visible_ticks :: proc(view: Time_Window) -> (first, last: int) {
	return int(math.ceil(view.first)), int(math.ceil(view.first + view.span))
}

time_x :: proc(view: Time_Window, tick, width: int) -> int {
	return int(math.floor((f64(tick) - view.first) * f64(width) / view.span))
}

time_at :: proc(view: Time_Window, x, width: int) -> f64 {
	return view.first + view.span * f64(clamp(x, 0, width)) / f64(max(1, width))
}

// A tick that projects between two pixels is drawn on the left pixel.
// Include that tick when resolving the cell containing a pointer.
cell_tick :: proc(view: Time_Window, x, width, step: int) -> int {
	right := time_at(view, x + 1, width)
	return max(0, (int(math.ceil(right / f64(step))) - 1) * step)
}

zoomed :: proc(
	view: Time_Window,
	anchor, scale, pan, minimum, maximum, extent: f64,
) -> Time_Window {
	span := stable_tick(clamp(view.span / scale, minimum, maximum))
	first := view.first + anchor * (view.span - span) + pan * span
	return {stable_tick(clamp(first, 0, extent - span)), span}
}

// An inverse pair of wheel deltas can leave a tiny positive error that
// excludes the leftmost onset. Normalize far below one audio sample.
@(private)
stable_tick :: proc(value: f64) -> f64 {
	tick := math.round(value)
	return tick if abs(tick - value) < 0.000001 else value
}

set_timeline :: proc(
	e: ^Editor,
	view: Time_Window,
	anchor: f64 = 0,
	scale: f64 = 1,
	pan: f64 = 0,
) {
	e.nav.timeline = zoomed(view, anchor, scale, pan, model.BAR, timeline_limit(e), model.MAX_TICK)
	// Preserve whole-bar navigation and watch handoff for legacy callers.
	e.start = int(e.nav.timeline.first) / model.BAR
	e.bars = int(math.ceil(e.nav.timeline.span / model.BAR))
}

timeline_to :: proc(e: ^Editor, tick: int) {
	view := timeline_window(e)
	view.first = f64(tick)
	set_timeline(e, view)
}

set_roll_window :: proc(
	e: ^Editor,
	view: Time_Window,
	anchor: f64 = 0,
	scale: f64 = 1,
	pan: f64 = 0,
) {
	g := &e.grid
	extent := f64(max(1, pages(g)) * model.BAR)
	e.nav.piano = zoomed(view, anchor, scale, pan, model.PPQ, min(4 * model.BAR, extent), extent)
	page := int(e.nav.piano.first) / model.BAR
	if page != g.page {g.page = page; reindex(g, e.current.project)}
}

follow_timeline :: proc(e: ^Editor, bar: int) {
	if e.nav.pinching || s.GetTicks() < e.nav.hold_follow {return}
	if e.nav.timeline.span == 0 {
		if bar < e.start || bar >= e.start + e.bars {e.start = bar / e.bars * e.bars}
		return
	}
	v := timeline_window(e)
	// One-shot tails can pass the last tick between two display refreshes.
	// A fitted overview must stay still until playback actually wraps.
	if e.arranged_ticks > 0 &&
	   e.tick >= e.arranged_ticks &&
	   v.first + v.span >= f64(e.arranged_ticks) {return}
	if f64(e.tick) < v.first || f64(e.tick) >= v.first + v.span {
		timeline_to(e, bar * model.BAR)
	}
}

navigation_cancel :: proc(e: ^Editor) {
	e.nav.pinching = false
	e.nav.rows = 0
}

@(private)
navigation_blocked :: proc(c: ^Canvas, e: ^Editor) -> bool {
	return c.pressed || e.drag.action.op != .None || e.rename.active || e.current == nil
}

@(private)
navigation_overlay :: proc(e: ^Editor) -> bool {
	return(
		e.starter.active ||
		e.settings.active ||
		e.plugin.active ||
		e.menu ||
		e.midi.menu ||
		e.palette.active ||
		e.space.colors.active ||
		e.space.menu ||
		e.roll.menu != .Closed \
	)
}

@(private)
navigation_target :: proc(c: ^Canvas, e: ^Editor) -> (ws.Panel, int, int, bool) {
	if navigation_overlay(e) {return {}, 0, 0, false}
	l := &e.space.geometry
	i, ok := ws.group_at(l, c.mx, c.my)
	if !ok {return {}, 0, 0, false}
	group := &l.groups[i]
	r, p := group.rect, group.active
	width := r.w - GUTTER - PAD
	if width <= 0 || c.my < r.y + TABS {return {}, 0, 0, false}
	if p != .Arrangement && (p != .Roll || e.grid.pattern == nil) {return {}, 0, 0, false}
	return p, clamp(c.mx - r.x - GUTTER, 0, width), width, true
}

@(private)
navigate_time :: proc(e: ^Editor, p: ws.Panel, anchor, scale, pan: f64) {
	if p == .Arrangement {
		set_timeline(e, timeline_window(e), anchor, scale, pan)
		e.nav.hold_follow = s.GetTicks() + 550
	} else if p == .Roll && e.grid.pattern != nil {
		set_roll_window(e, roll_window(e), anchor, scale, pan)
	}
}

Wheel_Phase :: enum {
	Wheel,
	Contact,
	Momentum,
}

list_wheel :: proc(c: ^Canvas, v: ^List_Scroll, dy: f64, step, limit: int, now: u64) -> bool {
	g := &c.wheel
	if !wheel_claim(g, uintptr(v)) {return false}
	scroll_wheel(v, dy, step, limit, now, g.phase != .Wheel)
	return true
}

navigation_wheel :: proc(
	c: ^Canvas,
	e: ^Editor,
	event: s.MouseWheelEvent,
	flags: s.Keymod,
	phase := Wheel_Phase.Wheel,
) {
	if navigation_blocked(c, e) || e.nav.pinching || e.roll.menu != .Closed {
		c.wheel = {}
		return
	}
	dx, dy := f64(event.x), f64(event.y)
	if math.is_nan(dx) || math.is_nan(dy) || math.is_inf(dx) || math.is_inf(dy) {return}
	now := s.GetTicks()
	if !wheel_begin(c, e, event, phase, flags, now) {return}
	g := &c.wheel
	mod := flags
	mx, my := c.mx, c.my
	defer {c.mx, c.my = mx, my}
	if phase != .Wheel {c.mx, c.my, mod = g.x, g.y, g.mod}
	if e.swap.active {
		// The sound picker remains available during A/B. Its scroll must
		// never change the current comparison, loop, or play position.
		browser_scroll(c, e, dy, now)
		return
	}
	if e.palette.active {
		palette_wheel(c, &e.palette, dy, now)
		return
	}
	p, x, w, ok := navigation_target(c, e)
	if !ok {
		e.nav.rows = 0
		if dy != 0 {panel_scroll(c, e, 1 if dy > 0 else -1, dy)}
		return
	}
	n := &e.nav
	owner := &n.timeline if p == .Arrangement else &n.piano
	if !wheel_claim(g, uintptr(owner)) {return}
	if now - n.scroll_time > 300 || n.scrolling != p {n.rows = 0}
	n.scroll_time, n.scrolling = now, p
	if mod & (s.KMOD_CTRL | s.KMOD_GUI) != {} {
		n.rows = 0
		if dy != 0 {navigate_time(e, p, f64(x) / f64(w), math.pow(2.0, clamp(dy, -24, 24) / 4), 0)}
		return
	}
	// Use SDL's precise signed values, including the OS natural-scroll
	// preference. A horizontal wheel already remapped by Shift wins.
	if mod & s.KMOD_SHIFT != {} {
		if dx == 0 {dx = -dy}
		dy, n.rows = 0, 0
	}
	pan_step := 48.0 if phase == .Wheel else 10.0
	if dx != 0 {navigate_time(e, p, 0, 1, pan_step * dx / f64(w))}
	if phase != .Wheel {
		// A single key or track needs an intentional vertical movement.
		dy *= 10.0 / (44.0 if p == .Arrangement else 18.0)
	}
	n.rows += clamp(dy, -128, 128)
	rows := int(stable_tick(n.rows))
	n.rows -= f64(rows)
	if p == .Arrangement {
		r := e.space.geometry.panel_rects[.Arrangement]
		total := len(e.current.project.tracks)
		visible := min(total, max(1, (r.h - (LANES - HEADER)) / 44))
		limit := total - visible
		e.first_track = clamp(e.first_track - rows, 0, limit)
		if e.first_track == 0 && n.rows > 0 || e.first_track == limit && n.rows < 0 {n.rows = 0}
	} else {
		limit := 128 - max(1, e.visible_keys)
		e.base = clamp(e.base + rows, 0, limit)
		if e.base == 0 && n.rows < 0 || e.base == limit && n.rows > 0 {n.rows = 0}
	}
}

navigation_pinch :: proc(c: ^Canvas, e: ^Editor, event: s.PinchFingerEvent) {
	n := &e.nav
	if navigation_blocked(c, e) ||
	   e.swap.active ||
	   event.type == .PINCH_END {navigation_cancel(e); return}
	if event.type == .PINCH_BEGIN {
		navigation_cancel(e)
		p, x, w, ok := navigation_target(c, e)
		if !ok {return}
		n.target, n.anchor, n.pinching = p, f64(x) / f64(w), true
		return
	}
	if !n.pinching || event.type != .PINCH_UPDATE {return}
	if !e.space.geometry.visible[n.target] || navigation_overlay(e) {navigation_cancel(e); return}
	if event.scale > 0 && !math.is_inf(event.scale) {
		navigate_time(e, n.target, n.anchor, f64(event.scale), 0)
	}
}


// Project the frame directly, including sub-tick offsets. Keep the original
// integer path for exact bar windows and sample-boundary rounding.
window_head :: proc(view: Time_Window, frame, tempo, width: int) -> int {
	if width <= 0 {return -1}
	if view.first == f64(int(view.first)) && view.span == f64(int(view.span)) {
		return playhead_x(frame, tempo, int(view.first), int(view.span), width)
	}
	rate := f64(tempo * model.PPQ) / (RATE * 60000)
	if frame < int(math.round(view.first / rate)) {return -1}
	if frame >= int(math.round((view.first + view.span) / rate)) {return width}
	return clamp(
		int(math.round((f64(frame) * rate - view.first) * f64(width) / view.span)),
		0,
		width - 1,
	)
}

time_delta :: proc(view: Time_Window, dx, width, step: int) -> int {
	return int(math.round(f64(dx) * view.span / f64(max(1, width) * step))) * step
}
